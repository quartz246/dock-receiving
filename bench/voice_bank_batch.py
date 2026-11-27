"""Batch half of the phrase bank: one Gemini TTS request per list (letters, digits), split on the pauses between items."""
import json,re,os,sys,time,base64,urllib.request,urllib.error,wave,io,array
S,OUT,which=sys.argv[1],sys.argv[2],sys.argv[3]
MODEL=os.environ.get('TTS_MODEL','gemini-3.8-flash-tts'); VOICE=os.environ.get('TTS_VOICE','Charon')
pl=open(S).read(); g=lambda k: re.search(rf"<key>{k}</key>\s*<string>([^<]+)",pl).group(1)
KEY,P,APP,BID=g("API_KEY"),g("PROJECT_ID"),g("GOOGLE_APP_ID"),g("BUNDLE_ID")
dbg=json.load(open(os.path.expanduser("~/.config/configstore/firebase-appcheck.json")))["tokens"][APP]
def post(u,b,h):
    r=urllib.request.Request(u,json.dumps(b).encode(),{"Content-Type":"application/json",**h})
    with urllib.request.urlopen(r,timeout=180) as f: return json.load(f)
ac=post(f"https://firebaseappcheck.googleapis.com/v1/projects/{P}/apps/{APP}:exchangeDebugToken?key={KEY}",{"debugToken":dbg},{"X-Ios-Bundle-Identifier":BID})["token"]
H={"x-goog-api-key":KEY,"X-Ios-Bundle-Identifier":BID,"X-Firebase-AppCheck":ac}
items={'letters':[(c,f'{c}.') for c in 'ABCDEFGHIJKLMNOPQRSTUVWXYZ'],
       'digits':[(d,w+'.') for d,w in zip('0123456789',['Zero','One','Two','Three','Four','Five','Six','Seven','Eight','Nine'])]}[which]
text='\n\n'.join(t for _,t in items)
for attempt in range(8):
    try:
        d=post(f"https://firebasevertexai.googleapis.com/v1beta/projects/{P}/models/{MODEL}:generateContent",
          {"contents":[{"role":"user","parts":[{"text":text}]}],"generationConfig":{"responseModalities":["AUDIO"],"speechConfig":{"voiceConfig":{"prebuiltVoiceConfig":{"voiceName":VOICE}}}}},H); break
    except urllib.error.HTTPError as e:
        print('HTTP',e.code,flush=True); time.sleep(30*(attempt+1))
part=d["candidates"][0]["content"]["parts"][0]["inlineData"]; raw=base64.b64decode(part["data"])
if raw[:4]==b'RIFF':
    w=wave.open(io.BytesIO(raw)); rate=w.getframerate(); pcm=w.readframes(w.getnframes())
    if pcm[:4]==b'RIFF': pcm=pcm[44:]
else: rate=24000; pcm=raw
a=array.array('h',pcm)
# voiced frames (10 ms) by peak, then segments separated by >= 220 ms of silence
fr=rate//100; voiced=[max(abs(x) for x in a[i:i+fr]) > 700 for i in range(0,len(a)-fr,fr)]
segs=[]; i=0; n=len(voiced)
while i<n:
    if voiced[i]:
        j=i; gap=0
        while j<n and gap<22:
            gap = gap+1 if not voiced[j] else 0; j+=1
        segs.append((i, j-gap)); i=j
    else: i+=1
segs=[s for s in segs if (s[1]-s[0])>=8]  # drop clicks < 80 ms
print(which,'segments',len(segs),'expected',len(items),[round((e-s)/100,2) for s,e in segs])
if len(segs)!=len(items): sys.exit('segment count mismatch: not writing')
idx_path=os.path.join(OUT,'index.json'); idx=json.load(open(idx_path)) if os.path.exists(idx_path) else {}
for (k,t),(s,e) in zip(items,segs):
    clip=a[max(0,(s-3)*fr):min(len(a),(e+5)*fr)]
    fn=os.path.join(OUT,f'c_{k}.wav'); w=wave.open(fn,'wb'); w.setnchannels(1); w.setsampwidth(2); w.setframerate(rate); w.writeframes(clip.tobytes()); w.close()
    idx[f'c_{k}']={'text':t,'ms':int(len(clip)/rate*1000)}
json.dump(idx,open(idx_path,'w'),indent=0); print('wrote',len(items))
