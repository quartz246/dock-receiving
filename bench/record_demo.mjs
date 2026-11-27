// Record the real app (dev server + real Firebase + Gemini Nano on device) as phone-sized clips for the video.
import puppeteer from 'puppeteer-core';
import fs from 'node:fs';
const OUT = '/home/user/devpost/hybridai/video/clips/'; fs.mkdirSync(OUT, { recursive: true });
const FF = process.env.FFMPEG;
const IMG = '/home/user/devpost/hybridai/app/public/data/';
const browser = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', ignoreDefaultArgs: true, userDataDir: '/home/user/devpost/hybridai/chrome-profile',
  args: ['--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput', '--no-first-run', '--ignore-gpu-blocklist', '--headless=new', '--no-sandbox', '--enable-unsafe-webgpu', '--use-gl=angle', '--use-angle=gl-egl', '--use-fake-ui-for-media-stream', '--use-fake-device-for-media-stream', '--use-file-for-fake-video-capture=/home/user/devpost/hybridai/video/clips/cam.y4m', '--hide-scrollbars'] });
const page = await browser.newPage(); await page.setViewport({ width: 430, height: 932, deviceScaleFactor: 2 });
page.on('pageerror', e => console.log('PAGEERR', e.message));
await page.evaluateOnNewDocument(() => localStorage.setItem('dock.voice', 'off'));
await page.goto('http://127.0.0.1:8181/');
const nano = await page.evaluate(async () => { const o = { expectedInputs: [{ type: 'text' }, { type: 'image' }], expectedOutputs: [{ type: 'text', languages: ['en'] }] }; if (await LanguageModel.availability(o) !== 'available') (await LanguageModel.create(o)).destroy(); return LanguageModel.availability(o); });
console.log('nano', nano); await page.reload(); await new Promise(r => setTimeout(r, 6000));
console.log('chips', await page.$eval('.status', e => e.innerText.replace(/\n/g, ' ')));
const wait = ms => new Promise(r => setTimeout(r, ms));
const step = () => page.$eval('#stepper li.active', e => e.dataset.step);
const scrollTo = async (sel, ms = 900) => { await page.evaluate((sel, ms) => { const y = document.querySelector(sel).getBoundingClientRect().top + scrollY - 70; const y0 = scrollY, t0 = performance.now(); return new Promise(res => { const f = t => { const k = Math.min(1, (t - t0) / ms); scrollTo(0, y0 + (y - y0) * (1 - Math.cos(k * Math.PI)) / 2); k < 1 ? requestAnimationFrame(f) : res(); }; requestAnimationFrame(f); }); }, sel, ms); };
const upload = async f => { const [chooser] = await Promise.all([page.waitForFileChooser(), page.click('label.btn.ghost')]); await chooser.accept([IMG + f]); };
async function clip(name, fn) {
  const rec = await page.screencast({ path: OUT + name + '.webm', ffmpegPath: FF, speed: 1 });
  const t0 = Date.now(); await fn(); await rec.stop(); console.log('clip', name, ((Date.now() - t0) / 1000).toFixed(1) + 's');
}
await clip('c0_home', async () => { await wait(2500); });
await clip('c1_label', async () => {
  await wait(800); await upload('L03.jpg');
  await page.waitForFunction(() => document.querySelector('#stepper li.active')?.dataset.step !== 'scan' || !document.getElementById('consent').hidden, { timeout: 300000 });
  console.log('label', await page.$eval('#custCard', e => e.innerText.replace(/\n+/g, ' | ').slice(0, 200)));
  await wait(2500); await scrollTo('#custCard'); await wait(3000);
});
await clip('c2_parcel', async () => {
  await scrollTo('main'); await wait(600); await upload('pkg3.jpg');
  await page.waitForFunction(() => document.querySelector('#stepper li.active')?.dataset.step === 'putaway', { timeout: 120000 });
  await page.waitForFunction(() => !/Looking up/.test(document.getElementById('htsList').innerText), { timeout: 30000 }).catch(() => {});
  await wait(800); await scrollTo('#pkgCard'); await wait(3200); await scrollTo('#customsCard'); await wait(4200);
});
await clip('c3_putaway', async () => {
  await scrollTo('#putCard'); await wait(3500); await scrollTo('.map-wrap'); await wait(2500); await scrollTo('.label-preview'); await wait(3500);
  await page.click('#primary'); await page.waitForFunction(() => document.querySelector('#stepper li.active')?.dataset.step === 'done'); await scrollTo('main'); await wait(2600);
  await page.click('.tabs button[data-tab="warehouse"]'); await wait(3500);
});
await clip('c4_ask', async () => {
  await page.click('.tabs button[data-tab="receive"]'); await wait(500);
  await page.evaluate(() => { document.getElementById('voicePanel').hidden = false; document.getElementById('answer').textContent = ''; });
  await page.type('#askInput', 'Anything going to Brazil?', { delay: 70 }); await wait(300); await page.keyboard.press('Enter');
  await page.waitForFunction(() => /ON DEVICE|CLOUD/.test(document.getElementById('answer').innerText), { timeout: 60000 });
  console.log('ask', await page.$eval('#answer', e => e.innerText));
  await wait(4500);
});
await clip('c5_ship', async () => {
  await page.evaluate(() => { document.getElementById('voicePanel').hidden = false; document.getElementById('answer').textContent = ''; });
  await page.type('#askInput', "Let's get the next shipment", { delay: 60 }); await wait(250); await page.keyboard.press('Enter');
  await wait(1800); await page.evaluate(() => { document.getElementById('voicePanel').hidden = true; });
  const ship = await page.evaluate(() => ({ suite: document.getElementById('shipSuite').textContent, stops: [...document.querySelectorAll('#pickList li')].map(li => li.dataset.code) }));
  console.log('ship', JSON.stringify(ship));
  fs.writeFileSync(OUT + 'ship.json', JSON.stringify(ship));
  await wait(2500); await scrollTo('#pickList', 1200); await wait(2500);
  const img = await page.$('#pickList img:not([hidden])'); if (img) { await img.click(); await wait(2200); await img.click(); }
  await scrollTo('#shipMap', 1000); await wait(2500);
  await page.evaluate(() => { document.getElementById('voicePanel').hidden = false; });
  await page.type('#askInput', 'Show me the damage cage', { delay: 55 }); await page.keyboard.press('Enter'); await wait(3200);
  await page.evaluate(() => { document.getElementById('voicePanel').hidden = true; scrollTo(0, 0); }); await wait(2500);
  await page.click('.tabs button[data-tab="ship"]'); await wait(1500);
  await page.click('#primary'); await wait(3000);
});
await browser.close();
