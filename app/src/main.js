import { prepareZXingModule, readBarcodes } from 'zxing-wasm/reader';
import { collection, addDoc, getDocs, serverTimestamp, doc, updateDoc } from 'firebase/firestore';
import { cloudEnabled, db, signIn, loadSettings, settings } from './firebase.js';
import { buildModels, deviceStatus, warmDevice, readLabel, rereadLabelInCloud, inspectInCloud, inspectDraftOnDevice } from './ai.js';
import { shipLabels, htsClassify } from './rules.js';
import { fixTracking, matchCustomer, hsLookup, escalations } from './rules.js';

prepareZXingModule({ overrides: { locateFile: (p, prefix) => (p.endsWith('.wasm') ? '/zxing_reader.wasm' : prefix + p) } });

const $ = id => document.getElementById(id);
const state = { step: 'label', labelB64: null, label: null, labelSource: null, match: null, barcode: null, pkg: null, pkgSource: null, receiptId: null };
const stats = JSON.parse(localStorage.getItem('dock.stats') || '{"device":0,"cloud":0,"pii":0,"labelMs":[],"recv":0,"day":""}');
const today = new Date().toISOString().slice(0, 10);
if (stats.day !== today) Object.assign(stats, { recv: 0, day: today });
const queue = []; // package photos waiting for the cloud (offline)
let customers = [], hs = {};

function renderStats() {
  $('nDevice').textContent = stats.device; $('nCloud').textContent = stats.cloud; $('nPII').textContent = stats.pii;
  const m = stats.labelMs.slice(-50); $('avgMs').textContent = m.length ? (m.reduce((a, b) => a + b, 0) / m.length / 1000).toFixed(1) + 's' : '–';
  $('nRecv').textContent = stats.recv;
  $('net').textContent = navigator.onLine ? (queue.length ? `${queue.length} waiting for cloud` : '') : `offline · ${queue.length} queued for cloud`;
  localStorage.setItem('dock.stats', JSON.stringify(stats));
}
const count = (source, ms, isLabel) => { source === 'on_device' ? stats.device++ : stats.cloud++; if (isLabel && ms) stats.labelMs.push(ms); renderStats(); };

// ---------- camera ----------
let stream;
async function startCamera() {
  try {
    stream = await navigator.mediaDevices.getUserMedia({ video: { facingMode: 'environment', width: { ideal: 1920 }, height: { ideal: 1440 } }, audio: false });
    $('video').srcObject = stream; await $('video').play(); $('video').hidden = false; $('still').hidden = true;
  } catch { $('hint').textContent = 'No camera: upload a photo or use a sample'; }
}
function frameToB64() {
  const v = $('video'); if (!v.videoWidth) return null;
  const c = document.createElement('canvas'); const s = Math.min(1, 1280 / v.videoWidth);
  c.width = v.videoWidth * s; c.height = v.videoHeight * s; c.getContext('2d').drawImage(v, 0, 0, c.width, c.height);
  return c.toDataURL('image/jpeg', 0.88).split(',')[1];
}
async function blobToB64(blob) {
  const bmp = await createImageBitmap(blob); const s = Math.min(1, 1280 / Math.max(bmp.width, bmp.height));
  const c = document.createElement('canvas'); c.width = bmp.width * s; c.height = bmp.height * s; c.getContext('2d').drawImage(bmp, 0, 0, c.width, c.height);
  return c.toDataURL('image/jpeg', 0.88).split(',')[1];
}
function showStill(b64) { $('still').src = 'data:image/jpeg;base64,' + b64; $('still').hidden = false; $('video').hidden = true; }

