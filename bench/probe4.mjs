import puppeteer from 'puppeteer-core';
const browser = await puppeteer.launch({
  executablePath: '/usr/bin/google-chrome', headless: process.env.HL==='1'?'new':false,
  userDataDir: '/home/user/devpost/hybridai/chrome-profile',
  args: ['--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput',
         '--no-first-run','--ignore-gpu-blocklist','--enable-unsafe-webgpu'],
});
const page = await browser.newPage();
const deep = () => { const out=[]; const walk=(n)=>{ if(n.nodeType===3){const t=n.textContent.trim(); if(t) out.push(t);} if(n.shadowRoot) walk(n.shadowRoot); for(const c of n.childNodes) walk(c);}; walk(document.body); return out.join(' | '); };
await page.goto('chrome://on-device-internals'); await new Promise(r=>setTimeout(r,8000));
console.log((await page.evaluate(deep)).match(/Device performance class:.{0,80}/)?.[0]);
await page.evaluate(()=>{const f=(root)=>{for(const el of root.querySelectorAll('*')){if(el.shadowRoot){f(el.shadowRoot);} if(/Broker State/.test(el.textContent)&&el.children.length===0) el.click();}};f(document);});
await new Promise(r=>setTimeout(r,3000));
const t = await page.evaluate(deep); console.log(t.slice(t.indexOf('Broker Properties'), t.indexOf('Broker Properties')+3500));
await browser.close();
