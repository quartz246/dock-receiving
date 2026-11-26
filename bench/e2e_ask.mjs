import puppeteer from 'puppeteer-core';
const browser = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', ignoreDefaultArgs: true, userDataDir: '/home/user/devpost/hybridai/chrome-profile',
  args: ['--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput', '--no-first-run', '--headless=new', '--no-sandbox', '--enable-unsafe-webgpu', '--use-gl=angle', '--use-angle=gl-egl', '--use-fake-ui-for-media-stream', '--use-fake-device-for-media-stream'] });
const page = await browser.newPage();
page.on('pageerror', e => console.log('PAGEERR', e.message));
await page.goto(process.argv[2] || 'http://127.0.0.1:8181/');
if (process.env.NANO) { // download Gemini Nano first, then reload so Firebase AI Logic sees it
  const a = await page.evaluate(async () => { const o = { expectedInputs: [{ type: 'text' }, { type: 'image' }], expectedOutputs: [{ type: 'text', languages: ['en'] }] }; if (await LanguageModel.availability(o) !== 'available') (await LanguageModel.create(o)).destroy(); return LanguageModel.availability(o); });
  console.log('nano', a); await page.reload();
}
await new Promise(r => setTimeout(r, 6000));
for (const q of ['confirm', 'print the label', "it's damaged", 'where are the parcels for VBX-26952?', 'what is in the damage cage?', 'how many parcels did we receive today?', 'anything going to Brazil?']) {
  const p = await page.evaluate(q => window.dockTest.parse(q), q);
  if (p.cmd !== 'ask') { console.log(`[cmd] "${q}" -> ${p.cmd}`); continue; }
  const r = await page.evaluate(q => window.dockTest.ask(q), q).catch(e => ({ text: 'ERR ' + e.message }));
  console.log(`[ask] "${q}" -> ${r.text} (${r.source}, ${r.ms} ms)`);
}
await browser.close();