// ---------- step 1: label, on the device ----------
async function doLabel(b64) {
  state.labelB64 = b64; showStill(b64); busy(true, 'Reading label on this device…');
  const [res, codes] = await Promise.all([
    readLabel(b64).catch(e => ({ data: { _raw: String(e) }, ms: 0, source: 'error' })),
    readBarcodes(Uint8Array.from(atob(b64), c => c.charCodeAt(0)), { formats: ['Code128', 'DataMatrix', 'PDF417', 'QRCode'], tryHarder: true }).catch(() => []),
  ]);
  if (res.source !== 'error') count(res.source, res.ms, true);
  if (res.source === 'in_cloud') stats.pii++; // device had no model; SDK fell back
  applyLabel(res, codes.find(c => c.isValid)?.text || null);
}

function applyLabel(res, barcode) {
  const l = res.data; state.labelSource = res.source;
  if (l && !l._raw) l.tracking = fixTracking(l.carrier, l.tracking);
  state.label = l; state.barcode = barcode;
  state.match = l && !l._raw ? matchCustomer(customers, l.suite, l.recipient) : { status: 'unknown' };
  if (state.match.status === 'corrected') l.suite = state.match.customer.suite;
  const why = escalations({ label: l, customerMatch: state.match, barcode });
  renderLabel(res, why); busy(false);
  $('consent').hidden = !why.length || res.source === 'in_cloud' || !cloudEnabled || settings.cloud_label_reread === 'never';
  if (why.length && cloudEnabled && settings.cloud_label_reread === 'always') $('consentYes').click();
  if ($('consent').hidden) goPackage();
}

function renderLabel(res, why) {
  const l = res.data || {}; $('result').hidden = false;
  $('labelSrc').className = 'src ' + res.source; $('labelSrc').textContent = res.source === 'on_device' ? 'ON DEVICE' : res.source === 'in_cloud' ? 'CLOUD' : 'ERROR';
  $('labelMs').textContent = res.ms ? (res.ms / 1000).toFixed(1) + ' s' : '';
  const m = state.match;
  $('custName').textContent = m.customer?.name || l.recipient || '—';
  $('custSuite').textContent = l.suite || '—';
  $('custStatus').className = 'tag ' + m.status;
  $('custStatus').textContent = { match: '✓ customer on file', corrected: `✓ corrected from ${m.from}`, unknown: '✗ suite not on file', name_mismatch: '✗ name does not match suite' }[m.status];
  const rows = [['Carrier', l.carrier], ['Tracking', l.tracking + (state.barcode ? (state.barcode.includes(l.tracking) ? '  ✓ barcode' : '') : '')], ['From', l.sender], ['Weight', l.weight], ['Fragile', l.fragile ? 'YES' : 'no']];
  $('labelFields').innerHTML = rows.map(([k, v]) => `<dt>${k}</dt><dd>${esc(v ?? '—')}</dd>`).join('');
  $('labelWhy').textContent = why.length ? '⚠ ' + why.join(' · ') : '';
}

// ---------- step 2: package, judged in the cloud ----------
function goPackage() {
  state.step = 'package'; setStep(); $('snap').textContent = 'Snap package'; $('hint').textContent = 'Show the whole parcel (open it if it is damaged)';
  if (stream) { $('video').hidden = false; $('still').hidden = true; }
}

async function doPackage(b64) {
  showStill(b64); $('pkgCard').hidden = false;
  if (!navigator.onLine || !cloudEnabled) {
    busy(true, 'Offline: quick look on this device…');
    const d = await inspectDraftOnDevice(b64).catch(() => null);
    if (d) count(d.source, 0, false);
    renderPkg(d ? { ...d, data: { ...d.data, hs6: '', packing: 'Draft from the device. Full check runs in the cloud when back online.' }, source: 'queued' } : null);
    if (cloudEnabled) queue.push({ b64, label: state.label, match: state.match, receiptKey: () => state.receiptId });
    busy(false); $('save').hidden = false; renderStats(); return;
  }
  busy(true, 'Inspecting in the cloud…');
  const r = await inspectInCloud(b64, country()).catch(e => ({ data: { damage_notes: String(e) }, source: 'error', ms: 0 }));
  if (r.source !== 'error') count(r.source, 0, false);
  renderPkg(r); busy(false); $('save').hidden = false;
  if (r.source !== 'error') await customs(r.data);
}

