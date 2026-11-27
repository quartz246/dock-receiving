// Seed a realistic warehouse for the demo: parcels for the 10 newest demo customers, placed by the same put-away
// rules the app uses (consolidation into the customer's bay, large boxes to the floor, damage to the cage).
// Writes go through the Firebase JS SDK with anonymous Auth, so the deployed security rules apply.
// Usage: node --env-file=.env.local scripts/seed.mjs
import { initializeApp } from 'firebase/app';
import { getAuth, signInAnonymously } from 'firebase/auth';
import { getFirestore, collection, getDocs, query, where, doc, setDoc, serverTimestamp } from 'firebase/firestore';
import fs from 'node:fs';
import { assignLocation, receiptId, DEFAULT_LAYOUT } from '../src/warehouse.js';
import { shipLabels } from '../src/rules.js';

const app = initializeApp(JSON.parse(process.env.VITE_FIREBASE_CONFIG));
await signInAnonymously(getAuth(app));
const db = getFirestore(app);
const customers = JSON.parse(fs.readFileSync(new URL('../public/data/demo-customers.json', import.meta.url))).slice(-10);

// Goods a forwarding warehouse really sees; HS-6 from the HS nomenclature, sizes and weights plausible.
const GOODS = [
  ['Running shoes, textile uppers', '640411', 'medium', 2.4, []], ['Cotton T-shirts', '610910', 'small', 1.1, []],
  ['Bluetooth headphones with lithium-ion battery', '851830', 'small', 0.9, ['lithium_battery'], 'in_equipment'],
  ['Laptop computer with lithium-ion battery', '847130', 'medium', 5.2, ['lithium_battery', 'fragile'], 'in_equipment'],
  ['Skin care creams', '330499', 'small', 1.6, ['liquid']], ['Vitamin supplements', '210690', 'small', 1.3, []],
  ['Kitchen stand mixer', '850940', 'large', 24, ['heavy', 'fragile']], ['Office chair, unassembled', '940130', 'oversize', 38, ['oversize', 'heavy']],
  ['Children\'s books', '490300', 'small', 3.2, []], ['Wireless router', '851762', 'small', 1.4, []],
  ['Ceramic dinnerware set', '691110', 'large', 18, ['fragile', 'heavy']], ['Car parts: brake pads', '870830', 'medium', 9.5, ['heavy']],
  ['Smartwatch with lithium-ion battery', '851762', 'small', 0.6, ['lithium_battery'], 'in_equipment'], ['Denim jeans', '620342', 'small', 2.1, []],
  ['Espresso machine', '851671', 'large', 19, ['fragile']], ['Yoga mat', '392690', 'medium', 2.8, []],
];
const CARRIERS = ['UPS', 'FedEx', 'USPS', 'OnTrac', 'DHL'];
const pick = (a, i) => a[i % a.length];
const day = d => new Date(Date.now() - d * 864e5);

const snap = await getDocs(query(collection(db, 'receipts'), where('status', 'in', ['stored', 'dg', 'damage', 'hold'])));
const inStock = snap.docs.map(d => d.data());
console.log('in stock before', inStock.length);
let n = 0;
for (const [ci, c] of customers.entries()) {
  const count = 2 + (ci * 7) % 4; // 2..5 parcels each
  for (let k = 0; k < count; k++) {
    const g = pick(GOODS, ci * 5 + k * 3);
    const [goods, hs6, size, lb, handling, lithium = 'none'] = g;
    const damaged = (ci === 2 && k === 1) || (ci === 7 && k === 0); // two damaged parcels go to the cage
    const pkg = { condition: damaged ? 'major_damage' : (k % 4 === 3 ? 'minor_damage' : 'intact'), contents: goods, customs_description: goods,
      size_class: size, handling, lithium, hs6, destination_verdict: 'allowed', quantity: 1 };
    const at = day(9 - ci * 0.7 - k * 0.15);
    const loc = assignLocation({ suite: c.suite, known: true, weightLb: lb, pkg }, inStock, DEFAULT_LAYOUT);
    const rid = receiptId();
    const status = { shelf: 'stored', floor: 'stored', dg: 'dg', cage: 'damage', hold: 'hold' }[loc.zone];
    const rec = { rid, day: at.toISOString().slice(0, 10), at: at.toISOString(), suite: c.suite, customer_status: 'match', destination: c.country,
      carrier: pick(CARRIERS, ci + k), tracking: `SEED${String(ci).padStart(2, '0')}${String(k).padStart(2, '0')}${rid.slice(2)}`, weight: `${lb} LB`, weight_lb: lb,
      sender: 'Seeded demo parcel', label_source: 'on_device', package_source: 'in_cloud', condition: pkg.condition,
      damage_notes: damaged ? 'Crushed corner, torn outer carton' : '', contents: goods, customs_description: goods, quantity: 1, size_class: size,
      lithium, hs6, hts10: '', hts_agrees_hs6: false, destination_verdict: 'allowed', handling,
      labels: shipLabels({ weight: `${lb} LB`, fragile: handling.includes('fragile'), pkg }).map(x => x.title),
      location: { zone: loc.zone, code: loc.code }, status, platform: 'seed', seeded: true, createdAt: serverTimestamp() };
    await setDoc(doc(db, 'receipts', rid), rec);
    inStock.push(rec); n++;
    console.log(c.suite, goods.padEnd(46), '→', loc.code.padEnd(7), loc.zone);
  }
}
console.log('seeded', n, 'parcels for', customers.length, 'customers');
process.exit(0);
