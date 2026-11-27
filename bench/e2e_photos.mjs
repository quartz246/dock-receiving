import puppeteer from 'puppeteer-core';
const browser = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', args: ['--headless=new', '--no-sandbox', '--use-fake-ui-for-media-stream', '--use-fake-device-for-media-stream'] });
const page = await browser.newPage(); await page.setViewport({ width: 430, height: 932, deviceScaleFactor: 2 });
page.on('pageerror', e => console.log('PAGEERR', e.message));
await page.evaluateOnNewDocument(() => localStorage.setItem('dock.voice', 'off'));
await page.goto('http://127.0.0.1:8181/'); await new Promise(r => setTimeout(r, 5000));
// receive one parcel, check its photo document
await page.click('#sample');
await page.waitForFunction(() => document.querySelector('#stepper li.active')?.dataset.step !== 'scan' || !document.getElementById('consent').hidden, { timeout: 120000 });
if (await page.$eval('#consent', e => !e.hidden)) await page.click('#consentNo');
await page.click('#sample');
await page.waitForFunction(() => document.querySelector('#stepper li.active')?.dataset.step === 'putaway', { timeout: 120000 });
await new Promise(r => setTimeout(r, 1500)); await page.click('#primary');
await page.waitForFunction(() => document.querySelector('#stepper li.active')?.dataset.step === 'done');
console.log('DONE', await page.$eval('#doneText', e => e.textContent));
await page.click('.tabs button[data-tab="ship"]'); await new Promise(r => setTimeout(r, 3000));
console.log('thumbs shown', await page.$$eval('#pickList img:not([hidden])', els => els.length), 'of', await page.$$eval('#pickList img', els => els.length));
await page.screenshot({ path: '/home/user/devpost/hybridai/bench/shots/ship_photos.png' });
await browser.close();