function renderPkg(r) {
  if (!r) { $('cond').textContent = 'No device model and no network'; return; }
  const p = r.data; state.pkg = p; state.pkgSource = r.source;
  $('pkgSrc').className = 'src ' + r.source; $('pkgSrc').textContent = { on_device: 'ON DEVICE', in_cloud: 'CLOUD', queued: 'DRAFT · QUEUED' }[r.source] || 'ERROR';
  $('pkgMs').textContent = r.ms ? (r.ms / 1000).toFixed(1) + ' s' : '';
  $('cond').className = 'cond ' + p.condition; $('cond').textContent = (p.condition || '').replace('_', ' ').toUpperCase();
  const h = hsLookup(hs, p.hs6);
  const rows = [['Contents', p.contents], ['HS code', h ? `${h.code} — ${h.description}` : p.hs6 ? `${p.hs6} ✗ not a valid HS-6 code` : '—'], ['Damage', p.damage_notes]];
  $('pkgFields').innerHTML = rows.map(([k, v]) => v ? `<dt>${k}</dt><dd>${esc(v)}</dd>` : '').join('');
  const flags = [...new Set([...(p.handling || []), ...(state.label?.fragile ? ['fragile'] : [])])];
  $('flags').innerHTML = (p.restricted ? '<span class="restricted">⚠ restricted for air</span>' : '') + flags.map(f => `<span>${esc(f.replace('_', ' '))}</span>`).join('') + (p.photos_needed ? '<span>photos to customer</span>' : '');
  $('packing').textContent = p.packing ? '📦 ' + p.packing : '';
}

// ---------- receive ----------
async function save() {
  const rec = { at: new Date().toISOString(), suite: state.label?.suite || null, customer_status: state.match?.status, carrier: state.label?.carrier, tracking: state.label?.tracking,
    weight: state.label?.weight, sender: state.label?.sender, label_source: state.labelSource, package: state.pkg, package_source: state.pkgSource,
    destination: country(), hts10: state.htsPick?.hts_code || null, hts_agrees_hs6: !!state.hts?.agrees, labels: shipLabels({ weight: state.label?.weight, fragile: state.label?.fragile, pkg: state.pkg }).map(l => l.title), platform: 'web' };
  // Recipient name and street stay out of the log: the suite already identifies the customer.
  if (cloudEnabled) { const ref = await addDoc(collection(db, 'receipts'), { ...rec, createdAt: serverTimestamp() }); state.receiptId = ref.id; }
  else { const log = JSON.parse(localStorage.getItem('dock.log') || '[]'); log.push(rec); localStorage.setItem('dock.log', JSON.stringify(log.slice(-500))); }
  stats.recv++; renderStats(); reset();
}

async function drainQueue() {
  while (navigator.onLine && queue.length) {
    const q = queue.shift(); renderStats();
    const r = await inspectInCloud(q.b64).catch(() => null); if (!r) { queue.unshift(q); break; }
    count(r.source, 0, false);
    const id = q.receiptKey(); if (id) await updateDoc(doc(db, 'receipts', id), { package: r.data, package_source: 'in_cloud' }).catch(() => {});
  }
  renderStats();
}

function reset() {
  Object.assign(state, { step: 'label', labelB64: null, label: null, match: null, barcode: null, pkg: null, receiptId: null });
  state.hts = null; state.htsPick = null; $('customsCard').hidden = true; $('labelsCard').hidden = true;
  $('result').hidden = true; $('pkgCard').hidden = true; $('save').hidden = true; $('consent').hidden = true;
  $('snap').textContent = 'Snap label'; $('hint').textContent = 'Point at the shipping label'; setStep();
  if (stream) { $('video').hidden = false; $('still').hidden = true; }
}

