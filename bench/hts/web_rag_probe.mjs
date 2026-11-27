// The web app's own RAG path in Chrome (dev server, App Check debug token): rules.js htsClassify + ai.js htsPickRag
// (Firebase AI Logic SDK, PREFER_IN_CLOUD). Usage: node bench/hts/web_rag_probe.mjs [http://127.0.0.1:8181/]
import puppeteer from 'puppeteer-core';
const URL = process.argv[2] || 'http://127.0.0.1:8181/';
const browser = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', args: ['--headless=new', '--no-sandbox'], protocolTimeout: 120000 });
const page = await browser.newPage();
page.on('console', m => { const t = m.text(); if (/\[Dock\] rag/.test(t)) console.log('PAGE', t); });
await page.goto(URL); await new Promise(r => setTimeout(r, 5000));
for (const [q, hs6] of [["Women's knit and woven tops", '611020'], ['Tonies audio figurines', '950300'], ['Frigidaire Gallery 7.0 cu ft chest freezer', '841830'], ['Mother-of-pearl darbuka drums', ''], ['Maggy London sequin dress', '']]) {
  const r = await page.evaluate(async (q, hs6) => {
    const { htsClassify } = await import('/src/rules.js'); const { htsPickRag } = await import('/src/ai.js');
    const t = performance.now(); const h = await htsClassify(q, hs6, htsPickRag);
    return { ms: Math.round(performance.now() - t), top: h?.lines?.[0]?.hts_code, rulings: h?.lines?.[0]?.rulings, rag: h?.rag };
  }, q, hs6);
  console.log(JSON.stringify({ q, hs6, ...r }));
}
await browser.close();
