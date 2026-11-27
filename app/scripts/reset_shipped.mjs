// Demo reset: seeded parcels that were marked shipped during takes go back on the shelf (status stored).
import { initializeApp } from 'firebase/app'; import { getAuth, signInAnonymously } from 'firebase/auth';
import { getFirestore, collection, getDocs, query, where, writeBatch, doc, deleteField } from 'firebase/firestore';
const app = initializeApp(JSON.parse(process.env.VITE_FIREBASE_CONFIG)); await signInAnonymously(getAuth(app));
const db = getFirestore(app);
const s = await getDocs(query(collection(db, 'receipts'), where('status', '==', 'shipped')));
const b = writeBatch(db); let n = 0;
for (const d of s.docs) if (d.data().seeded) { b.update(doc(db, 'receipts', d.id), { status: 'stored', shipped_at: deleteField(), shipment: deleteField() }); n++; }
await b.commit();
console.log('restored', n, 'seeded parcels to stored:', [...new Set(s.docs.filter(d => d.data().seeded).map(d => d.data().suite))]);
process.exit(0);
