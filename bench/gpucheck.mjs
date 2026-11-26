import puppeteer from 'puppeteer-core';
const b=await puppeteer.launch({executablePath:'/usr/bin/google-chrome',headless:false,ignoreDefaultArgs:true,userDataDir:'/tmp/scratch/gpuprof',
 args:['--no-first-run','--ignore-gpu-blocklist',...process.env.EXTRA.split(' ')]});
const p=await b.newPage(); await p.goto('chrome://gpu'); await new Promise(r=>setTimeout(r,4000));
const deep = () => { const out=[]; const walk=(n)=>{ if(n.nodeType===3){const t=n.textContent.trim(); if(t) out.push(t);} if(n.shadowRoot) walk(n.shadowRoot); for(const c of n.childNodes) walk(c);}; walk(document.body); return out.join(' | '); };
const g=await p.evaluate(deep); console.log(process.env.EXTRA,'\n',(g.match(/(GL_RENDERER|WebGPU: |Vulkan: |GPU0|Rasterization: )[^|]*\|[^|]*/g)||[]).join('\n'));
const a=await p.evaluate(async()=>{ if(!navigator.gpu) return 'no webgpu'; const ad=await navigator.gpu.requestAdapter(); return ad? JSON.stringify(ad.info||{}):'no adapter'}).catch(e=>String(e)); console.log('adapter',a);
await b.close();