// ---------- ui plumbing ----------
const esc = s => String(s).replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
function busy(on, msg) { $('snap').disabled = on; if (msg && on) $('hint').innerHTML = `<span class="spin"></span> ${msg}`; else if (!on) $('hint').textContent = state.step === 'label' ? 'Point at the shipping label' : 'Show the whole parcel'; }
function setStep() { document.querySelectorAll('.step').forEach(b => { b.classList.toggle('active', b.dataset.step === state.step); b.classList.toggle('done', state.step === 'package' && b.dataset.step === 'label'); }); }
async function take(b64) { if (!b64) return; state.step === 'label' ? doLabel(b64) : doPackage(b64); }

$('snap').onclick = () => take(frameToB64());
$('file').onchange = async e => { const f = e.target.files[0]; if (f) take(await blobToB64(f)); e.target.value = ''; };
let sampleI = 0;
$('sample').onclick = async () => {
  const list = state.step === 'label' ? ['L03', 'L04', 'L05', 'L06', 'L07'] : ['pkg1', 'pkg2', 'pkg3'];
  const name = list[sampleI++ % list.length];
  take(await blobToB64(await (await fetch(`/data/${name}.jpg`)).blob()));
};
$('consentYes').onclick = async () => {
  $('consent').hidden = true; busy(true, 'Re-reading label in the cloud…');
  const r = await rereadLabelInCloud(state.labelB64).catch(() => null); if (!r) return busy(false);
  stats.pii++; count(r.source, 0, false); applyLabel(r, state.barcode); goPackage();
};
$('consentNo').onclick = () => { $('consent').hidden = true; goPackage(); };
$('save').onclick = save;
window.addEventListener('online', () => { renderStats(); drainQueue(); });
window.addEventListener('offline', renderStats);

// ---------- boot ----------
(async () => {
  renderStats();
  await loadSettings(); buildModels();
  hs = await (await fetch('/data/hs6.json')).json();
  if (cloudEnabled) { await signIn().catch(() => {}); customers = (await getDocs(collection(db, 'customers')).catch(() => ({ docs: [] }))).docs.map(d => d.data()); }
  if (!customers.length) customers = await (await fetch('/data/demo-customers.json')).json();
  const st = await deviceStatus();
  const pill = $('device');
  const label = { available: 'Gemini Nano ready', downloadable: 'Nano: tap to download', downloading: 'Nano downloading…', unavailable: cloudEnabled ? 'No device model · cloud' : 'No device model' }[st] || st;
  pill.textContent = label; pill.className = 'pill ' + (st === 'available' ? 'ok' : 'warn');
  if (st === 'downloadable' || st === 'downloading') pill.onclick = () => warmDevice(p => { pill.textContent = `Nano ${Math.round(p * 100)}%`; if (p >= 1) { pill.textContent = 'Gemini Nano ready'; pill.className = 'pill ok'; } });
  startCamera();
})();

// ---------- customs + labels ----------
const country = () => state.match?.customer?.country || 'unknown';

async function customs(p) {
  if (!p || p._raw) return;
  $('customsCard').hidden = false; $('labelsCard').hidden = false;
  $('dest').textContent = '→ ' + country();
  $('customsFields').innerHTML = [['Goods', p.customs_description], ['Qty', p.quantity]].map(([k, v]) => `<dt>${k}</dt><dd>${esc(v ?? '—')}</dd>`).join('')
    + (/^unknown$/i.test(p.customs_description || p.contents || '') ? '<dt></dt><dd class="note warn">⚠ Contents unknown: open and inspect, or ask the customer for the invoice.</dd>' : '');
  const v = p.destination_verdict || '';
  $('verdict').innerHTML = v ? `<span class="${v === 'restricted' ? 'restrictedv' : v}">${esc(v.toUpperCase())} TO ${esc(country())}</span>` : '';
  $('destNote').textContent = p.destination_note || '';
  renderShipLabels();
  $('htsList').innerHTML = '<span class="spin"></span> Looking up HTS code…'; $('htsNote').textContent = '';
  const t0 = performance.now();
  state.hts = await htsClassify(p.customs_description || p.contents, p.hs6);
  console.info('hts', Math.round(performance.now() - t0), 'ms', state.hts);
  state.htsPick = state.hts?.lines?.[0] || null;
  renderHts();
}

