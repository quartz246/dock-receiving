import puppeteer from 'puppeteer-core';
const headless = process.env.HL === '1' ? 'new' : false;
const browser = await puppeteer.launch({
  executablePath: '/usr/bin/google-chrome', headless,
  userDataDir: '/home/user/devpost/hybridai/chrome-profile',
  args: ['--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput',
         '--no-first-run','--ignore-gpu-blocklist','--enable-unsafe-webgpu'],
});
const page = await browser.newPage();
await page.goto('chrome://chrome-urls'); await new Promise(r=>setTimeout(r,1500)); await page.evaluate(()=>{const f=(root)=>{for(const el of root.querySelectorAll('*')){if(el.shadowRoot){const b=f(el.shadowRoot);if(b)return b;} if(el.tagName==='CR-BUTTON'||el.tagName==='BUTTON'){if(/enable/i.test(el.textContent))return el;}}};const b=f(document);if(b)b.click();}); await new Promise(r=>setTimeout(r,1000)); await page.goto('chrome://on-device-internals');
await new Promise(r=>setTimeout(r,4000));
console.log((await page.evaluate(()=>document.body.innerText)).slice(0,3000));
await page.goto('chrome://gpu'); await new Promise(r=>setTimeout(r,2000));
const g = await page.evaluate(()=>document.body.innerText); console.log(g.split('\n').filter(l=>/WebGPU|Vulkan|GL_RENDERER|GPU0|Hardware accel/i.test(l)).slice(0,12).join('\n'));
await browser.close();
