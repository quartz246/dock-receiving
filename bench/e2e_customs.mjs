// End-to-end web test: label (hybrid) -> package (cloud) -> customs (HTS) -> labels. Dev server with App Check debug token.
import puppeteer from 'puppeteer-core';
const URL = process.argv[2] || 'http://127.0.0.1:8181/';
const shots = '/home/user/devpost/hybridai/bench/shots/';
const browser = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', ignoreDefaultArgs: true, userDataDir: '/home/user/devpost/hybridai/chrome-profile',
  args: ['--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput', '--no-first-run', '--ignore-gpu-blocklist', '--headless=new', '--no-sandbox', '--enable-unsafe-webgpu', '--use-gl=angle', '--use-angle=gl-egl', '--use-fake-ui-for-media-stream', '--use-fake-device-for-media-stream', '--window-size=430,932'] });
const page = await browser.newPage(); await page.setViewport({ width: 430, height: 932, deviceScaleFactor: 2 });
page.on('console', m => { const t = m.text(); if (!/Download the React|DevTools/.test(t)) console.log('PAGE', m.type(), t.slice(0, 300)); });
page.on('pageerror', e => console.log('PAGEERR', e.message));
await page.goto(URL); await new Promise(r => setTimeout(r, 4000));
console.log('pill', await page.$eval('#device', e => e.textContent).catch(() => '?'));
const t0 = Date.now();
await page.click('#sample');
await page.waitForFunction(() => !document.getElementById('result').hidden && document.getElementById('labelSrc').textContent, { timeout: 300000 });
console.log('LABEL', ((Date.now() - t0) / 1000).toFixed(1) + 's', await page.$eval('#labelCard', e => e.innerText.replace(/\n+/g, ' | ')));
if (await page.$eval('#consent', e => !e.hidden)) await page.click('#consentNo');
await new Promise(r => setTimeout(r, 500));
const t1 = Date.now();
await page.click('#sample');
await page.waitForFunction(() => { const c = document.getElementById('customsCard'); return c && !c.hidden && !/Looking up/.test(document.getElementById('htsList').innerText); }, { timeout: 120000 });
console.log('PACKAGE+CUSTOMS', ((Date.now() - t1) / 1000).toFixed(1) + 's');
for (const id of ['pkgCard', 'customsCard', 'labelsCard']) console.log(id, await page.$eval('#' + id, e => e.innerText.replace(/\n+/g, ' | ')));
await page.screenshot({ path: shots + 'customs.png', fullPage: true });
console.log('footer', await page.$eval('footer', e => e.innerText.replace(/\n+/g, ' ')));
await browser.close();
