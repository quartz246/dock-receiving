import { initializeApp } from 'firebase/app';
import { getAuth, signInAnonymously } from 'firebase/auth';
import { getFirestore, collection, getDocs, query, where } from 'firebase/firestore';
const app = initializeApp(JSON.parse(process.env.VITE_FIREBASE_CONFIG)); await signInAnonymously(getAuth(app));
const s = await getDocs(query(collection(getFirestore(app), 'receipts'), where('status', '==', 'shipped')));
console.log('shipped on server:', s.size, s.docs.map(d => `${d.data().suite} ${d.data().location?.code} ${d.data().shipment}`));
process.exit(0);
