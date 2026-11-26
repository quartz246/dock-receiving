import puppeteer from 'puppeteer-core'; import http from 'http';
const srv=http.createServer((q,s)=>{s.setHeader('content-type','text/html');s.end('<b>x</b>')}).listen(0);
const browser=await puppeteer.launch({executablePath:'/usr/bin/google-chrome',dumpio:true,headless:false,ignoreDefaultArgs:true,userDataDir:'/home/user/devpost/hybridai/chrome-profile',
 args:['--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput','--no-first-run','--ignore-gpu-blocklist','--headless=new','--no-sandbox','--enable-unsafe-webgpu','--use-gl=angle','--use-angle=gl-egl','--enable-logging=stderr','--v=0','--vmodule=*on_device_model*=2,*optimization_guide*=2']});
const page=await browser.newPage(); await page.goto('http://localhost:'+srv.address().port+'/');
const r=await page.evaluate(async()=>{try{await LanguageModel.create({expectedInputs:[{type:'text'}],expectedOutputs:[{type:'text',languages:['en']}]}); return 'OK'}catch(e){return e.message}}); console.log('RESULT',r);
const p2=await browser.newPage(); await p2.goto('chrome://chrome-urls'); await new Promise(r=>setTimeout(r,500)); await p2.goto('chrome://on-device-internals'); await new Promise(r=>setTimeout(r,8000));
const deep = () => { const out=[]; const walk=(n)=>{ if(n.nodeType===3){const t=n.textContent.trim(); if(t) out.push(t);} if(n.shadowRoot) walk(n.shadowRoot); for(const c of n.childNodes) walk(c);}; walk(document.body); return out.join(' | '); };
const t=await p2.evaluate(deep); console.log('INTERNALS', t.slice(0,200)); const i=t.indexOf('Log Message'); console.log(t.slice(i,i+3000));
await browser.close(); srv.close();
