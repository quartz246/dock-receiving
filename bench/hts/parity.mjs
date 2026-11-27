// Ported retrieval (app/src/htsRag.js) vs the original service answers (orig_dump.py output).
// Usage: node bench/hts/parity.mjs ORIG.json [OUT.json]
import fs from 'node:fs';
import { HtsRag } from '../../app/src/htsRag.js';
const items = JSON.parse(fs.readFileSync(process.argv[2]));
const t0 = performance.now();
const rag = new HtsRag(JSON.parse(fs.readFileSync(new URL('../../app/public/data/hts_rag.json', import.meta.url))));
const buildMs = performance.now() - t0;
const sets = {}; const ms = [];
for (const it of items) {
  const t = performance.now(); const r = rag.classify(it.q); const dt = performance.now() - t; ms.push(dt);
  it.port = r.candidates.map(c => ({ hts_digits: c.hts_digits, confidence: c.confidence, rulings: c.rulings.map(x => x.ruling_number) }));
  const s = sets[it.set] ??= { n: 0, top1same: 0, top8same: 0, conf: 0, cites: 0, origTop1: 0, portTop1: 0, origTop5: 0, portTop5: 0 };
  const o = it.orig, p = it.port, h6 = c => c?.hts_digits.slice(0, 6);
  s.n++;
  if (h6(o[0]) === h6(p[0])) s.top1same++;
  if (JSON.stringify(o.map(c => c.hts_digits)) === JSON.stringify(p.map(c => c.hts_digits))) s.top8same++;
  if (JSON.stringify(o.map(c => c.confidence)) === JSON.stringify(p.map(c => c.confidence))) s.conf++;
  if (JSON.stringify(o.map(c => c.rulings)) === JSON.stringify(p.map(c => c.rulings))) s.cites++;
  if (it.hs6.includes(h6(o[0]))) s.origTop1++;
  if (it.hs6.includes(h6(p[0]))) s.portTop1++;
  if (o.slice(0, 5).some(c => it.hs6.includes(h6(c)))) s.origTop5++;
  if (p.slice(0, 5).some(c => it.hs6.includes(h6(c)))) s.portTop5++;
  if (h6(o[0]) !== h6(p[0]) || JSON.stringify(o.map(c => c.hts_digits)) !== JSON.stringify(p.map(c => c.hts_digits))) it.diff = true;
}
ms.sort((a, b) => a - b);
console.log(`index build ${buildMs.toFixed(0)} ms; port classify median ${ms[ms.length >> 1].toFixed(1)} ms p90 ${ms[Math.floor(ms.length * .9)].toFixed(1)} ms`);
console.table(sets);
const diffs = items.filter(i => i.diff); console.log('items with any top-8 difference:', diffs.length);
for (const d of diffs.slice(0, 5)) console.log(d.id, d.q, '\n orig', d.orig.map(c => c.hts_digits + ':' + c.score).join(' '), '\n port', d.port.map(c => c.hts_digits).join(' '));
if (process.argv[3]) fs.writeFileSync(process.argv[3], JSON.stringify(items));
