// FireDock print station: the consumer of the print queue.
// Shipment prep (iPhone, Android) writes print_status:"queued" and the documents (shipment_docs, without the
// consignee's name) on the shipment's receipts. This page listens for them, prints, and marks them printed.
// No login: an anonymous Firebase user, and the same warehouse code as the apps (empty = the demo warehouse).
import { collection, doc, onSnapshot, query, where, writeBatch } from 'firebase/firestore';
import { db, cloudEnabled, signIn } from './firebase.js';
import { fit } from './fit.js';

const $ = id => document.getElementById(id);
const ALPHABET = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
export function cleanCode(raw) {
  let s = String(raw || '').toUpperCase(); const i = s.indexOf('FIREDOCK:'); if (i >= 0) s = s.slice(i + 9);
  return [...s].map(c => c === 'O' ? '0' : (c === 'I' || c === 'L') ? '1' : c === 'U' ? 'V' : ALPHABET.includes(c) ? c : '').join('');
}
/** Receipts of one shipment that carry a queue mark -> one print job (the documents ride on the first parcel). */
export function jobs(receipts) {
  const by = new Map();
  for (const r of receipts) {
    const key = r.suite + '|' + (r.print_queued_at || '');
    const j = by.get(key) || { suite: r.suite, at: r.print_queued_at || '', rids: [], docs: [], destination: r.destination || '' };
    j.rids.push(r.rid); if (Array.isArray(r.shipment_docs) && r.shipment_docs.length) j.docs = r.shipment_docs;
    by.set(key, j);
  }
  return [...by.values()].sort((a, b) => a.at.localeCompare(b.at));
}

let code = cleanCode(localStorage.getItem('warehouse.code') || '');
let stop = [];
const col = () => code.length === 26 ? collection(db, 'warehouses', code, 'receipts') : collection(db, 'receipts');
const esc = s => String(s).replace(/[&<>]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;' }[c]));

function listen() {
  stop.forEach(f => f()); stop = [];
  $('where').textContent = code.length === 26 ? 'Warehouse ' + code.slice(0, 4) + '…' : 'Sample warehouse';
  stop.push(onSnapshot(query(col(), where('print_status', '==', 'queued')), snap => {
    $('state').textContent = snap.metadata.fromCache ? 'offline · showing saved queue' : 'live'; $('state').className = 'chip ' + (snap.metadata.fromCache ? 'warn' : 'ok');
    const list = jobs(snap.docs.map(d => d.data()));
    $('queue').innerHTML = list.length ? '' : '<p class="muted">Nothing is waiting to print.</p>';
    for (const j of list) {
      const el = document.createElement('div'); el.className = 'job';
      el.innerHTML = `<h2>Suite ${esc(j.suite)}${j.destination ? ' → ' + esc(j.destination) : ''}</h2>
        <div class="muted">${j.rids.length} parcel${j.rids.length === 1 ? '' : 's'} · ${j.docs.length} document${j.docs.length === 1 ? '' : 's'}: ${j.docs.map(d => esc(d.title)).join(', ') || 'none attached'} · queued ${esc(j.at.slice(11, 16))} UTC</div>`;
      const b = document.createElement('button'); b.textContent = 'Print and mark printed'; b.disabled = !j.docs.length; b.onclick = () => print(j);
      el.appendChild(b); $('queue').appendChild(el);
    }
    requestAnimationFrame(() => fit($('queue')));
  }, e => { $('state').textContent = 'cannot read the queue: ' + e.code; $('state').className = 'chip warn'; }));
  const today = new Date().toISOString().slice(0, 10);
  stop.push(onSnapshot(query(col(), where('print_status', '==', 'printed'), where('printed_day', '==', today)), snap => {
    $('done').textContent = jobs(snap.docs.map(d => d.data())).map(j => `${j.suite} (${j.rids.length})`).join(' · ') || 'none yet';
  }, () => {}));
}

async function print(j) {
  $('sheet').innerHTML = j.docs.map(d => `<pre><h1>${esc(d.title)}</h1>${esc(d.text)}</pre>`).join('');
  window.print();      // the browser's print dialog: any printer this computer can reach
  if (!confirm(`Did the ${j.docs.length} documents for suite ${j.suite} print?`)) return;
  const at = new Date().toISOString(), b = writeBatch(db);
  for (const rid of j.rids) b.update(doc(col(), rid), { print_status: 'printed', printed_at: at, printed_day: at.slice(0, 10) });
  await b.commit();
}

if (typeof document !== 'undefined' && $('queue')) {
  $('code').value = code;
  $('join').onclick = () => { code = cleanCode($('code').value); localStorage.setItem('warehouse.code', code); listen(); };
  if (!cloudEnabled) { $('state').textContent = 'no Firebase project in this build'; $('state').className = 'chip warn'; }
  else signIn().then(listen).catch(e => { $('state').textContent = 'sign-in failed: ' + e.code; $('state').className = 'chip warn'; });
}
