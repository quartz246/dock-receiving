// Back-office check in a throwaway warehouse: setup <state> <thumb.jpg> | check <state> | cleanup <state>
import { initializeApp } from 'firebase/app'; import { getAuth, signInAnonymously } from 'firebase/auth';
import { getFirestore, doc, setDoc, getDoc, deleteDoc } from 'firebase/firestore';
import { randomInt } from 'node:crypto'; import fs from 'node:fs';
const app = initializeApp(JSON.parse(process.env.VITE_FIREBASE_CONFIG)); await signInAnonymously(getAuth(app));
const db = getFirestore(app), [mode, state, thumb] = process.argv.slice(2), A = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
if (mode === 'setup') {
  const code = Array.from({ length: 26 }, () => A[randomInt(32)]).join(''), rid = 'R-' + Array.from({ length: 7 }, () => A[randomInt(32)]).join(''), at = new Date().toISOString();
  await setDoc(doc(db, 'warehouses', code, 'meta', 'info'), { v: 1, created: at });
  await setDoc(doc(db, 'warehouses', code, 'receipts', rid), { rid, suite: 'VBX-86008', carrier: 'UPS', tracking: '', weight_lb: 11.9, condition: 'not_inspected', contents: '', customs_description: '', prep: 'pending',
    destination: 'IN', destination_verdict: '', location: { zone: 'shelf', code: 'E-07-1' }, status: 'stored', platform: 'test', at, day: at.slice(0, 10), has_photo: true });
  await setDoc(doc(db, 'warehouses', code, 'photos', rid), { rid, jpg: fs.readFileSync(thumb).toString('base64'), at });
  fs.writeFileSync(state, JSON.stringify({ code, rid }), { mode: 0o600 }); console.log('setup ok warehouse', code.slice(0, 4) + '…', rid);
} else {
  const { code, rid } = JSON.parse(fs.readFileSync(state, 'utf8'));
  if (mode === 'check') { const x = (await getDoc(doc(db, 'warehouses', code, 'receipts', rid))).data(); console.log(rid, 'prep=' + x.prep, '| goods=' + x.customs_description, '| qty=' + x.quantity, '| hs6=' + x.hs6, '| verdict=' + x.destination_verdict, '| status=' + x.status, '| print=' + (x.print_status || '-')); }
  if (mode === 'cleanup') { for (const p of [['receipts', rid], ['photos', rid], ['meta', 'info']]) await deleteDoc(doc(db, 'warehouses', code, ...p)); fs.unlinkSync(state); console.log('throwaway warehouse deleted'); }
}
process.exit(0);
