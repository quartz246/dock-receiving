import puppeteer from 'puppeteer-core';
const browser = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', args: ['--headless=new', '--no-sandbox', '--use-fake-ui-for-media-stream', '--use-fake-device-for-media-stream'] });
const page = await browser.newPage(); await page.setViewport({ width: 430, height: 932, deviceScaleFactor: 2 });
page.on('pageerror', e => console.log('PAGEERR', e.message));
await page.goto('http://127.0.0.1:8181/'); await new Promise(r => setTimeout(r, 5000));
for (const q of ['show me where to pick from the map', 'where are the parcels for VBX-70653', 'show me Chloe on the map', 'show the damage cage', 'show me FL-03', 'find the espresso machine']) {
  const p = await page.evaluate(q => window.dockTest.parse(q), q);
  const r = await page.evaluate(q => { const x = window.dockTest.resolveMap(q); return `${x.kind} | ${x.label}`; }, q);
  console.log(`"${q}" -> cmd=${p.cmd} -> ${r}`);
}
await page.evaluate(() => window.dockTest.utter('show me Chloe on the map')); await new Promise(r => setTimeout(r, 1200));
console.log('tab', await page.$eval('.tabs button.active', e => e.dataset.tab), '| banner', await page.$eval('#mapBanner', e => e.hidden ? '(hidden)' : e.textContent), '| pulsing', await page.$$eval('#bigMap .target', els => els.map(e => e.dataset.key).join(',')));
await page.screenshot({ path: '/home/user/devpost/hybridai/bench/shots/map_show.png' });
await page.evaluate(() => window.dockTest.utter('show me where to pick')); await new Promise(r => setTimeout(r, 1200));
console.log('tab', await page.$eval('.tabs button.active', e => e.dataset.tab), '| ship pulsing', await page.$$eval('#shipMap .target', els => els.map(e => e.dataset.key).join(',')));
await browser.close();
