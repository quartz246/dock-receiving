"""Render Dock's phrase bank with Gemini TTS through Firebase AI Logic (free tier). Output: app/public/voice/<id>.wav + index.json.
Codes are spoken by concatenating letter/digit clips, so every location and suite is covered without a network call."""
import json,re,os,sys,time,base64,urllib.request,urllib.error,wave,io
S,OUT=sys.argv[1],sys.argv[2]
MODEL=os.environ.get('TTS_MODEL','gemini-3.8-flash-tts'); VOICE=os.environ.get('TTS_VOICE','Charon')
pl=open(S).read(); g=lambda k: re.search(rf"<key>{k}</key>\s*<string>([^<]+)",pl).group(1)
KEY,P,APP,BID=g("API_KEY"),g("PROJECT_ID"),g("GOOGLE_APP_ID"),g("BUNDLE_ID")
dbg=json.load(open(os.path.expanduser("~/.config/configstore/firebase-appcheck.json")))["tokens"][APP]
def post(u,b,h,timeout=120):
    r=urllib.request.Request(u,json.dumps(b).encode(),{"Content-Type":"application/json",**h})
    with urllib.request.urlopen(r,timeout=timeout) as f: return json.load(f)
def token(): return post(f"https://firebaseappcheck.googleapis.com/v1/projects/{P}/apps/{APP}:exchangeDebugToken?key={KEY}",{"debugToken":dbg},{"X-Ios-Bundle-Identifier":BID})["token"]
PH={
 # structure
 'suite':'Suite','on_file':'Customer on file.','not_on_file':'Suite not on file. Check the label.','name_mismatch':'Name does not match the suite.',
 'check_label':'Check the label.','unreadable':'Label unreadable. Try again.','show_parcel':'Show me the parcel.',
 'intact':'Intact.','minor_damage':'Minor damage.','major_damage':'Major damage.','no_parcel':'No parcel in the photo.',
 'heavy':'Heavy.','lithium':'Lithium battery.','fragile':'Fragile.','this_side_up':'This side up.',
 'z_shelf':'Customer shelf,','z_floor':'Large box floor,','z_dg':'Dangerous goods,','z_cage':'Damage cage,','z_hold':'Compliance hold,',
 'stored':'Stored.','next':'Next parcel.','marked_damaged':'Marked damaged.','nothing_to_put':'Nothing to put away yet.',
 'inspect_failed':'Could not inspect. Try another photo.','offline':'Offline. Checking on this device.','printing':'Printing.',
 'ready':'Dock is ready.','cancel':'Okay.',
}
for c in 'ABCDEFGHIJKLMNOPQRSTUVWXYZ': PH['c_'+c]=f'{c}.'
for d,w in zip('0123456789',['zero','one','two','three','four','five','six','seven','eight','nine']): PH['c_'+d]=f'{w}.'
os.makedirs(OUT,exist_ok=True)
idx_path=os.path.join(OUT,'index.json'); idx=json.load(open(idx_path)) if os.path.exists(idx_path) else {}
ac=token(); t_tok=time.time()
for k,text in PH.items():
    fn=os.path.join(OUT,k+'.wav')
    if k in idx and os.path.exists(fn): continue
    for attempt in range(6):
        if time.time()-t_tok>3000: ac=token(); t_tok=time.time()
        H={"x-goog-api-key":KEY,"X-Ios-Bundle-Identifier":BID,"X-Firebase-AppCheck":ac}
        style=''
        try:
            d=post(f"https://firebasevertexai.googleapis.com/v1beta/projects/{P}/models/{MODEL}:generateContent",
              {"contents":[{"role":"user","parts":[{"text":style+text}]}],"generationConfig":{"responseModalities":["AUDIO"],"speechConfig":{"voiceConfig":{"prebuiltVoiceConfig":{"voiceName":VOICE}}}}},H)
            part=d["candidates"][0]["content"]["parts"][0]["inlineData"]; raw=base64.b64decode(part["data"])
            if raw[:4]==b'RIFF':
                w=wave.open(io.BytesIO(raw)); rate=w.getframerate(); pcm=w.readframes(w.getnframes())
                if pcm[:4]==b'RIFF': pcm=pcm[44:]
            else:
                rate=int(re.search(r"rate=(\d+)",part["mimeType"]).group(1)) if "rate=" in part["mimeType"] else 24000; pcm=raw
            # trim leading/trailing silence (|x| < 300)
            import array; a=array.array('h',pcm); th=300
            s=next((i for i,v in enumerate(a) if abs(v)>th),0); e=len(a)-next((i for i,v in enumerate(reversed(a)) if abs(v)>th),0)
            a=a[max(0,s-int(rate*0.03)):min(len(a),e+int(rate*0.05))]
            w=wave.open(fn,'wb'); w.setnchannels(1); w.setsampwidth(2); w.setframerate(rate); w.writeframes(a.tobytes()); w.close()
            idx[k]={'text':text,'ms':int(len(a)/rate*1000)}; json.dump(idx,open(idx_path,'w'),indent=0)
            print(k,idx[k]['ms'],'ms',flush=True); time.sleep(4); break
        except urllib.error.HTTPError as e:
            msg=e.read()[:200]; print(k,'HTTP',e.code,msg,flush=True); time.sleep(20*(attempt+1))
        except Exception as e:
            print(k,'ERR',e,flush=True); time.sleep(10)
print('done',len(idx),'of',len(PH))
