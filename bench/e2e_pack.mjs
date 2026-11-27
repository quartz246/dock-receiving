import puppeteer from 'puppeteer-core';
const browser = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', args: ['--headless=new', '--no-sandbox', '--use-fake-ui-for-media-stream', '--use-fake-device-for-media-stream'] });
const page = await browser.newPage(); await page.setViewport({ width: 430, height: 932, deviceScaleFactor: 2 });
page.on('pageerror', e => console.log('PAGEERR', e.message));
await page.evaluateOnNewDocument(() => localStorage.setItem('dock.voice', 'off'));
await page.goto('http://127.0.0.1:8181/'); await new Promise(r => setTimeout(r, 5000));
await page.click('#sample');
await page.waitForFunction(() => document.querySelector('#stepper li.active')?.dataset.step !== 'scan' || !document.getElementById('consent').hidden, { timeout: 120000 });
if (await page.$eval('#consent', e => !e.hidden)) await page.click('#consentNo');
for (const f of ['pkg3.jpg', 'pkg2.jpg']) {
  const [ch] = await Promise.all([page.waitForFileChooser(), page.click('label.btn.ghost')]); await ch.accept(['/home/user/devpost/hybridai/app/public/data/' + f]);
  await page.waitForFunction(() => document.querySelector('#stepper li.active')?.dataset.step === 'putaway', { timeout: 120000 });
  await page.waitForFunction(() => !/Looking up/.test(document.getElementById('htsList').innerText), { timeout: 30000 }).catch(() => {});
  await new Promise(r => setTimeout(r, 800));
  for (const id of ['contentsCard', 'packCard']) console.log(f, id, await page.$eval('#' + id, e => e.innerText.replace(/\n+/g, ' | ')));
  if (f === 'pkg3.jpg') await page.screenshot({ path: '/home/user/devpost/hybridai/bench/shots/pack.png', fullPage: true });
  await page.evaluate(() => { document.querySelector('#stepper li.active'); }); await page.evaluate(() => window.dockTest.utter('next')); await new Promise(r => setTimeout(r, 800));
  await page.click('#sample');
  await page.waitForFunction(() => document.querySelector('#stepper li.active')?.dataset.step !== 'scan' || !document.getElementById('consent').hidden, { timeout: 120000 });
  if (await page.$eval('#consent', e => !e.hidden)) await page.click('#consentNo');
}
await browser.close();
