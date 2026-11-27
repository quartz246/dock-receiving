import fs from 'node:fs';
import { HsIndex } from '../../app/src/hsLocal.js';
const pack = JSON.parse(fs.readFileSync(new URL('../../app/public/data/hs_pack.json', import.meta.url)));
const t0 = performance.now(); const ix = new HsIndex(pack); const tb = performance.now() - t0;
const items = JSON.parse(fs.readFileSync(new URL('./items.json', import.meta.url)));
let top1 = 0, top5 = 0, top8 = 0, h4 = 0, qms = 0;
for (const it of items) {
  const q0 = performance.now(); const r = ix.search(it.q, 8); qms += performance.now() - q0;
  const rank = r.findIndex(x => it.hs6.includes(x.hs6));
  if (rank === 0) top1++; if (rank >= 0 && rank < 5) top5++; if (rank >= 0) top8++;
  if (r[0] && it.hs6.some(h => h.slice(0, 4) === r[0].hs6.slice(0, 4))) h4++;
  console.log((rank === 0 ? 'OK ' : rank > 0 ? `#${rank + 1} ` : 'MISS'), it.q.padEnd(58), '→', r.slice(0, 3).map(x => x.hs6).join(' '), '| want', it.hs6.join('/'));
}
const n = items.length;
console.log(`\nindex build ${tb.toFixed(0)} ms; search ${(qms / n).toFixed(1)} ms/query; HS6 top1 ${top1}/${n}, top5 ${top5}/${n}, top8 ${top8}/${n}; HS4 top1 ${h4}/${n}`);
