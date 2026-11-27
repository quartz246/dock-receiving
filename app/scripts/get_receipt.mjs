import { initializeApp } from 'firebase/app'; import { getAuth, signInAnonymously } from 'firebase/auth';
import { getFirestore, doc, getDoc } from 'firebase/firestore';
const app = initializeApp(JSON.parse(process.env.VITE_FIREBASE_CONFIG)); await signInAnonymously(getAuth(app));
for (const id of process.argv.slice(2)) console.log(id, (await getDoc(doc(getFirestore(app), 'receipts', id))).exists() ? 'EXISTS' : 'deleted');
process.exit(0);
