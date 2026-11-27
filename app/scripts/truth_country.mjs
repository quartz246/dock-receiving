import { initializeApp } from 'firebase/app'; import { getAuth, signInAnonymously } from 'firebase/auth';
import { getFirestore, collection, getDocs, query, where } from 'firebase/firestore';
const app = initializeApp(JSON.parse(process.env.VITE_FIREBASE_CONFIG)); await signInAnonymously(getAuth(app));
const s = await getDocs(query(collection(getFirestore(app), 'receipts'), where('status', 'in', ['stored', 'dg', 'damage', 'hold'])));
const by = {}; for (const d of s.docs) { const r = d.data(); (by[r.destination] ||= []).push(`${r.suite} ${r.location?.code}`); }
console.log(JSON.stringify(by.BR), '| IL', JSON.stringify(by.IL)); process.exit(0);
