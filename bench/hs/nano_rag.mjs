// Real on-device test: Gemini Nano (Chrome Prompt API) does query rewrite + chapter guess, local BM25 retrieves, Nano picks.
import puppeteer from 'puppeteer-core';
import fs from 'node:fs';
const items = JSON.parse(fs.readFileSync(new URL('./items.json', import.meta.url)));
const browser = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', ignoreDefaultArgs: true, userDataDir: '/home/user/devpost/hybridai/chrome-profile',
  args: ['--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput', '--no-first-run', '--headless=new', '--no-sandbox', '--enable-unsafe-webgpu', '--use-gl=angle', '--use-angle=gl-egl'] });
const page = await browser.newPage();
page.on('pageerror', e => console.log('PAGEERR', e.message));
await page.goto('http://127.0.0.1:8181/');
console.log('nano', await page.evaluate(async () => { const o = { expectedInputs: [{ type: 'text' }, { type: 'image' }], expectedOutputs: [{ type: 'text', languages: ['en'] }] }; if (await LanguageModel.availability(o) !== 'available') (await LanguageModel.create(o)).destroy(); return LanguageModel.availability(o); }));
const res = await page.evaluate(async items => {
  const { HsIndex } = await import('/src/hsLocal.js');
  const ix = new HsIndex(await (await fetch('/data/hs_pack.json')).json());
  const CH = await (await fetch('/data/hs_chapters.json')).json();
  const chList = Object.entries(CH).filter(([c]) => +c <= 97).map(([c, t]) => `${c} ${t}`).join('\n');
  const lm = await LanguageModel.create({ expectedInputs: [{ type: 'text' }], expectedOutputs: [{ type: 'text', languages: ['en'] }], temperature: 0.1, topK: 1 });
  const out = [];
  for (const it of items) {
    const t0 = performance.now();
    const s1 = await lm.clone();
    const ex = JSON.parse(await s1.prompt(`You classify goods for customs (Harmonized System). Item: "${it.q}".
HS chapters:\n${chList}\n
Return JSON: terms = the item restated in the words the HS tariff uses (material, function, kind; 6-12 words, include the common name too), chapters = the 2 chapters from the list above that most likely contain it.`,
      { responseConstraint: { type: 'object', properties: { terms: { type: 'string' }, chapters: { type: 'array', items: { type: 'string', enum: Object.keys(CH).filter(c => +c <= 97) }, minItems: 1, maxItems: 2 } }, required: ['terms', 'chapters'] } }));
    s1.destroy();
    const t1 = performance.now();
    const cands = ix.search(ex.terms + ' ' + it.q, 8, { chapters: ex.chapters, boost: Number(window.BOOST || 1.0) });
    const t2 = performance.now();
    const s2 = await lm.clone();
    const pick = JSON.parse(await s2.prompt(`Item: "${it.q}". Choose the correct Harmonized System subheading from these candidates:\n${cands.map(c => `${c.hs6}: ${c.desc}${c.example ? ' (e.g. ' + c.example + ')' : ''}`).join('\n')}\nReturn JSON {"hs6": one of the codes}.`,
      { responseConstraint: { type: 'object', properties: { hs6: { type: 'string', enum: cands.map(c => c.hs6) } }, required: ['hs6'] } }));
    s2.destroy();
    const s3 = await lm.clone();
    const heads = [...new Set(cands.map(c => c.hs6.slice(0, 4)))];
    const pick4 = JSON.parse(await s3.prompt(`Item: "${it.q}". Which 4-digit HS heading is correct?\n${heads.map(h => `${h}: ${cands.find(c => c.hs6.startsWith(h)).desc.split(' — ')[0]}`).join('\n')}\nReturn JSON {"h4": one of the codes}.`,
      { responseConstraint: { type: 'object', properties: { h4: { type: 'string', enum: heads } }, required: ['h4'] } }));
    s3.destroy();
    const within = cands.filter(c => c.hs6.startsWith(pick4.h4));
    const pick2 = within.length === 1 ? within[0].hs6 : (within.find(c => c.hs6 === pick.hs6)?.hs6 || within[0].hs6);
    const t3 = performance.now();
    out.push({ q: it.q, want: it.hs6, terms: ex.terms, ch: ex.chapters, cands: cands.map(c => c.hs6), pick: pick.hs6, pick2, ms: [t1 - t0, t2 - t1, t3 - t2].map(Math.round) });
  }
  return out;
}, items);
fs.writeFileSync(new URL('./nano_rag_last.json', import.meta.url), JSON.stringify(res, null, 1));
let top1 = 0, inC = 0, h4 = 0, tot = 0;
for (const r of res) {
  const ok = r.want.includes(r.pick), inc = r.cands.some(c => r.want.includes(c)); top1 += ok; inC += inc; h4 += r.want.some(w => w.slice(0, 4) === r.pick.slice(0, 4)); tot += r.ms.reduce((a, b) => a + b, 0);
  console.log(ok ? 'OK  ' : inc ? 'PICK' : 'MISS', r.q.slice(0, 38).padEnd(38), '→', r.pick, '| ch', r.ch.join(','), '|', r.terms.slice(0, 50), '|', r.ms.join('/'), 'ms');
}
const n = res.length;
console.log(`\nNano RAG: HS6 correct ${top1}/${n}; HS4 correct ${h4}/${n}; right code in candidates ${inC}/${n}; avg ${(tot / n / 1000).toFixed(2)} s/item (rewrite/search/pick)`);
await browser.close();
