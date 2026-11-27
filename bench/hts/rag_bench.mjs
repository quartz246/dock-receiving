// HTS RAG end to end, the app's own code path: retrieve on device (app/src/htsRag.js) -> generate with Gemini through
// Firebase AI Logic (same REST endpoint the SDK calls, App Check debug token like bench/real_shift.py; keys never printed).
// Modes per item:
//   hint   : Gemini's HS-6 from the description alone (stands in for the inspection's hs6; the control "Gemini alone")
//   rag0   : RAG with no HS-6 hint (passages = the rulings classifier only: the service's retrieval)
//   rag    : RAG as in the app (lines under the hint HS-6 + the rulings classifier)
// Usage: node bench/hts/rag_bench.mjs PORT.json OUT.json [--n-test 100] [--model gemini-3.5-flash-lite]
import fs from 'node:fs';
import os from 'node:os';
import { HtsRag, ragContext, RAG_PROMPT, validatePick } from '../../app/src/htsRag.js';

const arg = (k, d) => (process.argv.includes(k) ? process.argv[process.argv.indexOf(k) + 1] : d);
const MODEL = arg('--model', 'gemini-3.5-flash-lite'), NTEST = +arg('--n-test', 100);
const root = new URL('../../', import.meta.url);
const env = Object.fromEntries(fs.readFileSync(new URL('app/.env.local', root), 'utf8').split('\n').filter(l => l.includes('=') && !l.startsWith('#')).map(l => [l.slice(0, l.indexOf('=')), l.slice(l.indexOf('=') + 1)]));
const cfg = JSON.parse(env.VITE_FIREBASE_CONFIG.trim().replace(/^['"]|['"]$/g, ''));
const debug = JSON.parse(fs.readFileSync(os.homedir() + '/.config/configstore/firebase-appcheck.json')).tokens[cfg.appId];
const REF = { Referer: 'http://localhost:8181/' };
const ex = await fetch(`https://firebaseappcheck.googleapis.com/v1/projects/${cfg.projectId}/apps/${cfg.appId}:exchangeDebugToken?key=${cfg.apiKey}`,
  { method: 'POST', headers: { 'Content-Type': 'application/json', ...REF }, body: JSON.stringify({ debugToken: debug }) });
if (!ex.ok) { console.error('App Check exchange failed', ex.status); process.exit(1); }
const H = { 'Content-Type': 'application/json', 'x-goog-api-key': cfg.apiKey, 'X-Firebase-AppCheck': (await ex.json()).token, ...REF };
const URL_ = `https://firebasevertexai.googleapis.com/v1beta/projects/${cfg.projectId}/models/${MODEL}:generateContent`;
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function gen(system, text, schema) {
  for (let a = 0; a < 4; a++) {
    await sleep(300);
    const t = performance.now();
    const r = await fetch(URL_, { method: 'POST', headers: H, body: JSON.stringify({ systemInstruction: { parts: [{ text: system }] }, contents: [{ role: 'user', parts: [{ text }] }],
      generationConfig: { temperature: 0, responseMimeType: 'application/json', responseSchema: schema } }) }).catch(e => ({ ok: false, status: 0, e }));
    const ms = performance.now() - t;
    if (r.ok) { const d = await r.json(); const txt = d.candidates[0].content.parts.filter(p => !p.thought).map(p => p.text).join(''); return { out: JSON.parse(txt), ms }; }
    console.error('  http', r.status); await sleep(r.status === 429 ? 15000 : 2000);
  }
  return { out: null, ms: 0 };
}

const headings = JSON.parse(fs.readFileSync(new URL('app/public/data/hs6.json', root)));
const rag = new HtsRag(JSON.parse(fs.readFileSync(new URL('app/public/data/hts_rag.json', root))));
let items = JSON.parse(fs.readFileSync(process.argv[2]));
let k = 0; items = items.filter(i => i.set !== 'cbp_test' || k++ < NTEST);

const HINT_SYS = 'You are a customs classifier. Give the 6-digit Harmonized System code for the goods.';
const hintSchema = { type: 'object', properties: { hs6: { type: 'string', description: '6-digit Harmonized System code for the contents, digits only' } }, required: ['hs6'] };
const pickSchema = ps => ({ type: 'object', properties: {
  passage: { type: 'integer', description: 'number of the passage picked, like 2 for [P2]' },
  hts_code: { type: 'string', enum: ps.map(p => p.hts_code), description: 'HTS code of the picked passage, exactly as written there' },
  rulings: { type: 'array', items: { type: 'string' }, description: 'CBP ruling numbers from the passages that support the pick' },
  reason: { type: 'string' } }, required: ['passage', 'hts_code', 'rulings', 'reason'], propertyOrdering: ['passage', 'hts_code', 'rulings', 'reason'] });

async function runRag(q, hs6) {
  const r = rag.retrieve(q, hs6, headings);
  if (!r.passages.length) return { hs6: '', n: 0, retrieveMs: r.ms, genMs: 0, valid: false };
  const g = await gen(RAG_PROMPT, `Goods: ${q}\n\nPassages:\n${ragContext(r.passages)}`, pickSchema(r.passages));
  const v = validatePick(g.out, r.passages);
  const top = v?.passage || r.passages[0];
  return { hs6: top.hts_digits.slice(0, 6), hts: top.hts_code, n: r.passages.length, retrieveMs: r.ms, genMs: g.ms, valid: !!v, cited: v?.cited || [],
    modelCited: g.out?.rulings || [] };
}

for (const it of items) {
  const h = await gen(HINT_SYS, `Goods: ${it.q}`, hintSchema);
  it.hint = String(h.out?.hs6 || '').replace(/\D/g, '').slice(0, 6); it.hintMs = h.ms;
  it.rag0 = await runRag(it.q, '');
  it.rag = await runRag(it.q, it.hint);
  const ret = rag.retrieve(it.q, it.hint, headings);
  it.ragRecall = ret.passages.some(p => it.hs6.includes(p.hs6));
  process.stdout.write(`${it.set} ${it.hs6[0]} hint ${it.hint} rag0 ${it.rag0.hs6} rag ${it.rag.hs6}${it.rag.valid ? '' : ' (rejected)'} cited ${it.rag.cited.join(',')}\n`);
}
fs.writeFileSync(process.argv[3], JSON.stringify(items));
const med = a => { a = a.filter(x => x > 0).sort((x, y) => x - y); return a.length ? Math.round(a[a.length >> 1]) : 0; };
const rows = {};
for (const it of items) {
  const s = rows[it.set] ??= { n: 0, service_top1: 0, gemini_alone: 0, rag_no_hint: 0, rag_app: 0, rag_recall: 0, rejected: 0, uncited_refs: 0 };
  s.n++;
  if (it.hs6.includes(it.orig[0]?.hts_digits.slice(0, 6))) s.service_top1++;
  if (it.hs6.includes(it.hint)) s.gemini_alone++;
  if (it.hs6.includes(it.rag0.hs6)) s.rag_no_hint++;
  if (it.hs6.includes(it.rag.hs6)) s.rag_app++;
  if (it.ragRecall) s.rag_recall++;
  if (!it.rag.valid) s.rejected++;
  s.uncited_refs += it.rag.modelCited.length - it.rag.cited.length;
}
console.table(rows);
console.log(`median ms: retrieve ${med(items.map(i => i.rag.retrieveMs)) || '<1'}  generate ${med(items.map(i => i.rag.genMs))}  hint ${med(items.map(i => i.hintMs))}  passages ${med(items.map(i => i.rag.n))}`);
