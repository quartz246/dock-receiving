// Demo data: update the destination on existing receipts after a customer's country changed.
import { initializeApp } from 'firebase/app'; import { getAuth, signInAnonymously } from 'firebase/auth';
import { getFirestore, collection, getDocs, query, where, writeBatch, doc } from 'firebase/firestore';
const MAP = { 'VBX-86008': 'IN', 'VBX-70114': 'GB' };
const app = initializeApp(JSON.parse(process.env.VITE_FIREBASE_CONFIG)); await signInAnonymously(getAuth(app));
const db = getFirestore(app); const b = writeBatch(db); let n = 0;
for (const [suite, cc] of Object.entries(MAP)) {
  const s = await getDocs(query(collection(db, 'receipts'), where('suite', '==', suite)));
  for (const d of s.docs) { const r = d.data(); if (!['stored','dg','damage','hold','shipped'].includes(r.status) || r.rid !== d.id) continue; b.update(doc(db, 'receipts', d.id), { destination: cc }); n++; }
}
await b.commit(); console.log('updated destination on', n, 'receipts'); process.exit(0);
