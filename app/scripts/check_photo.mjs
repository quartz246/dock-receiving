import { initializeApp } from 'firebase/app'; import { getAuth, signInAnonymously } from 'firebase/auth';
import { getFirestore, collection, getDocs, query, where, orderBy, limit } from 'firebase/firestore';
const app = initializeApp(JSON.parse(process.env.VITE_FIREBASE_CONFIG)); await signInAnonymously(getAuth(app));
const db = getFirestore(app);
const s = await getDocs(query(collection(db, 'photos'), where('demo', '==', false)));
const all = await getDocs(collection(db, 'photos'));
const real = all.docs.filter(d => !d.data().demo);
console.log('photos total', all.size, 'real (captured at receiving)', real.length, real.map(d => `${d.id} ${Math.round(d.data().jpg.length / 1024)}KB`));
process.exit(0);
