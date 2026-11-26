import puppeteer from 'puppeteer-core'; import http from 'http';
const srv=http.createServer((q,s)=>{s.setHeader('content-type','text/html');s.end('<button id=b>go</button>')}).listen(0);
const feats='OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput'+(process.env.FEAT||'');
const browser=await puppeteer.launch({executablePath:'/usr/bin/google-chrome',headless:false,ignoreDefaultArgs:true,userDataDir:'/home/user/devpost/hybridai/chrome-profile',
 args:['--enable-features='+feats,'--no-first-run','--ignore-gpu-blocklist',...(process.env.EXTRA||'').split(' ').filter(Boolean)]});
const page=await browser.newPage(); await page.goto('http://localhost:'+srv.address().port+'/');
page.on('console',m=>console.log('PAGE',m.text()));
const r=await page.evaluate(async()=>{const o={expectedInputs:[{type:'text'},{type:'image'}],expectedOutputs:[{type:'text',languages:['en']}]};
 const a=await LanguageModel.availability(o); try{const t=performance.now(); const s=await LanguageModel.create({...o,monitor(m){m.addEventListener('downloadprogress',e=>{if(Math.round(e.loaded*100)%10===0)console.log('dl',e.loaded)})}}); const x=await s.prompt('Reply with the single word OK.'); return {a,ok:x,ms:Math.round(performance.now()-t)};}catch(e){return {a,err:e.name+': '+e.message}}});
console.log(process.env.TAG, JSON.stringify(r)); await browser.close(); srv.close();
