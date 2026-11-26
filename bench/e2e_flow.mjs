// Full receiving flow against real Firebase (dev server + App Check debug token): scan -> inspect -> put away -> confirm.
import puppeteer from 'puppeteer-core';
const URL = process.argv[2] || 'http://127.0.0.1:8181/';
const N = +(process.argv[3] || 3);
const shots = '/home/user/devpost/hybridai/bench/shots/';
const browser = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', ignoreDefaultArgs: true, userDataDir: '/home/user/devpost/hybridai/chrome-profile',
  args: ['--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput', '--no-first-run', '--ignore-gpu-blocklist', '--headless=new', '--no-sandbox', '--enable-unsafe-webgpu', '--use-gl=angle', '--use-angle=gl-egl', '--use-fake-ui-for-media-stream', '--use-fake-device-for-media-stream', '--window-size=430,932'] });
const page = await browser.newPage(); await page.setViewport({ width: 430, height: 932, deviceScaleFactor: 2 });
page.on('console', m => { const t = m.text(); if (m.type() === 'error' || m.type() === 'warn') console.log('PAGE', m.type(), t.slice(0, 240)); });
page.on('pageerror', e => console.log('PAGEERR', e.message));
await page.evaluateOnNewDocument(() => localStorage.setItem('dock.voice', 'off'));
await page.goto(URL); await new Promise(r => setTimeout(r, 5000));
const txt = sel => page.$eval(sel, e => e.innerText.replace(/\n+/g, ' | ')).catch(() => '');
console.log('chips', await txt('.status'));
for (let i = 0; i < N; i++) {
  const t0 = Date.now();
  await page.click('#sample');
  await page.waitForFunction(() => document.querySelector('#stepper li.active')?.dataset.step !== 'scan' || !document.getElementById('consent').hidden, { timeout: 300000 });
  if (await page.$eval('#consent', e => !e.hidden)) await page.click('#consentNo');
  console.log(`\n#${i + 1} LABEL ${((Date.now() - t0) / 1000).toFixed(1)}s`, await txt('#custCard'));
  const t1 = Date.now();
  await page.click('#sample');
  await page.waitForFunction(() => document.querySelector('#stepper li.active')?.dataset.step === 'putaway', { timeout: 120000 });
  await page.waitForFunction(() => !/Looking up/.test(document.getElementById('htsList').innerText), { timeout: 30000 }).catch(() => {});
  console.log(`#${i + 1} PARCEL ${((Date.now() - t1) / 1000).toFixed(1)}s`, await txt('#pkgCard'));
  console.log(`#${i + 1} CUSTOMS`, await txt('#customsCard'));
  console.log(`#${i + 1} PUTAWAY`, await txt('#putCard'));
  if (i === 0) await page.screenshot({ path: shots + 'flow_putaway.png', fullPage: true });
  await new Promise(r => setTimeout(r, 800));
  await page.click('#primary');
  await page.waitForFunction(() => document.querySelector('#stepper li.active')?.dataset.step === 'done', { timeout: 10000 });
  console.log(`#${i + 1} DONE`, await txt('#doneCard'));
  await page.click('#primary');
  await new Promise(r => setTimeout(r, 1500));
}
await page.click('.tabs button[data-tab="warehouse"]'); await new Promise(r => setTimeout(r, 2000));
console.log('\nWAREHOUSE', (await txt('#legend')), '| sync:', await txt('#sync'));
await page.screenshot({ path: shots + 'flow_warehouse.png', fullPage: true });
await page.click('.tabs button[data-tab="today"]'); await new Promise(r => setTimeout(r, 1000));
console.log('TODAY', (await txt('#tab-today')).slice(0, 600));
await page.screenshot({ path: shots + 'flow_today.png', fullPage: true });
await browser.close();
