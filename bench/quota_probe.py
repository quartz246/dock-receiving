"""One inspect call per model on one photo (app prompt + Inspection schema), printing the full quota error if any.
No retries. Keys never printed. Usage: python3 bench/quota_probe.py PHOTO MODEL [MODEL...] [--pace 6]"""
import base64, json, os, re, sys, time, urllib.error, urllib.request
HERE = os.path.dirname(os.path.abspath(__file__))
args = [a for a in sys.argv[1:] if not a.startswith("--")]
PACE = float(sys.argv[sys.argv.index("--pace") + 1]) if "--pace" in sys.argv else 6.0
if "--pace" in sys.argv: args.remove(str(sys.argv[sys.argv.index("--pace") + 1]))
photo, models = args[0], args[1:]
SWIFT = open(os.path.join(HERE, "..", "ios", "Dock", "Engine.swift")).read()
SYS = "\n".join(l.strip() for l in re.search(r'static let inspectInstructions = """\n(.*?)\n\s*"""', SWIFT, re.S).group(1).splitlines())
body_ = re.search(r"struct Inspection \{(.*?)\n\}", SWIFT, re.S).group(1)
props, order = {}, []
for g, v, t in re.findall(r'@Guide\((.*?)\)\n\s*var (\w+): (\[?\w+\]?)', body_):
    p = {"type": {"String": "string", "Bool": "boolean", "Int": "integer", "[String]": "array"}[t], "description": re.search(r'description: "([^"]*)"', g).group(1)}
    if p["type"] == "array": p["items"] = {"type": "string"}
    e = re.search(r'\.anyOf\(\[(.*?)\]\)', g)
    if e: p["enum"] = re.findall(r'"([^"]+)"', e.group(1))
    props[v] = p; order.append(v)
schema = {"type": "object", "properties": props, "required": order, "propertyOrdering": order}
env = dict(l.rstrip("\n").split("=", 1) for l in open(os.path.join(HERE, "..", "app", ".env.local")) if "=" in l and not l.startswith("#"))
cfg = json.loads(env["VITE_FIREBASE_CONFIG"].strip().strip("'\""))
KEY, PROJECT, APP = cfg["apiKey"], cfg["projectId"], cfg["appId"]
DEBUG = json.load(open(os.path.expanduser("~/.config/configstore/firebase-appcheck.json")))["tokens"][APP]
REF = {"Referer": "http://localhost:8181/", "Content-Type": "application/json"}
def post(url, body, h):
    req = urllib.request.Request(url, json.dumps(body).encode(), {**REF, **h}); t = time.time()
    try:
        with urllib.request.urlopen(req, timeout=90) as r: return r.status, json.load(r), time.time() - t
    except urllib.error.HTTPError as e:
        try: return e.code, json.loads(e.read() or b"{}"), time.time() - t
        except Exception: return e.code, {}, time.time() - t
    except Exception as e:
        return 0, {"error": {"status": type(e).__name__, "message": str(e)}}, time.time() - t
c, d, _ = post(f"https://firebaseappcheck.googleapis.com/v1/projects/{PROJECT}/apps/{APP}:exchangeDebugToken?key={KEY}", {"debugToken": DEBUG}, {})
H = {"x-goog-api-key": KEY, "X-Firebase-AppCheck": d["token"]}
img = base64.b64encode(open(photo, "rb").read()).decode()
for m in models:
    body = {"systemInstruction": {"parts": [{"text": SYS}]}, "contents": [{"role": "user", "parts": [{"text": "Inspect this incoming parcel. Destination country: India."}, {"inlineData": {"mimeType": "image/jpeg", "data": img}}]}],
            "generationConfig": {"temperature": 0, "responseMimeType": "application/json", "responseSchema": schema}}
    code, d, t = post(f"https://firebasevertexai.googleapis.com/v1beta/projects/{PROJECT}/models/{m}:generateContent", body, H)
    if code == 200:
        r = json.loads("".join(p.get("text", "") for p in d["candidates"][0]["content"]["parts"] if not p.get("thought")))
        print(f"{m}: 200 in {t:.1f} s ({d.get('modelVersion')}): " + json.dumps({k: r.get(k) for k in ("condition", "contents", "hs6", "sizeClass", "destinationVerdict", "handling")}))
    else:
        err = d.get("error", {})
        print(f"{m}: HTTP {code} in {t:.1f} s: {err.get('status')} {err.get('message', '')[:300]}")
        for det in err.get("details", []):
            print("   detail:", json.dumps({k: v for k, v in det.items() if k != "@type"} | {"type": det.get("@type", "").split("/")[-1]})[:600])
    time.sleep(PACE)
