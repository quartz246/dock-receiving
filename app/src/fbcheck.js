// Firebase self-check: every Firebase product this app uses, exercised for real on this device, with the result
// and the time it took. Nothing is assumed: a line says PASS only after the call came back.
// Open the page with ?check=1 to run it at start; results are also logged as "[FirebaseCheck] …".
import { getAuth, signInAnonymously } from 'firebase/auth';
import { doc, setDoc, getDocFromServer, deleteDoc } from 'firebase/firestore';
import { getToken } from 'firebase/app-check';
import { getRemoteConfig, fetchAndActivate } from 'firebase/remote-config';
import { getGenerativeModel } from 'firebase/ai';

/** `scratch(uid)` returns the path segments of a document this user may write, read and delete. */
export async function firebaseCheck({ app, db, ai, model, scratch, appCheck = null }, onRow = () => {}) {
  const rows = [];
  const step = async (name, f) => {
    const t0 = performance.now(); let row;
    try { row = { name, ok: true, detail: await f() }; } catch (e) { row = { name, ok: false, detail: String(e?.code || e?.message || e).slice(0, 140) }; }
    row.ms = Math.round(performance.now() - t0); rows.push(row); onRow(row, rows);
    console.log(`[FirebaseCheck] ${row.ok ? 'PASS' : 'FAIL'} ${name} · ${row.detail} · ${row.ms} ms`);
    return row;
  };
  await step('Hosting', async () => { if (!/\.web\.app$|\.firebaseapp\.com$/.test(location.hostname)) throw new Error(`not served by Firebase Hosting (${location.hostname})`); return location.hostname; });
  let uid = null;
  await step('Authentication (anonymous)', async () => { uid = (getAuth(app).currentUser || (await signInAnonymously(getAuth(app))).user).uid; return `signed in, uid ${uid.slice(0, 6)}…`; });
  await step('Cloud Firestore (write, read back from the server, delete)', async () => {
    const ref = doc(db, ...scratch(uid)), stamp = Date.now();
    await setDoc(ref, { v: 1, check: stamp }); const back = await getDocFromServer(ref); await deleteDoc(ref);
    if (back.data()?.check !== stamp) throw new Error('read back a different value'); return 'round trip ok';
  });
  await step('Remote Config', async () => { const rc = getRemoteConfig(app); rc.settings.minimumFetchIntervalMillis = 0; const fresh = await fetchAndActivate(rc); return fresh ? 'fetched and activated' : 'fetched, no change'; });
  await step('App Check', async () => { if (!appCheck) throw new Error('no App Check provider in this build'); const t = await getToken(appCheck, false); return `token received (${t.token.length} characters)`; });
  await step('Firebase AI Logic · Gemini in the cloud', async () => { const r = await getGenerativeModel(ai, { model }).generateContent('Reply with the single word: ok'); return `"${r.response.text().trim().slice(0, 20)}" from ${model}`; });
  await step('Firebase AI Logic · on-device model (hybrid)', async () => {
    const LM = globalThis.LanguageModel; if (!LM?.availability) throw new Error('this browser has no built-in model (Chrome with Gemini Nano has one)');
    const a = await LM.availability(); if (a !== 'available') throw new Error(`built-in model: ${a}`);
    const r = await getGenerativeModel(ai, { mode: 'only_on_device' }).generateContent('Reply with the single word: ok'); return `"${r.response.text().trim().slice(0, 20)}" on this device`;
  });
  console.log(`[FirebaseCheck] done ${rows.filter(r => r.ok).length}/${rows.length} pass`);
  return rows;
}
export const checkHtml = rows => rows.map(r => `<div style="display:flex;gap:10px;padding:5px 0;border-bottom:1px solid #262b33"><b style="color:${r.ok ? '#5fe08f' : '#ff5d5d'};min-width:44px">${r.ok ? 'PASS' : 'FAIL'}</b><span style="flex:1">${r.name}<br><span style="color:#8e8e93;font-size:12px">${String(r.detail).replace(/[<>&]/g, '')}</span></span><span style="color:#8e8e93">${r.ms} ms</span></div>`).join('');
