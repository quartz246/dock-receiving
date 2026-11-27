"""Inspect-call latency vs photo size / JPEG quality / thinking config, app prompt + Inspection schema, no retries.
Each run: PHOTO:SIDE:QUALITY[:nothink][:contents]. Keys never printed.
Usage: python3 bench/speed_probe.py MODEL RUN [RUN...] [--pace 6] [--json out.json]"""
import base64, io, json, os, re, sys, time, urllib.error, urllib.request
from PIL import Image
HERE = os.path.dirname(os.path.abspath(__file__))
argv = sys.argv[1:]
def opt(k, d):
    if k in argv: i = argv.index(k); v = argv[i + 1]; del argv[i:i + 2]; return v
    return d
PACE, OUT = float(opt("--pace", "6")), opt("--json", None)
model, runs = argv[0], argv[1:]
SWIFT = open(os.path.join(HERE, "..", "ios", "Dock", "Engine.swift")).read()
def block(n): return "\n".join(l.strip() for l in re.search(rf'static let {n} = """\n(.*?)\n\s*"""', SWIFT, re.S).group(1).splitlines())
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
        with urllib.request.urlopen(req, timeout=60) as r: return r.status, json.load(r), time.time() - t
    except urllib.error.HTTPError as e:
        try: return e.code, json.loads(e.read() or b"{}"), time.time() - t
        except Exception: return e.code, {}, time.time() - t
    except Exception as e: return 0, {"error": {"message": repr(e)}}, time.time() - t
c, d, _ = post(f"https://firebaseappcheck.googleapis.com/v1/projects/{PROJECT}/apps/{APP}:exchangeDebugToken?key={KEY}", {"debugToken": DEBUG}, {})
H = {"x-goog-api-key": KEY, "X-Firebase-AppCheck": d["token"]}
URL = f"https://firebasevertexai.googleapis.com/v1beta/projects/{PROJECT}/models/{model}:generateContent"
results = []
for k, run in enumerate(runs):
    f, side, q, *flags = run.split(":")
    im = Image.open(f).convert("RGB"); s = int(side) / max(im.size)
    im = im.resize((round(im.size[0] * s), round(im.size[1] * s)), Image.LANCZOS)
    buf = io.BytesIO(); im.save(buf, "JPEG", quality=int(q)); jpg = buf.getvalue()
    contents = "contents" in flags
    sch = schema
    if "slim" in flags:  # the fields the model must judge; packing marks and notes come from rules in code
        keep = ["condition", "damageNotes", "contents", "customsDescription", "hs6", "quantity", "handling", "lithium", "destinationVerdict", "destinationNote", "sizeClass"]
        sch = {"type": "object", "properties": {k: schema["properties"][k] for k in keep}, "required": keep, "propertyOrdering": keep}
    gc = {"responseMimeType": "application/json", "responseSchema": sch}
    if "t0" in flags: gc["temperature"] = 0
    if "nothink" in flags: gc["thinkingConfig"] = {"thinkingBudget": 0}
    if "minimal" in flags: gc["thinkingConfig"] = {"thinkingLevel": "minimal"}
    if "max" in flags: gc["maxOutputTokens"] = 700
    text = "These goods came out of the parcel. Destination country: India." if contents else "Inspect this incoming parcel. Destination country: India."
    body = {"systemInstruction": {"parts": [{"text": block("contentsInstructions" if contents else "inspectInstructions")}]},
            "contents": [{"role": "user", "parts": [{"text": text}, {"inlineData": {"mimeType": "image/jpeg", "data": base64.b64encode(jpg).decode()}}]}],
            "generationConfig": gc}
    if k: time.sleep(PACE)
    code, d, t = post(URL, body, H)
    row = {"run": run, "px": im.size, "kb": len(jpg) // 1024, "http": code, "s": round(t, 2)}
    if code == 200:
        u = d.get("usageMetadata", {}); row |= {"in_tok": u.get("promptTokenCount"), "out_tok": u.get("candidatesTokenCount"), "think_tok": u.get("thoughtsTokenCount", 0), "ver": d.get("modelVersion")}
        try:
            r = json.loads("".join(p.get("text", "") for p in d["candidates"][0]["content"]["parts"] if not p.get("thought")))
            row["answer"] = {x: r.get(x) for x in ("condition", "contents", "hs6", "sizeClass", "destinationVerdict")}
        except Exception as e: row["answer"] = f"unparsed {e}"
    else:
        err = d.get("error", {}); row["error"] = f"{err.get('status')} {err.get('message', '')[:200]}"
    print(json.dumps(row), flush=True); results.append(row)
if OUT: json.dump(results, open(OUT, "w"), indent=1)
