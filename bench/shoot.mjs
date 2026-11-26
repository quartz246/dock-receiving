import puppeteer from 'puppeteer-core'; import fs from 'fs';
const b=await puppeteer.launch({executablePath:'/usr/bin/google-chrome',headless:'new'}); const p=await b.newPage();
for (const f of fs.readdirSync('img/synth').filter(f=>f.endsWith('.html'))){ await p.goto('file://'+process.cwd()+'/img/synth/'+f); const el=await p.$('#lab'); await el.screenshot({path:'img/synth/'+f.replace('.html','_flat.png')}); }
await b.close();
