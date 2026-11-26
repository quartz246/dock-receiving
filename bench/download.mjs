import puppeteer from 'puppeteer-core';
import http from 'http';
const srv = http.createServer((q,s)=>{s.setHeader('content-type','text/html');s.end('<button id=b>go</button>')}).listen(8765);
const browser = await puppeteer.launch({
  executablePath: '/usr/bin/google-chrome', headless: false, ignoreDefaultArgs: true,
  userDataDir: '/home/user/devpost/hybridai/chrome-profile',
  args: ['--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput',
         '--no-first-run','--ignore-gpu-blocklist','--enable-unsafe-webgpu'],
});
const page = await browser.newPage();
page.on('console', m => console.log(new Date().toISOString(), 'PAGE', m.text()));
await page.goto('http://localhost:8765/');
await page.evaluate(()=>{ document.getElementById('b').onclick = async ()=>{
  const opts={expectedInputs:[{type:'text'},{type:'image'}], expectedOutputs:[{type:'text',languages:['en']}]};
  console.log('avail before', await LanguageModel.availability(opts));
  try { const s = await LanguageModel.create({...opts, monitor(m){ m.addEventListener('downloadprogress', e=>console.log('dl', (e.loaded*100).toFixed(1))); }});
    console.log('CREATED', await s.prompt('Say OK.')); } catch(e){ console.log('ERR', e.name, e.message); }
  window.__done=1; }; });
await page.click('#b');
await page.waitForFunction('window.__done===1', {timeout: 0});
await browser.close(); srv.close();
