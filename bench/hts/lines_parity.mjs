// /api/lines parity: the ORIGINAL service (web/app.py, running on fleet2 LAN) vs HtsRag.linesUnder, and
// /api/classify spot check against the same live service. Usage: node bench/hts/lines_parity.mjs PORT.json [http://192.0.2.10:8101]
import fs from 'node:fs';
import { HtsRag } from '../../app/src/htsRag.js';
const BASE = process.argv[3] || 'http://192.0.2.10:8101';
const rag = new HtsRag(JSON.parse(fs.readFileSync(new URL('../../app/public/data/hts_rag.json', import.meta.url))));
const items = JSON.parse(fs.readFileSync(process.argv[2]));
let n = 0, same = 0, cn = 0, csame = 0; const ms = [];
for (const it of items) {
  for (const hs6 of it.hs6.slice(0, 1)) {
    const t = performance.now(); const mine = rag.linesUnder(hs6, it.q); ms.push(performance.now() - t);
    const o = await (await fetch(`${BASE}/api/lines?${new URLSearchParams({ hs6, q: it.q })}`)).json();
    n++; const a = JSON.stringify(o.lines.map(l => [l.hts_code, l.description, l.duty_rate, l.match])), b = JSON.stringify(mine.map(l => [l.hts_code, l.description, l.duty_rate, l.match]));
    if (a === b) same++; else if (n - same <= 3) console.log('DIFF', hs6, it.q, '\n', a.slice(0, 300), '\n', b.slice(0, 300));
  }
  if (cn < 60) {
    const o = await (await fetch(`${BASE}/api/classify?${new URLSearchParams({ q: it.q.slice(0, 300) })}`)).json();
    const mine = rag.classify(it.q.slice(0, 300)); cn++;
    if (JSON.stringify(o.candidates.map(c => [c.hts_digits, c.confidence, c.rulings.map(r => r.ruling_number)])) === JSON.stringify(mine.candidates.map(c => [c.hts_digits, c.confidence, c.rulings.map(r => r.ruling_number)]))) csame++;
  }
}
ms.sort((x, y) => x - y);
console.log(`/api/lines identical (codes, descriptions, duty, match): ${same}/${n}; port median ${ms[ms.length >> 1].toFixed(2)} ms`);
console.log(`/api/classify vs live service identical (codes, confidence, cited rulings): ${csame}/${cn}`);
