// End-to-end check of the print station against the real project: queue two seeded receipts, let the page print them
// (print dialog and confirm stubbed), read the result back, then put the receipts back as they were.
// Usage: VITE_FIREBASE_CONFIG=… node scripts/print_e2e.mjs queue|check|restore
import { initializeApp } from 'firebase/app'; import { getAuth, signInAnonymously } from 'firebase/auth';
import { getFirestore, collection, getDocs, query, where, doc, updateDoc, getDoc, deleteField } from 'firebase/firestore';
import fs from 'node:fs';
const app = initializeApp(JSON.parse(process.env.VITE_FIREBASE_CONFIG)); await signInAnonymously(getAuth(app));
const db = getFirestore(app), mode = process.argv[2], state = process.argv[3];
if (mode === 'queue') {
  const all = (await getDocs(query(collection(db, 'receipts'), where('status', '==', 'stored')))).docs.map(d => d.data()).filter(r => r.seeded && !r.print_status);
  const by = {}; for (const r of all) (by[r.suite] ||= []).push(r);
  const [suite, list] = Object.entries(by).sort((a, b) => b[1].length - a[1].length)[0];
  const pick = list.slice(0, 2), at = new Date().toISOString();
  const docs = [{ title: 'Commercial invoice', text: `COMMERCIAL INVOICE\n\nConsignee: (name on file), Suite ${suite}\n\n1 | test goods | 1` }, { title: 'Packing list', text: `PACKING LIST\n\nConsignee: (name on file), Suite ${suite}` }];
  for (const [i, r] of pick.entries()) await updateDoc(doc(db, 'receipts', r.rid), { print_status: 'queued', print_queued_at: at, print_docs: docs.map(d => d.title), ...(i === 0 ? { shipment_docs: docs } : {}) });
  fs.writeFileSync(state, JSON.stringify({ suite, rids: pick.map(r => r.rid) }));
  console.log('queued', suite, pick.map(r => r.rid).join(' '));
} else {
  const { suite, rids } = JSON.parse(fs.readFileSync(state, 'utf8'));
  for (const rid of rids) {
    const x = (await getDoc(doc(db, 'receipts', rid))).data();
    if (mode === 'check') console.log(rid, 'print_status=' + x.print_status, 'printed_at=' + (x.printed_at ? 'set' : 'none'), 'status=' + x.status, 'seeded=' + x.seeded);
    if (mode === 'restore') { await updateDoc(doc(db, 'receipts', rid), { print_status: deleteField(), print_queued_at: deleteField(), print_docs: deleteField(), shipment_docs: deleteField(), printed_at: deleteField(), printed_day: deleteField() });
      const y = (await getDoc(doc(db, 'receipts', rid))).data(); console.log(rid, 'restored, print fields left:', Object.keys(y).filter(k => k.startsWith('print') || k === 'shipment_docs').length); }
  }
}
process.exit(0);
