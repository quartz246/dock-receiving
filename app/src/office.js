// FireDock back office (web): the cloud half. Stock, shipment prep with Gemini, documents, print station.
// No login: an anonymous Firebase user and the same warehouse code as the apps (none = the demo warehouse).
// Receiving is not here on purpose: labels are read on the dock devices and never go to a cloud model.
import { collection, doc, getDoc, getDocFromServer, onSnapshot, query, updateDoc, where, writeBatch } from 'firebase/firestore';
import { app, ai, db, appCheck, cloudEnabled, signIn, loadSettings, settings, warehouseLabel } from './firebase.js';
import { firebaseCheck, checkHtml } from './fbcheck.js';
import { buildModels, inspectInCloud } from './ai.js';
import { readyShipments } from './shipping.js';
import { cleanCode, jobs } from './print.js';
import { fit, showPaper } from './fit.js';
import { EEI_THRESHOLD, eeiLines, draftEEI, draftChecklist, draftDG, eeiDoc, dgDoc, hasLithium } from './paperwork.js';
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
const values = JSON.parse(localStorage.getItem('declared.values') || '{}');   // rid -> declared value in USD, typed here
const paper2 = {};      // suite -> { key, busy, eei, checklist, dg: { rid: draft } }
const auto = {};        // rid -> a background prepare was started for it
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
export const paper = d => `<div class="paper"><h2>${esc(d.title)}</h2><table class="b">${chunk(d.boxes, 2).map(r => `<tr>${r.map(b => `<td><div class="l">${esc(b[0])}</div>${esc(b[1]).replace(/\n/g, '<br>')}</td>`).join('')}${r.length < 2 ? '<td></td>' : ''}</tr>`).join('')}</table>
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
        quantity: Math.max(1, r.quantity || 1), hs6: String(r.hs6 || '').replace(/\D/g, '').slice(0, 6), destination_verdict: r.destination_verdict || '', pack_summary: r.pack_summary || r.packing || '', lithium: r.lithium || 'none', prepared_on: 'web' });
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
  requestAnimationFrame(() => fit($('stock'), 1));
  // Prep
  if (!ships.length) { $('prep').innerHTML = '<p class="muted">No shipment is ready. Parcels appear here once a dock device has put them away for a customer on file.</p>'; return; }
  const x = ships[0], ready = x.parcels.filter(p => p.customs_description), all = ready.length === x.parcels.length;
  const today = new Date().toISOString().slice(0, 10);
  const docs = ready.length ? (built[x.suite] = [...buildDocs(x, today), ...extraDocs(x, today)]) : null;
  // In the background, before anyone picks: prepare what is not prepared yet, then the checklist and the filings.
  if (!busy && !all) { const todo = x.parcels.filter(p => !p.customs_description && !auto[p.rid]); if (todo.length) { todo.forEach(p => auto[p.rid] = true); setTimeout(() => prepare(x), 0); } }
  if (all) setTimeout(() => paperwork(x), 0);
  $('prep').innerHTML = `<div class="card" data-name="Shipment"><div class="muted">NEXT SHIPMENT · ${ships.length} waiting</div><h1>Suite ${esc(x.suite)} → ${esc(country(x.country))}</h1><div class="muted">${x.parcels.length} parcel${x.parcels.length === 1 ? '' : 's'} · ${lb(x.lb)}${x.held ? ` · ${x.held} more held back` : ''}</div>
    <table>${x.parcels.map(p => { const w = work[p.rid] || {}; return `<tr><td class="code">${esc(p.location?.code)}</td><td>${esc(p.rid)}</td><td>${p.customs_description ? `<span class="good">${esc(p.customs_description)}${p.quantity > 1 ? ' × ' + p.quantity : ''}</span><div class="muted">HS ${esc(hsText(p.hs6) || 'to confirm')}${w.ms ? ` · Gemini · Firebase AI Logic · ${w.ms} ms` : ''}</div>` : w.state === 'working' ? 'Gemini is looking at the contents photo…' : w.state === 'failed' ? `<span class="bad">${esc(w.error)}</span>` : '<span class="muted">contents not analysed yet</span>'}</td></tr>`; }).join('')}</table>
    <button id="doPrep" ${busy || all ? 'disabled' : ''}>${busy ? 'Preparing…' : all ? 'Prepared' : 'Prepare the shipment'}</button></div>` +
    (docs ? `<div class="card" data-name="Documents"><div class="muted">DOCUMENTS · FILLED IN FROM WHAT GEMINI FOUND</div><div class="docs">${docs.map((d, i) => `<button data-view="${i}">${esc(d.title)}</button>`).join('')}</div>
      <button id="printAll">Print all</button><button class="ghost" id="queueIt">Send to the print station</button><button class="go" id="shipIt" ${all ? '' : 'disabled'}>Picked and shipped</button><div id="viewer"></div>
      <p class="muted">Print uses this computer's printer. The copy sent to the print station says "(name on file)" in place of the consignee's name.</p></div>` : '');
  $('prep').insertAdjacentHTML('beforeend', paperworkHtml(x));
  document.querySelectorAll('.val').forEach(el => el.onchange = () => { const v = parseFloat(el.value.replace(/[^0-9.]/g, '')) || 0; if (v) values[el.dataset.rid] = v; else delete values[el.dataset.rid]; localStorage.setItem('declared.values', JSON.stringify(values)); render(); });
  document.querySelectorAll('.tick').forEach(el => el.onchange = () => tick(x, +el.dataset.i));
  if ($('retryPaper')) $('retryPaper').onclick = () => { paper2[x.suite].key = ''; paperwork(x); };
  $('doPrep').onclick = () => prepare(x);
  deck();
  if (docs) {
    document.querySelectorAll('[data-view]').forEach(b => b.onclick = () => showPaper(paper(docs[+b.dataset.view]), () => printPapers([docs[+b.dataset.view]])));
    document.querySelectorAll('[data-print]').forEach(b => b.onclick = () => printPapers([docs[+b.dataset.print]]));
    $('printAll').onclick = () => printPapers(docs); $('queueIt').onclick = () => queuePrint(x).then(() => tab('print')); $('shipIt').onclick = () => ship(x);
  }
}

// ---------- checklist, dangerous goods sheet, export filing (same as the iPhone) ----------
// Runs by itself once every parcel of the shipment is prepared, and again when a declared value changes.
async function paperwork(x) {
  const key = x.parcels.map(p => `${p.rid}=${Math.round(values[p.rid] || 0)}:${p.customs_description || ''}`).join(',');
  const st = paper2[x.suite] ||= { dg: {} };
  if (st.key === key || st.busy) return;
  st.busy = true; st.key = key; render();
  const dest = country(x.country), first = x.parcels[0];
  try {
    st.eei = await draftEEI(x, x.parcels, values, dest);
    for (const p of x.parcels.filter(hasLithium)) if (!st.dg[p.rid]) { try { st.dg[p.rid] = await draftDG(p, dest); } catch (e) { st.dg[p.rid] = { error: String(e?.message || e).slice(0, 160), marks: [], citations: [] }; } }
    st.checklist = await draftChecklist(x, x.parcels, values, dest, !!st.eei?.required, st.checklist || first.checklist || []);
    // saved only when Gemini wrote it, or when nothing was saved before: a refused call must not replace a good list
    if (st.checklist.some(i => i.by !== 'rule') || !(first.checklist || []).length) { if (st.checklist.length) await updateDoc(doc(col('receipts'), first.rid), { checklist: st.checklist }); }
    else if ((first.checklist || []).length) st.checklist = first.checklist;
  } catch (e) { console.error('[Dock] paperwork failed', e); }
  st.busy = false; render();
}
async function tick(x, i) {
  const st = paper2[x.suite]; if (!st?.checklist?.[i]) return;
  st.checklist[i].done = !st.checklist[i].done; render();
  await updateDoc(doc(col('receipts'), x.parcels[0].rid), { checklist: st.checklist });
}
function extraDocs(x, date) {
  const st = paper2[x.suite], dest = country(x.country), out = [];
  if (!st) return out;
  for (const p of x.parcels) if (st.dg[p.rid] && !st.dg[p.rid].error) out.push(dgDoc(x, p, st.dg[p.rid], dest, date));
  if (st.eei?.required) out.push(eeiDoc(x, st.eei, x.parcels, values, dest, SHIPPER, date));
  return out;
}
function paperworkHtml(x) {
  const st = paper2[x.suite] || { dg: {} }, list = st.checklist || x.parcels[0].checklist || [], over = eeiLines(x.parcels, values);
  const vals = `<div class="card" data-name="Value · filing"><div class="muted">DECLARED VALUE · A LINE OVER USD ${EEI_THRESHOLD.toLocaleString('en-US')} NEEDS AN EXPORT FILING (RULE IN THE APP)</div>
    <table>${x.parcels.map((p, i) => `<tr><td>Line ${i + 1}</td><td>${esc(p.customs_description || 'not analysed yet')}</td><td>USD <input class="val" data-rid="${esc(p.rid)}" inputmode="numeric" value="${values[p.rid] ? Math.round(values[p.rid]) : ''}" placeholder="value" style="width:110px"></td><td>${(values[p.rid] || 0) > EEI_THRESHOLD ? '<span class="bad">over $2,500 · export filing</span>' : ''}</td></tr>`).join('')}</table>
    ${over.length ? `<p><b>Export filing needed</b> for line${over.length === 1 ? '' : 's'} ${over.map(l => l.n).join(', ')}. ${st.eei?.prepared ? `<span class="good">Prepared by Gemini · Firebase AI Logic · ${st.eei.ms} ms · ready to file.</span> Licence ${esc(st.eei.licenseCode)}, code ${esc(st.eei.exportInfoCode)}, origin ${esc(st.eei.origin)}. ${esc(st.eei.note)}` : st.busy ? 'Gemini is preparing it…' : st.eei ? `<span class="bad">Needed · could not prepare.</span> <button class="ghost" id="retryPaper">Retry</button>` : ''}</p>` : '<p class="muted">No line is over USD 2,500: no export filing is needed for value.</p>'}</div>`;
  const check = `<div class="card" data-name="Checklist"><div class="muted">SHIPMENT CHECKLIST · BUILT BY FIREBASE AI FROM CONTENTS, DESTINATION AND CUSTOMS${st.busy ? ' · working…' : ''}</div>
    <div class="rows">${list.length ? list.map((c, i) => `<label style="display:flex;gap:10px;align-items:flex-start;padding:7px 0;border-bottom:1px solid var(--line);cursor:pointer"><input type="checkbox" class="tick" data-i="${i}" ${c.done ? 'checked' : ''} style="width:20px;height:20px;margin-top:2px">
      <span><b>${esc(c.task)}</b><div class="muted">${esc(c.why)} · ${esc(c.kind)} · ${esc(c.by)}</div></span></label>`).join('') : `<p class="muted">${st.busy ? 'Gemini is writing the checklist…' : 'The checklist appears once every parcel is prepared.'}</p>`}</div></div>`;
  return vals + check;
}

// ---------- one screen: the shipment prep is a deck of cards, one shown at a time ----------
let deckOn = 0;
function deck() {
  const prep = $('prep'), cards = [...prep.querySelectorAll(':scope > .card')];
  let seg = $('deckSeg'); if (!seg) { seg = document.createElement('div'); seg.id = 'deckSeg'; seg.className = 'seg'; prep.before(seg); }
  seg.hidden = cards.length < 2;
  deckOn = Math.min(deckOn, cards.length - 1);
  seg.innerHTML = cards.map((c, i) => `<button class="${i === deckOn ? 'on' : ''}" data-i="${i}">${esc(c.dataset.name || 'More')}</button>`).join('');
  seg.querySelectorAll('button').forEach(b => b.onclick = () => { deckOn = +b.dataset.i; deck(); });
  cards.forEach((c, i) => c.hidden = cards.length > 1 && i !== deckOn);
  requestAnimationFrame(() => { const c = cards[deckOn]; if (!c) return; const r = c.querySelector('.rows') || c.querySelector('table'); if (r) { r.classList.add('rows'); fit(r); } });
}
const fitPage = () => { fit($('stock'), 1); fit($('queue')); fit($('checkRows')); deck(); };
addEventListener('resize', () => { clearTimeout(fitPage.t); fitPage.t = setTimeout(fitPage, 80); });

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
  requestAnimationFrame(() => fit($('queue')));
}

// ---------- data ----------
function listen() {
  stop.forEach(f => f()); stop = []; inStock = [];
  const where4 = code.length === 26 ? `warehouse ${code.slice(0, 4)}…` : 'demo warehouse';
  $('where').textContent = code.length === 26 ? `Warehouse ${code.slice(0, 4)}…` : 'Sample warehouse'; $('whereLong').textContent = where4;
  stop.push(onSnapshot(query(col('receipts'), where('status', 'in', ['stored', 'dg', 'damage', 'hold'])), snap => {
    inStock = snap.docs.map(d => d.data());
    $('state').textContent = snap.metadata.fromCache ? 'offline · saved data' : 'live'; $('state').className = 'chip ' + (snap.metadata.fromCache ? 'warn' : 'ok'); render();
  }, e => { $('state').textContent = 'cannot read the warehouse: ' + e.code; $('state').className = 'chip warn'; }));
  stop.push(onSnapshot(query(col('receipts'), where('print_status', '==', 'queued')), snap => renderQueue(jobs(snap.docs.map(d => d.data()))), () => {}));
  const today = new Date().toISOString().slice(0, 10);
  stop.push(onSnapshot(query(col('receipts'), where('print_status', '==', 'printed'), where('printed_day', '==', today)), snap => { $('done').textContent = jobs(snap.docs.map(d => d.data())).map(j => `${j.suite} (${j.rids.length})`).join(' · ') || 'none yet'; }, () => {}));
}
function tab(name) {
  requestAnimationFrame(fitPage);
  document.querySelectorAll('nav button[data-tab]').forEach(b => b.classList.toggle('on', b.dataset.tab === name));
  document.querySelectorAll('main section').forEach(s => s.classList.toggle('on', s.id === 'tab-' + name));
}

if (typeof document !== 'undefined' && $('prep')) {
  document.querySelectorAll('nav button[data-tab]').forEach(b => b.onclick = () => tab(b.dataset.tab));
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
    scratch: () => ['warehouses', Array.from({ length: 26 }, () => A[Math.floor(Math.random() * 32)]).join(''), 'meta', 'check'] }, (_, rows) => { $('checkRows').innerHTML = checkHtml(rows); requestAnimationFrame(() => fit($('checkRows'))); }); };
  $('runCheck').onclick = runCheck;
  if (!cloudEnabled) { $('state').textContent = 'no Firebase project in this build'; $('state').className = 'chip warn'; }
  else (async () => { await loadSettings().catch(() => {}); buildModels(); await signIn(); listen(); if (new URLSearchParams(location.search).has('check')) { tab('settings'); await runCheck(); } })().catch(e => { $('state').textContent = 'start failed: ' + (e.code || e.message); $('state').className = 'chip warn'; });
}
