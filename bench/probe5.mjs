import puppeteer from 'puppeteer-core';
const extra = (process.env.EXTRA||'').split(' ').filter(Boolean);
const browser = await puppeteer.launch({
  executablePath: '/usr/bin/google-chrome', headless: false,
  userDataDir: '/home/user/devpost/hybridai/chrome-profile',
  ignoreDefaultArgs: true,
  args: ['--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput',
         '--no-first-run','--ignore-gpu-blocklist', ...extra],
});
const page = await browser.newPage();
const deep = () => { const out=[]; const walk=(n)=>{ if(n.nodeType===3){const t=n.textContent.trim(); if(t) out.push(t);} if(n.shadowRoot) walk(n.shadowRoot); for(const c of n.childNodes) walk(c);}; walk(document.body); return out.join(' | '); };
await page.goto('chrome://on-device-internals'); await new Promise(r=>setTimeout(r,60000));
const t=await page.evaluate(deep); console.log(t.match(/Device performance class:.{0,60}/)?.[0]); console.log(t.slice(t.indexOf('Event Logs | Dump'), t.indexOf('Event Logs | Dump')+2500));
await page.goto('chrome://components'); await new Promise(r=>setTimeout(r,3000));
const c=await page.evaluate(deep); console.log(c.match(/Optimization Guide On Device.{0,150}/g));
await browser.close();
