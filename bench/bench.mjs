import puppeteer from 'puppeteer-core'; import http from 'http'; import fs from 'fs'; import path from 'path';
const [,, task, dir, out] = process.argv;
const files = fs.readdirSync(dir).filter(f=>/\.(jpe?g)$/i.test(f)).sort();
const srv=http.createServer((q,s)=>{ if(q.url.startsWith('/img/')){ s.setHeader('content-type','image/jpeg'); return s.end(fs.readFileSync(path.join(dir, decodeURIComponent(q.url.slice(5))))); } s.setHeader('content-type','text/html'); s.end('<b>bench</b>'); }).listen(0);
const browser=await puppeteer.launch({executablePath:'/usr/bin/google-chrome',headless:false,ignoreDefaultArgs:true,userDataDir:'/home/user/devpost/hybridai/chrome-profile',
 args:['--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput','--no-first-run','--ignore-gpu-blocklist','--headless=new','--no-sandbox','--enable-unsafe-webgpu','--use-gl=angle','--use-angle=gl-egl']});
const page=await browser.newPage(); await page.goto('http://localhost:'+srv.address().port+'/');
const TASKS = {
 label: { prompt: 'This is a photo of a shipping label on a parcel arriving at a package forwarding warehouse. Read the label exactly. Return JSON. recipient = the person name under SHIP TO. suite = the customer suite/locker code line (like VBX-12345). tracking = the tracking number digits/letters without spaces. carrier = shipping company. sender = the FROM company name. weight = weight with unit. fragile = true if the label says FRAGILE.',
   schema: {type:'object',properties:{carrier:{type:'string'},tracking:{type:'string'},recipient:{type:'string'},suite:{type:'string'},street:{type:'string'},city:{type:'string'},state:{type:'string'},zip:{type:'string'},sender:{type:'string'},weight:{type:'string'},fragile:{type:'boolean'}},required:['carrier','tracking','recipient','suite','street','city','state','zip','sender','weight','fragile']}},
 inspect: { prompt: 'You are a receiving clerk at a package forwarding warehouse. Look at this photo of a parcel. Return JSON: condition = one of intact, minor_damage (scuffs, small dents), major_damage (crushed, torn, open, wet); damage_notes = what you see; contents_guess = what the item likely is (from box print, visible items, or label), or unknown; hs_code_guess = 6-digit Harmonized System code for that item, or empty if unknown; handling = list of flags from: fragile, liquid, battery, heavy, oversize, perishable, none; repack_needed = true if it should be repacked before international shipping; confidence = 0..1.',
   schema: {type:'object',properties:{condition:{type:'string',enum:['intact','minor_damage','major_damage']},damage_notes:{type:'string'},contents_guess:{type:'string'},hs_code_guess:{type:'string'},handling:{type:'array',items:{type:'string',enum:['fragile','liquid','battery','heavy','oversize','perishable','none']}},repack_needed:{type:'boolean'},confidence:{type:'number'}},required:['condition','damage_notes','contents_guess','hs_code_guess','handling','repack_needed','confidence']}},
};
const T=TASKS[task]; const res=[];
for (const f of files){
  const r = await page.evaluate(async (f,T)=>{
    const blob = await (await fetch('/img/'+encodeURIComponent(f))).blob(); const bmp = await createImageBitmap(blob);
    const t0=performance.now();
    const s = await LanguageModel.create({expectedInputs:[{type:'text'},{type:'image'}],expectedOutputs:[{type:'text',languages:['en']}], temperature:0.1, topK:1});
    const t1=performance.now();
    let txt; try { txt = await s.prompt([{role:'user',content:[{type:'text',value:T.prompt},{type:'image',value:bmp}]}],{responseConstraint:T.schema}); } catch(e){ txt='ERR '+e.message; }
    const t2=performance.now(); s.destroy();
    return {f, create_ms:Math.round(t1-t0), infer_ms:Math.round(t2-t1), txt};
  }, f, T);
  console.log(JSON.stringify(r)); res.push(r);
}
fs.writeFileSync(out, JSON.stringify(res,null,1)); await browser.close(); srv.close();