function renderHts() {
  const h = state.hts;
  if (!h || !h.lines.length) {
    $('htsList').innerHTML = ''; $('htsNote').className = 'note warn';
    $('htsNote').textContent = h ? 'No HTS lines found: check by hand.' : `HTS service unreachable: using Gemini HS-6 ${state.pkg?.hs6 || '—'}`; return;
  }
  $('htsList').innerHTML = h.lines.map((c, i) => `<button data-i="${i}" class="${c === state.htsPick ? 'on' : ''}"><span>${c === state.htsPick ? '●' : '○'}</span><span><b>${esc(c.hts_code)}</b><small>${esc(c.description)}${c.duty_rate ? ' · duty ' + esc(c.duty_rate) : ''}</small></span></button>`).join('');
  $('htsList').querySelectorAll('button').forEach(b => b.onclick = () => { state.htsPick = h.lines[+b.dataset.i]; renderHts(); });
  $('htsNote').className = 'note ' + (h.agrees ? 'ok' : 'warn');
  $('htsNote').textContent = h.agrees ? '✓ CBP rulings classifier agrees with Gemini HS-6' : '⚠ rulings classifier disagrees with Gemini: check the pick';
}

function renderShipLabels() {
  const ls = shipLabels({ weight: state.label?.weight, fragile: state.label?.fragile, pkg: state.pkg });
  $('shipLabels').innerHTML = ls.map(l => `<div><b class="${l.color}">${esc(l.title)}</b><span>${esc(l.detail)}</span></div>`).join('');
}

// 4x6 contents label (CN23-style draft) for the thermal printer.
function printContentsLabel() {
  const p = state.pkg || {}, l = state.label || {};
  const marks = shipLabels({ weight: l.weight, fragile: l.fragile, pkg: p }).map(x => x.title).filter(t => t !== 'CONTENTS');
  const li = p.lithium === 'battery_only' ? 'UN3480 LITHIUM ION BATTERIES · CARGO AIRCRAFT ONLY'
    : (p.lithium === 'in_equipment' || p.lithium === 'with_equipment') ? `UN3481 LITHIUM ION BATTERIES ${p.lithium === 'in_equipment' ? 'CONTAINED IN' : 'PACKED WITH'} EQUIPMENT` : '';
  const w = window.open('', '_blank', 'width=420,height=640');
  w.document.write(`<!doctype html><title>Contents label</title><style>@page{size:4in 6in;margin:0}body{margin:0;font-family:system-ui;color:#000}
    .l{width:4in;height:6in;box-sizing:border-box;padding:.2in;display:flex;flex-direction:column;gap:8px}.s{font:800 26px ui-monospace,monospace}.h{font:700 20px ui-monospace,monospace}</style>
    <div class="l"><b style="font-size:12px">CONTENTS · CUSTOMS DECLARATION (CN23 draft)</b><hr style="width:100%">
    <div style="display:flex;justify-content:space-between"><span class="s">${esc(l.suite || '')}</span><span class="s">→ ${esc(country())}</span></div>
    <div style="font-size:18px;font-weight:600">${esc(p.customs_description || p.contents || '')}</div>
    <div style="display:flex;justify-content:space-between;font-family:ui-monospace">Qty ${esc(p.quantity ?? 1)}<span>${esc(l.weight || '')}</span></div>
    <div class="h">HS/HTS ${esc(state.htsPick?.hts_code || p.hs6 || '')}</div>
    ${li ? `<b style="font-size:13px">${li}</b>` : ''}${marks.length ? `<b>${esc(marks.join(' · '))}</b>` : ''}
    <div style="margin-top:auto;font-size:10px">Viabox · Dock receiving · ${new Date().toLocaleString()}</div></div>`);
  w.document.close(); w.focus(); w.print();
}
$('printLabel').onclick = printContentsLabel;
