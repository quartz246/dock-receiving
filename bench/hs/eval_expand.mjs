// Upper-bound check of the RAG design with hand-written "model" expansions: tariff terms + chapter guesses.
import fs from 'node:fs';
import { HsIndex } from '../../app/src/hsLocal.js';
const ix = new HsIndex(JSON.parse(fs.readFileSync(new URL('../../app/public/data/hs_pack.json', import.meta.url))));
const items = JSON.parse(fs.readFileSync(new URL('./items.json', import.meta.url)));
const X = JSON.parse(fs.readFileSync(new URL('./expansions_manual.json', import.meta.url)));
let t1 = 0, t8 = 0;
items.forEach((it, i) => { const x = X[i]; const r = ix.search(x.terms, 8, { chapters: x.ch }); const rank = r.findIndex(y => it.hs6.includes(y.hs6));
  if (rank === 0) t1++; if (rank >= 0) t8++; console.log(rank === 0 ? 'OK ' : rank > 0 ? `#${rank + 1} ` : 'MISS', it.q.slice(0, 40).padEnd(40), '→', r.slice(0, 3).map(y => y.hs6).join(' ')); });
console.log(`top1 ${t1}/${items.length}, top8 ${t8}/${items.length}`);
