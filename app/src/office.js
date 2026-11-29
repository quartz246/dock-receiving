// FireDock back office (web): the cloud half. Stock, shipment prep with Gemini, documents, print station.
// No login: an anonymous Firebase user and the same warehouse code as the apps (none = the demo warehouse).
// Receiving is not here on purpose: labels are read on the dock devices and never go to a cloud model.
import { collection, doc, getDoc, getDocFromServer, onSnapshot, query, updateDoc, where, writeBatch } from 'firebase/firestore';
import { app, ai, db, appCheck, cloudEnabled, signIn, loadSettings, settings } from './firebase.js';
import { firebaseCheck, checkHtml } from './fbcheck.js';
import { buildModels, inspectInCloud } from './ai.js';
import { readyShipments } from './shipping.js';
import { cleanCode, jobs } from './print.js';
import customers from '../public/data/demo-customers.json';
import hs6 from '../public/data/hs6.json';

const $ = id => document.getElementById(id);
const esc = s => String(s ?? '').replace(/[&<>]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;' }[c]));
const COUNTRY = { GB: 'United Kingdom', DE: 'Germany', AU: 'Australia', IN: 'India', AE: 'United Arab Emirates', BR: 'Brazil', CA: 'Canada', MX: 'Mexico', FR: 'France', JP: 'Japan', NG: 'Nigeria', ZA: 'South Africa', SG: 'Singapore', ES: 'Spain', IT: 'Italy' };
const country = c => COUNTRY[String(c || '').toUpperCase()] || c || 'unknown';
const SHIPPER = 'FireDock Demo Forwarding\n(demo data, not a real company)';
const lb = v => v ? (Math.round(v * 10) / 10) + ' lb' : 'to weigh';

let code = cleanCode(localStorage.getItem('warehouse.code') || '');
let inStock = [], stop = [], busy = false;
const work = {};        // rid -> { state, error, ms }
const built = {};       // suite -> docs
const col = name => code.length === 26 ? collection(db, 'warehouses', code, name) : collection(db, name);

// ---------- documents (same three as the apps) ----------
export function hsText(c) { const d = String(c || '').replace(/\D/g, '').slice(0, 6); return d.length === 6 ? d.slice(0, 4) + '.' + d.slice(4) : ''; }
export function buildDocs(x, date, named = true) {
  const dest = country(x.country), consignee = (named ? (x.name || '(name on file)') : '(name on file)') + `\nSuite ${x.suite}\n${dest}`, ref = 'S-' + x.suite;
  const lines = x.parcels.filter(p => p.customs_description).map(p => ({ rid: p.rid, code: p.location?.code || '', goods: p.customs_description, qty: p.quantity || 1, hs: hsText(p.hs6) || 'to confirm', w: lb(p.weight_lb), pack: p.pack_summary || 'standard single-wall box',
    note: hs6[String(p.hs6 || '').replace(/\D/g, '')] ? `Gemini's pick, in the Harmonized System list: "${hs6[String(p.hs6).replace(/\D/g, '')]}".` : 'to confirm by hand.' }));
  const total = lb(lines.reduce((s, l) => s + (x.parcels.find(p => p.rid === l.rid)?.weight_lb || 0), 0));
  const head = [['Reference', ref], ['Date', date]];
  return [
    { id: ref + '-invoice', title: 'Commercial invoice', boxes: [...head, ['Shipper / exporter', SHIPPER], ['Consignee', consignee], ['Country of destination', dest], ['Total gross weight', total]],
      columns: ['No', 'Description of goods', 'Qty', 'HS code', 'Weight', 'Unit value', 'Total'], rows: lines.map((l, n) => [n + 1, l.goods, l.qty, l.hs, l.w, '', '']),
      fields: ['Currency and total value', 'Country of origin', 'Reason for export', 'Terms of sale (Incoterms)', 'Signature and date'] },
    { id: ref + '-packing', title: 'Packing list', boxes: [...head, ['Consignee', consignee], ['Parcels', String(lines.length)], ['Total gross weight', total], ['Shipper', SHIPPER]],
      columns: ['Parcel', 'Receipt', 'Pick from', 'Contents', 'Qty', 'Weight'], rows: lines.map((l, n) => [`${n + 1} of ${lines.length}`, l.rid, l.code, l.goods, l.qty, l.w]),
      remarksTitle: 'HOW TO PACK', remarks: lines.map((l, n) => `Parcel ${n + 1}: ${l.pack}`), fields: ['Packed by', 'Checked by'] },
    { id: ref + '-customs', title: 'Customs declaration', boxes: [...head, ['Sender', SHIPPER], ['Addressee', consignee], ['Country of destination', dest], ['Category of item', 'Sale of goods  /  Gift  /  Other: ______']],
      columns: ['No', 'Detailed description of contents', 'Qty', 'Net weight', 'Value', 'HS tariff no.', 'Origin'], rows: lines.map((l, n) => [n + 1, l.goods, l.qty, l.w, '', l.hs, '']),
      remarksTitle: 'HOW THE HS CODES WERE CHOSEN', remarks: lines.map((l, n) => `Line ${n + 1}: HS ${l.hs}. ${l.note}`), fields: ['Total value and currency', 'Signature of sender and date'] },
  ];
}
export const docText = d => [d.title.toUpperCase(), '', ...d.boxes.map(b => `${b[0]}: ${String(b[1]).replace(/\n/g, ', ')}`), '', d.columns.join(' | '), ...d.rows.map(r => r.join(' | ')), ...(d.remarks || [])].join('\n');
const paper = d => `<div class="paper"><h2>${esc(d.title)}</h2><table class="b">${chunk(d.boxes, 2).map(r => `<tr>${r.map(b => `<td><div class="l">${esc(b[0])}</div>${esc(b[1]).replace(/\n/g, '<br>')}</td>`).join('')}${r.length < 2 ? '<td></td>' : ''}</tr>`).join('')}</table>
  <table><tr>${d.columns.map(c => `<th>${esc(c)}</th>`).join('')}</tr>${d.rows.map(r => `<tr>${r.map(c => `<td>${esc(c)}</td>`).join('')}</tr>`).join('')}</table>
  ${d.remarks?.length ? `<div class="l">${esc(d.remarksTitle)}</div>${d.remarks.map(r => `<div>${esc(r)}</div>`).join('')}` : ''}${d.fields.map(f => `<div class="f">${esc(f)}</div>`).join('')}</div>`;
const chunk = (a, n) => a.reduce((o, v, i) => (i % n ? o[o.length - 1].push(v) : o.push([v]), o), []);
function printPapers(docs) { $('sheet').innerHTML = docs.map(paper).join(''); window.print(); }

// ---------- shipment prep ----------
async function prepare(x) {
  if (busy) return; busy = true; render();
  for (const p of x.parcels) {
    if (p.customs_description) continue;
    work[p.rid] = { state: 'working' }; render();
    const t0 = Date.now();
    try {
      const ph = await getDoc(doc(col('photos'), p.rid));
      if (!ph.exists()) throw new Error('no contents photo was saved for this parcel');
      const r = (await inspectInCloud(ph.data().jpg, country(x.country))).data;
      const goods = r.customs_description && r.customs_description.toLowerCase() !== 'unknown' ? r.customs_description : r.contents;
      if (!goods || goods.toLowerCase() === 'unknown') throw new Error('Gemini could not tell what is in the photo: open the parcel and take the contents again');
      await updateDoc(doc(col('receipts'), p.rid), { prep: 'ready', package_source: 'in_cloud', condition: r.condition === 'intact' ? 'ok' : r.condition, contents: r.contents || '', customs_description: goods,
        quantity: Math.max(1, r.quantity || 1), hs6: String(r.hs6 || '').replace(/\D/g, '').slice(0, 6), destination_verdict: r.destination_verdict || '', pack_summary: r.pack_summary || r.packing || '', prepared_on: 'web' });
      work[p.rid] = { state: 'ready', ms: Date.now() - t0 };
      console.log(`[Dock] prep ${p.rid} ok ms=${Date.now() - t0} hs6=${r.hs6}`);
    } catch (e) {
      const m = String(e?.message || e);
      work[p.rid] = { state: 'failed', error: /401|App Check/i.test(m) ? 'Gemini refused this browser: the site has no App Check key yet (reCAPTCHA Enterprise, set once in the Firebase console). Prepare this shipment on a dock device meanwhile.' : m.slice(0, 200) }; console.error('[Dock] prep failed', p.rid, e); }
    render();
  }
  busy = false; render();
}
async function queuePrint(x) {
  const docs = buildDocs(x, new Date().toISOString().slice(0, 10), false), at = new Date().toISOString(), b = writeBatch(db);
  x.parcels.forEach((p, i) => b.update(doc(col('receipts'), p.rid), { print_status: 'queued', print_queued_at: at, print_docs: docs.map(d => d.title), ...(i === 0 ? { shipment_docs: docs.map(d => ({ title: d.title, text: docText(d) })) } : {}) }));
  await b.commit();
}
async function ship(x) {
  const at = new Date().toISOString(), b = writeBatch(db);
  for (const p of x.parcels) b.update(doc(col('receipts'), p.rid), { status: 'shipped', shipped_at: at, shipment: `S-${x.suite}-${at.slice(0, 10)}` });
  await b.commit();
}

function render() {
  const ships = readyShipments(inStock, customers);
  // Stock
  $('stockTitle').textContent = `${inStock.length} parcels in the building`;
  $('zones').innerHTML = ['shelf', 'floor', 'dg', 'cage', 'hold'].map(z => `<div><b>${inStock.filter(r => r.location?.zone === z).length}</b>${z}</div>`).join('');
  $('stock').innerHTML = '<tr><th>Location</th><th>Suite</th><th>Receipt</th><th>Contents</th><th>Status</th></tr>' + [...inStock].sort((a, b) => String(a.location?.code).localeCompare(String(b.location?.code))).map(r =>
    `<tr><td class="code">${esc(r.location?.code)}</td><td>${esc(r.suite)}</td><td>${esc(r.rid)}</td><td>${esc(r.customs_description || (r.prep === 'pending' ? 'not analysed yet' : r.contents || ''))}</td><td>${esc(r.status)}</td></tr>`).join('');
  // Prep
  if (!ships.length) { $('prep').innerHTML = '<p class="muted">No shipment is ready. Parcels appear here once a dock device has put them away for a customer on file.</p>'; return; }
  const x = ships[0], ready = x.parcels.filter(p => p.customs_description), all = ready.length === x.parcels.length;
  const docs = ready.length ? (built[x.suite] = buildDocs(x, new Date().toISOString().slice(0, 10))) : null;
  $('prep').innerHTML = `<div class="card"><div class="muted">NEXT SHIPMENT · ${ships.length} waiting</div><h1>Suite ${esc(x.suite)} → ${esc(country(x.country))}</h1><div class="muted">${x.parcels.length} parcel${x.parcels.length === 1 ? '' : 's'} · ${lb(x.lb)}${x.held ? ` · ${x.held} more held back` : ''}</div>
    <table>${x.parcels.map(p => { const w = work[p.rid] || {}; return `<tr><td class="code">${esc(p.location?.code)}</td><td>${esc(p.rid)}</td><td>${p.customs_description ? `<span class="good">${esc(p.customs_description)}${p.quantity > 1 ? ' × ' + p.quantity : ''}</span><div class="muted">HS ${esc(hsText(p.hs6) || 'to confirm')}${w.ms ? ` · Gemini · Firebase AI Logic · ${w.ms} ms` : ''}</div>` : w.state === 'working' ? 'Gemini is looking at the contents photo…' : w.state === 'failed' ? `<span class="bad">${esc(w.error)}</span>` : '<span class="muted">contents not analysed yet</span>'}</td></tr>`; }).join('')}</table>
    <button id="doPrep" ${busy || all ? 'disabled' : ''}>${busy ? 'Preparing…' : all ? 'Prepared' : 'Prepare the shipment'}</button></div>` +
    (docs ? `<div class="card"><div class="muted">DOCUMENTS · FILLED IN FROM WHAT GEMINI FOUND</div>${docs.map((d, i) => `<div><b>${esc(d.title)}</b> <button class="ghost" data-view="${i}">View</button><button class="ghost" data-print="${i}">Print</button></div>`).join('')}
      <button id="printAll">Print all</button><button class="ghost" id="queueIt">Send to the print station</button><button class="go" id="shipIt" ${all ? '' : 'disabled'}>Picked and shipped</button><div id="viewer"></div>
      <p class="muted">Print uses this computer's printer. The copy sent to the print station says "(name on file)" in place of the consignee's name.</p></div>` : '');
  $('doPrep').onclick = () => prepare(x);
  if (docs) {
    document.querySelectorAll('[data-view]').forEach(b => b.onclick = () => { $('viewer').innerHTML = paper(docs[+b.dataset.view]); });
    document.querySelectorAll('[data-print]').forEach(b => b.onclick = () => printPapers([docs[+b.dataset.print]]));
    $('printAll').onclick = () => printPapers(docs); $('queueIt').onclick = () => queuePrint(x).then(() => tab('print')); $('shipIt').onclick = () => ship(x);
  }
}

// ---------- print station ----------
function renderQueue(list) {
  $('queue').innerHTML = list.length ? '' : '<p class="muted">Nothing is waiting to print.</p>';
  for (const j of list) {
    const el = document.createElement('div'); el.className = 'card';
    el.innerHTML = `<b>Suite ${esc(j.suite)}${j.destination ? ' → ' + esc(country(j.destination)) : ''}</b><div class="muted">${j.rids.length} parcel${j.rids.length === 1 ? '' : 's'} · ${j.docs.map(d => esc(d.title)).join(', ') || 'no documents attached'} · queued ${esc(j.at.slice(11, 16))} UTC</div>`;
    const b = document.createElement('button'); b.textContent = 'Print and mark printed'; b.disabled = !j.docs.length;
    b.onclick = async () => {
      $('sheet').innerHTML = j.docs.map(d => `<div class="paper"><h2>${esc(d.title)}</h2><pre style="white-space:pre-wrap;font:11pt ui-monospace,monospace">${esc(d.text)}</pre></div>`).join(''); window.print();
      if (!confirm(`Did the documents for suite ${j.suite} print?`)) return;
      const at = new Date().toISOString(), w = writeBatch(db); for (const rid of j.rids) w.update(doc(col('receipts'), rid), { print_status: 'printed', printed_at: at, printed_day: at.slice(0, 10) }); await w.commit();
    };
    el.appendChild(b); $('queue').appendChild(el);
  }
}

// ---------- data ----------
function listen() {
  stop.forEach(f => f()); stop = []; inStock = [];
  const where4 = code.length === 26 ? `warehouse ${code.slice(0, 4)}…` : 'demo warehouse';
  $('where').textContent = where4; $('whereLong').textContent = where4;
  stop.push(onSnapshot(query(col('receipts'), where('status', 'in', ['stored', 'dg', 'damage', 'hold'])), snap => {
    inStock = snap.docs.map(d => d.data());
    $('state').textContent = snap.metadata.fromCache ? 'offline · saved data' : 'live'; $('state').className = 'chip ' + (snap.metadata.fromCache ? 'warn' : 'ok'); render();
  }, e => { $('state').textContent = 'cannot read the warehouse: ' + e.code; $('state').className = 'chip warn'; }));
  stop.push(onSnapshot(query(col('receipts'), where('print_status', '==', 'queued')), snap => renderQueue(jobs(snap.docs.map(d => d.data()))), () => {}));
  const today = new Date().toISOString().slice(0, 10);
  stop.push(onSnapshot(query(col('receipts'), where('print_status', '==', 'printed'), where('printed_day', '==', today)), snap => { $('done').textContent = jobs(snap.docs.map(d => d.data())).map(j => `${j.suite} (${j.rids.length})`).join(' · ') || 'none yet'; }, () => {}));
}
function tab(name) {
  document.querySelectorAll('nav button').forEach(b => b.classList.toggle('on', b.dataset.tab === name));
  document.querySelectorAll('main section').forEach(s => s.classList.toggle('on', s.id === 'tab-' + name));
}

if (typeof document !== 'undefined' && $('prep')) {
  document.querySelectorAll('nav button').forEach(b => b.onclick = () => tab(b.dataset.tab));
  $('join').onclick = async () => {
    const c = cleanCode($('code').value);
    if (c.length !== 26) { $('note').textContent = `A warehouse code has 26 letters and digits. This one has ${c.length}.`; return; }
    try {
      if (!(await getDocFromServer(doc(db, 'warehouses', c, 'meta', 'info'))).exists()) { $('note').textContent = 'No warehouse has this code. It may have been replaced.'; return; }
      code = c; localStorage.setItem('warehouse.code', c); $('code').value = ''; $('note').textContent = 'This computer is now in that warehouse.'; listen();
    } catch (e) { $('note').textContent = 'Could not join: a connection is needed. (' + (e.code || e.message) + ')'; }
  };
  $('leave').onclick = () => { code = ''; localStorage.removeItem('warehouse.code'); $('note').textContent = 'Back on the demo warehouse.'; listen(); };
  const A = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
  const runCheck = () => { $('checkRows').innerHTML = '<p class="muted">running…</p>'; return firebaseCheck({ app, db, ai, appCheck, model: settings.cloud_model,
    scratch: () => ['warehouses', Array.from({ length: 26 }, () => A[Math.floor(Math.random() * 32)]).join(''), 'meta', 'check'] }, (_, rows) => { $('checkRows').innerHTML = checkHtml(rows); }); };
  $('runCheck').onclick = runCheck;
  if (!cloudEnabled) { $('state').textContent = 'no Firebase project in this build'; $('state').className = 'chip warn'; }
  else (async () => { await loadSettings().catch(() => {}); buildModels(); await signIn(); listen(); if (new URLSearchParams(location.search).has('check')) { tab('settings'); await runCheck(); } })().catch(e => { $('state').textContent = 'start failed: ' + (e.code || e.message); $('state').className = 'chip warn'; });
}
