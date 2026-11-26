import puppeteer from 'puppeteer-core';
const browser = await puppeteer.launch({
  executablePath: '/usr/bin/google-chrome',
  headless: 'new',
  userDataDir: '/home/user/devpost/hybridai/chrome-profile',
  args: ['--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput',
         '--optimization-guide-on-device-model-execution-override','--no-first-run','--enable-gpu','--use-angle=vulkan','--ignore-gpu-blocklist'],
});
const page = await browser.newPage();
page.on('console', m => console.log('PAGE', m.text()));
await page.goto('https://example.com');
const r = await page.evaluate(async () => {
  if (!('LanguageModel' in self)) return 'no LanguageModel';
  const opts = {expectedInputs:[{type:'text'},{type:'image'}]};
  const a = await LanguageModel.availability(opts);
  return 'availability=' + a;
});
console.log(r);
await browser.close();
