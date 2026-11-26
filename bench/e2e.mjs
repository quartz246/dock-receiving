import puppeteer from 'puppeteer-core';
const shots='/home/user/devpost/hybridai/bench/shots/';
const browser=await puppeteer.launch({executablePath:'/usr/bin/google-chrome',headless:false,ignoreDefaultArgs:true,userDataDir:'/home/user/devpost/hybridai/chrome-profile',
 args:['--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput','--no-first-run','--ignore-gpu-blocklist','--headless=new','--no-sandbox','--enable-unsafe-webgpu','--use-gl=angle','--use-angle=gl-egl','--use-fake-ui-for-media-stream','--use-fake-device-for-media-stream','--window-size=430,932']});
const page=await browser.newPage(); await page.setViewport({width:430,height:932,deviceScaleFactor:2});
page.on('console',m=>console.log('PAGE',m.type(),m.text().slice(0,300))); page.on('pageerror',e=>console.log('PAGEERR',e.message));
await page.goto('http://127.0.0.1:8180/'); 
// make sure model is ready (download if needed)
const st=await page.evaluate(async()=>{const o={expectedInputs:[{type:'text'},{type:'image'}],expectedOutputs:[{type:'text',languages:['en']}]}; let a=await LanguageModel.availability(o); if(a!=='available'){ const s=await LanguageModel.create(o); s.destroy(); a=await LanguageModel.availability(o);} return a;});
console.log('availability',st);
await page.reload(); await new Promise(r=>setTimeout(r,3000));
console.log('pill', await page.$eval('#device',e=>e.textContent));
await page.click('#sample');
await page.waitForFunction(()=>!document.getElementById('result').hidden && document.getElementById('labelSrc').textContent, {timeout:300000});
await new Promise(r=>setTimeout(r,500));
console.log('LABEL', await page.$eval('#labelCard',e=>e.innerText.replace(/\n+/g,' | ')));
await page.screenshot({path:shots+'label.png',fullPage:true});
console.log('footer', await page.$eval('footer',e=>e.innerText.replace(/\n+/g,' ')));
await browser.close();
