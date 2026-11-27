// Demo photos for seeded parcels (they were never photographed). Real receipts get their own photo at receiving.
// Usage: node --env-file=.env.local scripts/seed_photos.mjs <thumbDir>
import { initializeApp } from 'firebase/app';
import { getAuth, signInAnonymously } from 'firebase/auth';
import { getFirestore, collection, getDocs, query, where, doc, setDoc, getDoc } from 'firebase/firestore';
import fs from 'node:fs';
const dir = process.argv[2];
const PHOTOS = [
  ['Apc_backup_ups_xs_1000_package_flap_jpg.jpg', 'Demo photo · Rjluna2, CC BY-SA 4.0, Wikimedia Commons'],
  ['Packages_on_UPS_conveyor_belt_jpg.jpg', 'Demo photo · U.S. Department of Agriculture, public domain, Wikimedia Commons'],
  ['Sticking_a_label_onto_a_parcel_for_shipp.jpg', 'Demo photo · Meanwell Packaging, CC BY 2.0, Wikimedia Commons'],
].map(([f, credit]) => ({ jpg: fs.readFileSync(`${dir}/${f}`).toString('base64'), credit }));
const app = initializeApp(JSON.parse(process.env.VITE_FIREBASE_CONFIG)); await signInAnonymously(getAuth(app));
const db = getFirestore(app);
const snap = await getDocs(query(collection(db, 'receipts'), where('seeded', '==', true)));
let n = 0, i = 0;
for (const d of snap.docs) {
  const r = d.data();
  if ((await getDoc(doc(db, 'photos', r.rid))).exists()) continue;
  const p = PHOTOS[i++ % PHOTOS.length];
  await setDoc(doc(db, 'photos', r.rid), { rid: r.rid, jpg: p.jpg, at: r.at, demo: true, credit: p.credit }); n++;
}
console.log('demo photos written', n, 'of', snap.size, 'seeded receipts; sizes', PHOTOS.map(p => p.jpg.length));
process.exit(0);
