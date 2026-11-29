// Firebase wiring: App, App Check, Auth, Firestore, Remote Config, AI Logic.
// Config comes from Vite env (VITE_FIREBASE_CONFIG as JSON). Without it the app runs in
// "device-only demo" mode: Firebase AI Logic still drives Gemini Nano on the device, nothing
// leaves the browser, and the log is kept in localStorage.
import { initializeApp } from 'firebase/app';
import { initializeAppCheck, ReCaptchaEnterpriseProvider } from 'firebase/app-check';
import { getAuth, signInAnonymously } from 'firebase/auth';
import { initializeFirestore, persistentLocalCache, persistentMultipleTabManager, collection, doc } from 'firebase/firestore';
import { getRemoteConfig, fetchAndActivate, getValue } from 'firebase/remote-config';
import { getAI, GoogleAIBackend } from 'firebase/ai';

const raw = import.meta.env.VITE_FIREBASE_CONFIG;
export const cloudEnabled = !!raw;
const config = raw ? JSON.parse(raw) : { apiKey: 'demo', projectId: 'demo-receiving', appId: '1:0:web:0' };

export const app = initializeApp(config);

export let appCheck = null;
if (cloudEnabled) {
  // Dev only: a registered App Check debug token (from .env.development.local, never in a production build).
  if (import.meta.env.DEV && import.meta.env.VITE_APPCHECK_DEBUG) self.FIREBASE_APPCHECK_DEBUG_TOKEN = import.meta.env.VITE_APPCHECK_DEBUG === 'true' ? true : import.meta.env.VITE_APPCHECK_DEBUG;
  appCheck = initializeAppCheck(app, {
    provider: new ReCaptchaEnterpriseProvider(import.meta.env.VITE_RECAPTCHA_SITE_KEY || 'debug-only'),
    isTokenAutoRefreshEnabled: true,
  });
}

export const ai = getAI(app, { backend: new GoogleAIBackend() });
export const db = cloudEnabled
  ? initializeFirestore(app, { localCache: persistentLocalCache({ tabManager: persistentMultipleTabManager() }) })
  : null;

export async function signIn() {
  if (!cloudEnabled) return null;
  const { user } = await signInAnonymously(getAuth(app));
  return user;
}

// Remote Config: lets the warehouse change models and escalation rules without a redeploy.
const DEFAULTS = {
  cloud_model: 'gemini-3.1-flash-lite',
  escalate_on_unknown_suite: true,
  cloud_label_reread: 'ask', // ask | never | always
  cost_per_cloud_call_usd: 0.0012,
  warehouse_layout: '', // JSON; empty = built-in DEFAULT_LAYOUT (src/warehouse.js)
};
export const settings = { ...DEFAULTS };
export async function loadSettings() {
  if (!cloudEnabled) return settings;
  const rc = getRemoteConfig(app);
  rc.settings.minimumFetchIntervalMillis = 60_000;
  rc.defaultConfig = DEFAULTS;
  try { await fetchAndActivate(rc); } catch { /* offline: defaults */ }
  for (const k of Object.keys(DEFAULTS)) {
    const v = getValue(rc, k);
    settings[k] = typeof DEFAULTS[k] === 'number' ? v.asNumber() : typeof DEFAULTS[k] === 'boolean' ? v.asBoolean() : v.asString();
  }
  return settings;
}

// The warehouse this browser works in: none = the sample warehouse (top-level collections, demo data); a 26-character
// code = that warehouse, the same code the phone apps use. The code is the only key; there is no login.
export const warehouseCode = () => { const c = (localStorage.getItem('warehouse.code') || '').toUpperCase().replace(/[^0-9A-Z]/g, ''); return c.length === 26 ? c : ''; };
export const wcol = name => warehouseCode() ? collection(db, 'warehouses', warehouseCode(), name) : collection(db, name);
export const wdoc = (name, id) => warehouseCode() ? doc(db, 'warehouses', warehouseCode(), name, id) : doc(db, name, id);
export const warehouseLabel = () => warehouseCode() ? `Warehouse ${warehouseCode().slice(0, 4)}…` : 'Sample warehouse';
