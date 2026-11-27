#!/usr/bin/env python3
"""Run parcel photos through the iOS app's cloud inspect call (gemini-3.5-flash-lite via Firebase AI Logic),
N times each, and print what the phone would show: condition, contents, HS-6, size, zone (the app's own
decideZone rules, ported), pack summary, time.

usage: python3 bench/real_shift.py PHOTO_DIR_OR_FILES... [-n 3] [--country India] [--weight-lb 11.9] [--json out.json]
       python3 bench/real_shift.py --label LABEL.jpg [-n 3]    (cloud label re-read; recipient is never printed)

Same request as ios/Dock/Engine.swift inspect(): system instructions = Engine.inspectInstructions, user turn =
"Inspect this incoming parcel. Destination country: X." + the photo, JSON schema = the @Generable Inspection
struct (same field names, guides and enums), temperature 0. Uses the web app's Firebase config (app/.env.local)
and its registered App Check debug token (~/.config/configstore/firebase-appcheck.json). Keys are never printed.
Photos are read from disk only; nothing is written next to them.
"""
import argparse, base64, json, os, re, sys, time, urllib.error, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ap = argparse.ArgumentParser()
ap.add_argument("photos", nargs="*")
ap.add_argument("-n", type=int, default=3)
ap.add_argument("--model", default="gemini-3.5-flash-lite")
ap.add_argument("--country", default="India")
ap.add_argument("--weight-lb", type=float, default=None, help="label weight for the zone/pack rules")
ap.add_argument("--label", help="run the cloud label re-read on this photo instead")
ap.add_argument("--contents", action="store_true", help="photos show goods out of an opened box (Engine.contentsInstructions)")
ap.add_argument("--pace", type=float, default=4.0, help="seconds between calls (free-tier per-minute quota)")
ap.add_argument("--json", help="write all runs here")
ap.add_argument("--env", default=os.path.join(HERE, "..", "app", ".env.local"))
a = ap.parse_args()

# --- the app's prompts and schema (keep in sync with ios/Dock/Engine.swift) ---
SWIFT = open(os.path.join(HERE, "..", "ios", "Dock", "Engine.swift")).read()
def swift_block(name):
    m = re.search(rf'static let {name} = """\n(.*?)\n\s*"""', SWIFT, re.S)
    return "\n".join(l.strip() for l in m.group(1).splitlines())
INSPECT_SYS, LABEL_SYS, CONTENTS_SYS = swift_block("inspectInstructions"), swift_block("labelInstructions"), swift_block("contentsInstructions")

def generable(struct):
    """JSON schema from a @Generable struct's @Guide lines."""
    body = re.search(rf"struct {struct} \{{(.*?)\n\}}", SWIFT, re.S).group(1)
    props, order = {}, []
    for g, v, t in re.findall(r'@Guide\((.*?)\)\n\s*var (\w+): (\[?\w+\]?)', body):
        desc = re.search(r'description: "([^"]*)"', g).group(1)
        enum = re.search(r'\.anyOf\(\[(.*?)\]\)', g)
        typ = {"String": "string", "Bool": "boolean", "Int": "integer", "[String]": "array"}[t]
        p = {"type": typ, "description": desc}
        if typ == "array": p["items"] = {"type": "string"}
        if enum: p["enum"] = re.findall(r'"([^"]+)"', enum.group(1))
        props[v] = p; order.append(v)
    return {"type": "object", "properties": props, "required": order, "propertyOrdering": order}

# --- Firebase AI Logic auth (web app config + App Check debug token) ---
env = dict(l.rstrip("\n").split("=", 1) for l in open(a.env) if "=" in l and not l.startswith("#"))
cfg = json.loads(env["VITE_FIREBASE_CONFIG"].strip().strip("'\""))
KEY, PROJECT, APP = cfg["apiKey"], cfg["projectId"], cfg["appId"]
DEBUG = json.load(open(os.path.expanduser("~/.config/configstore/firebase-appcheck.json")))["tokens"][APP]
REF = {"Referer": "http://localhost:8181/"}

def post(url, body, headers, timeout=60):
    req = urllib.request.Request(url, json.dumps(body).encode(), {"Content-Type": "application/json", **REF, **headers})
    t = time.time()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r: return r.status, json.load(r), time.time() - t
    except urllib.error.HTTPError as e:
        try: d = json.loads(e.read() or b"{}")
        except Exception: d = {}
        return e.code, d, time.time() - t
    except Exception as e:
        return 0, {"error": {"message": repr(e)}}, time.time() - t

code, d, _ = post(f"https://firebaseappcheck.googleapis.com/v1/projects/{PROJECT}/apps/{APP}:exchangeDebugToken?key={KEY}", {"debugToken": DEBUG}, {})
if code != 200: sys.exit(f"App Check exchange failed {code}: {d.get('error', {}).get('message', '')[:200]}")
H = {"x-goog-api-key": KEY, "X-Firebase-AppCheck": d["token"]}
URL = f"https://firebasevertexai.googleapis.com/v1beta/projects/{PROJECT}/models/{a.model}:generateContent"

