import json,sys,time,base64,re,os,urllib.request,urllib.error,wave
S=sys.argv[1]; out=sys.argv[2]
pl=open(S).read(); g=lambda k: re.search(rf"<key>{k}</key>\s*<string>([^<]+)",pl).group(1)
KEY,P,APP,BID=g("API_KEY"),g("PROJECT_ID"),g("GOOGLE_APP_ID"),g("BUNDLE_ID")
dbg=json.load(open(os.path.expanduser("~/.config/configstore/firebase-appcheck.json")))["tokens"][APP]
def post(u,b,h):
    r=urllib.request.Request(u,json.dumps(b).encode(),{"Content-Type":"application/json",**h}); t=time.time()
    try:
        with urllib.request.urlopen(r,timeout=120) as f: return f.status,json.load(f),time.time()-t
    except urllib.error.HTTPError as e: return e.code,json.loads(e.read() or b"{}"),time.time()-t
c,d,_=post(f"https://firebaseappcheck.googleapis.com/v1/projects/{P}/apps/{APP}:exchangeDebugToken?key={KEY}",{"debugToken":dbg},{"X-Ios-Bundle-Identifier":BID})
H={"x-goog-api-key":KEY,"X-Ios-Bundle-Identifier":BID,"X-Firebase-AppCheck":d["token"]}
text="Dock reads the label on the phone, judges the parcel in the cloud, and tells you exactly where the box goes."
for m in sys.argv[3:]:
    body={"contents":[{"role":"user","parts":[{"text":"Say in a warm, confident product-demo voice: "+text}]}],
          "generationConfig":{"responseModalities":["AUDIO"],"speechConfig":{"voiceConfig":{"prebuiltVoiceConfig":{"voiceName":"Charon"}}}}}
    c,d,t=post(f"https://firebasevertexai.googleapis.com/v1beta/projects/{P}/models/{m}:generateContent",body,H)
    if c!=200: print(m,c,d.get("error",{}).get("message","")[:160]); continue
    part=d["candidates"][0]["content"]["parts"][0]["inlineData"]; pcm=base64.b64decode(part["data"])
    rate=int(re.search(r"rate=(\d+)",part["mimeType"]).group(1)) if "rate=" in part["mimeType"] else 24000
    fn=f"{out}/tts_{m}.wav"; w=wave.open(fn,"wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(rate); w.writeframes(pcm); w.close()
    print(m,c,f"{t:.1f}s",part["mimeType"],f"{len(pcm)/2/rate:.1f}s audio",fn)
