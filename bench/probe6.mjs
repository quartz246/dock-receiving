import puppeteer from 'puppeteer-core';
const feats='OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput'+(process.env.FEAT||'');
const browser = await puppeteer.launch({ executablePath:'/usr/bin/google-chrome', headless: process.env.HL==='1'?'new':false, ignoreDefaultArgs:true,
  userDataDir:'/home/user/devpost/hybridai/chrome-profile',
  args:['--enable-features='+feats,'--no-first-run','--ignore-gpu-blocklist',...(process.env.EXTRA||'').split(' ').filter(Boolean)] });
const page = await browser.newPage();
const deep = () => { const out=[]; const walk=(n)=>{ if(n.nodeType===3){const t=n.textContent.trim(); if(t) out.push(t);} if(n.shadowRoot) walk(n.shadowRoot); for(const c of n.childNodes) walk(c);}; walk(document.body); return out.join(' | '); };
await page.goto('chrome://gpu'); await new Promise(r=>setTimeout(r,3000));
const g=await page.evaluate(deep); console.log((g.match(/(WebGPU|Vulkan|GL_RENDERER|Rasterization|WebGL)[^|]*\|[^|]*/g)||[]).slice(0,10).join('\n'));
await page.goto('chrome://on-device-internals'); await new Promise(r=>setTimeout(r,15000));
const t=await page.evaluate(deep); console.log(t.match(/Device performance class:.{0,40}/)?.[0]); console.log(t.slice(t.indexOf('Models | Name'),t.indexOf('Models | Name')+400));
await browser.close();