def call(system, text, img, schema):
    body = {"systemInstruction": {"parts": [{"text": system}]},
            "contents": [{"role": "user", "parts": [{"text": text}, {"inlineData": {"mimeType": "image/jpeg", "data": base64.b64encode(open(img, "rb").read()).decode()}}]}],
            "generationConfig": {"temperature": 0, "responseMimeType": "application/json", "responseSchema": schema}}
    for attempt in range(4):
        time.sleep(a.pace)
        code, d, t = post(URL, body, H)
        if code == 200:
            txt = "".join(p.get("text", "") for p in d["candidates"][0]["content"]["parts"] if not p.get("thought"))
            return json.loads(txt), t, d.get("modelVersion")
        msg = d.get("error", {}).get("message", "")[:160]
        print(f"   http {code} after {t:.1f} s: {msg}", file=sys.stderr)
        time.sleep(15 if code == 429 else 2)
    return None, t, None

# --- the app's put-away rules (ios/Dock/Rules.swift decideZone, Packing.plan), known customer ---
def zone(i, w=None):
    h = i.get("handling", [])
    desc = i.get("customsDescription") or i.get("contents") or ""
    why = []
    if i.get("destinationVerdict") == "prohibited": why.append("prohibited at destination")
    if desc.lower() == "unknown":
        if not why and i.get("condition") == "major_damage": return "cage", ["major damage: customer decides", "contents unknown: open with damage photos"]
        why.append("contents unknown")
    if why: return "hold", why
    if i.get("condition") == "major_damage": return "cage", ["major damage: customer decides"]
    if i.get("lithium") == "battery_only": why.append("lithium batteries shipped alone")
    if "aerosol" in h: why.append("aerosol")
    if "perfume" in h: why.append("perfume (flammable)")
    if why: return "dg", why
    if i.get("sizeClass") in ("large", "oversize"): why.append(i["sizeClass"] + " box")
    if w is not None and w >= 50: why.append(f"{round(w)} lb")
    if "oversize" in h: why.append("oversize")
    if why: return "floor", why
    return "shelf", ["regular parcel"]

FRAGILE = ["glass", "ceramic", "porcelain", "crystal", "mirror", "china", "vase", "wine"]
def pack(i, w=None):
    box = i.get("boxType") or "single_wall"; void = i.get("voidFill"); frag = i.get("fragileHandling"); ruled = False
    goods = (i.get("customsDescription", "") + " " + i.get("contents", "")).lower(); h = i.get("handling", []); extras = []
    bat = i.get("batteryHandling", "")
    if i.get("lithium") in ("in_equipment", "with_equipment"): bat = "UN3481 lithium mark; terminals protected, device switched off"; ruled = True
    elif i.get("lithium") == "battery_only": bat = "UN3480 lithium mark; cargo aircraft only"; ruled = True
    if "fragile" in h or frag or any(x in goods for x in FRAGILE):
        box = box if box == "crate" else "double_wall"; void = frag = True; ruled = True
    if w is not None and w >= 50: box = box if box == "crate" else ("crate" if w >= 100 else "double_wall"); ruled = True
    if "liquid" in h: extras = ["sealed bag", "this side up"]; ruled = True
    if not ruled and i.get("packSummary"): return i["packSummary"]
    name = {"single_wall": "Single-wall box", "double_wall": "Double-wall box", "crate": "Wooden crate", "original_box_ok": "Original box"}.get(box, "Box")
    parts = [name + (" with void fill" if void else "")]
    if frag: parts.append("fragile, handle with care")
    if extras: parts.append("liquid in a sealed bag, this side up")
    if bat: parts.append(bat)
    return "; ".join(parts) + "."

out = {}
if a.label:
    schema = generable("LabelRead")
    runs = []
    for k in range(a.n):
        r, t, mv = call(LABEL_SYS, "OCR text of the label:\n", a.label, schema)  # the phone adds Vision OCR text here; none on Linux
        if r: r["recipient"] = "<redacted>" if r.get("recipient") else ""
        runs.append({"t": round(t, 2), "model": mv, **(r or {"error": True})})
        print(f"run {k+1} {t:.1f} s {mv}: " + json.dumps({x: (r or {}).get(x) for x in ("carrier", "tracking", "suite", "zip", "sender", "weight", "fragile")}))
    out[os.path.basename(a.label)] = runs
else:
    files = []
    for p in a.photos:
        files += sorted(os.path.join(p, f) for f in os.listdir(p) if f.lower().endswith((".jpg", ".jpeg"))) if os.path.isdir(p) else [p]
    schema = generable("Inspection")
    for f in files:
        name = os.path.basename(f); runs = []
        print(f"\n== {name}")
        for k in range(a.n):
            r, t, mv = call(CONTENTS_SYS if a.contents else INSPECT_SYS,
                            f"These goods came out of the parcel. Destination country: {a.country}." if a.contents else f"Inspect this incoming parcel. Destination country: {a.country}.", f, schema)
            if not r:
                runs.append({"t": round(t, 2), "error": True}); print(f" run {k+1}: FAILED"); continue
            z, why = zone(r, a.weight_lb)
            r.update({"_t": round(t, 2), "_model": mv, "_zone": z, "_why": why, "_pack": pack(r, a.weight_lb)})
            runs.append(r)
            print(f" run {k+1} {t:4.1f} s | {r['condition']:<12} | {r['sizeClass']:<8} | hs6 {r['hs6'] or '-':<6} | {z:<5} | {r['contents'][:60]} | {','.join(r['handling'])} | {r['destinationVerdict']}")
            print(f"     customs: {r['customsDescription'][:90]} x{r['quantity']} | pack: {r['_pack'][:110]}")
            if r.get("damageNotes"): print(f"     damage: {r['damageNotes'][:120]}")
            if r.get("carrierNotes"): print(f"     carrier notes: {r['carrierNotes'][:120]}")
        out[name] = runs
if a.json: json.dump(out, open(a.json, "w"), indent=1)
