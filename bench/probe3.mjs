import puppeteer from 'puppeteer-core';
const browser = await puppeteer.launch({
  executablePath: '/usr/bin/google-chrome', headless: 'new',
  userDataDir: '/home/user/devpost/hybridai/chrome-profile',
  args: ['--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput',
         '--no-first-run','--ignore-gpu-blocklist','--enable-unsafe-webgpu'],
});
const page = await browser.newPage();
await page.goto('chrome://on-device-internals'); await new Promise(r=>setTimeout(r,5000));
const deep = () => { const out=[]; const walk=(n)=>{ if(n.nodeType===3){const t=n.textContent.trim(); if(t) out.push(t);} if(n.shadowRoot) walk(n.shadowRoot); for(const c of n.childNodes) walk(c);}; walk(document.body); return out.join(' | '); };
console.log((await page.evaluate(deep)).slice(0,4000));
await browser.close();
