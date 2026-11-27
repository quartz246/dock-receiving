// Score rag_bench.mjs output; a model call that failed (429 x4) is LOST, not a miss, and leaves that item out of
// the model columns. Usage: node bench/hts/score.mjs RAG.json
import fs from 'node:fs';
const items = JSON.parse(fs.readFileSync(process.argv[2]));
const rows = {};
const pct = (a, b) => `${a}/${b} (${Math.round(100 * a / b)}%)`;
for (const it of items) {
  const s = rows[it.set] ??= { n: 0, svc: 0, svcTop5: 0, ok: 0, hint: 0, rag0: 0, rag: 0, recall: 0, rejected: 0, lost: 0, agree: 0 };
  const h6 = c => c?.hts_digits.slice(0, 6);
  s.n++;
  if (it.hs6.includes(h6(it.orig[0]))) s.svc++;
  if (it.orig.slice(0, 5).some(c => it.hs6.includes(h6(c)))) s.svcTop5++;
  if (it.port[0]?.hts_digits === it.orig[0]?.hts_digits) s.agree++;
  const lost = !it.hintMs || !it.rag0.genMs || !it.rag.genMs;
  if (lost) { s.lost++; continue; }
  s.ok++;
  if (it.hs6.includes(it.hint)) s.hint++;
  if (it.hs6.includes(it.rag0.hs6)) s.rag0++;
  if (it.hs6.includes(it.rag.hs6)) s.rag++;
  if (it.ragRecall) s.recall++;
  if (!it.rag.valid || !it.rag0.valid) s.rejected++;
}
const out = Object.entries(rows).map(([k, s]) => ({ set: k, n: s.n, 'port=orig top1': pct(s.agree, s.n), 'service top1': pct(s.svc, s.n), 'service top5': pct(s.svcTop5, s.n),
  'scored (not lost)': s.ok, 'Gemini alone': pct(s.hint, s.ok), 'RAG no hint': pct(s.rag0, s.ok), 'RAG app': pct(s.rag, s.ok), 'label in passages': pct(s.recall, s.ok), rejected: s.rejected }));
console.table(out);
const med = a => { a = a.filter(x => x > 0).sort((x, y) => x - y); return a.length ? Math.round(a[a.length >> 1]) : 0; };
const p90 = a => { a = a.filter(x => x > 0).sort((x, y) => x - y); return a.length ? Math.round(a[Math.floor(a.length * 0.9)]) : 0; };
const g = items.map(i => i.rag.genMs);
console.log(`generate (cloud, incl. network) median ${med(g)} ms p90 ${p90(g)} ms; retrieve median ${med(items.map(i => i.rag.retrieveMs)) || '<1'} ms`);
console.log('real5:', items.filter(i => i.set === 'real5').map(i => `${i.id}: label ${i.hs6[0]} hint ${i.hint} rag ${i.rag.hts} cited ${i.rag.cited.join(',') || '-'}`).join('\n  '));
