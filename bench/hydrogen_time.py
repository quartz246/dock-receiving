#!/usr/bin/env python3
"""Time one image -> gemini-4-hydrogen through Firebase AI Logic (same path the app uses). No phone needed.

usage: python3 bench/hydrogen_time.py IMAGE [-n RUNS] [--model NAME] [--plist GoogleService-Info.plist]

Needs: the app's GoogleService-Info.plist (API key, gitignored) and an App Check debug token
registered with `firebase appcheck:debugtokens:create --app <iOS app id>` (saved to the local firebase config).
"""
import argparse, base64, json, os, re, sys, time, urllib.error, urllib.request

ap = argparse.ArgumentParser()
ap.add_argument("image")
ap.add_argument("-n", type=int, default=1)
ap.add_argument("--model", default="gemini-4-hydrogen")
ap.add_argument("--plist", default=os.path.join(os.path.dirname(__file__), "..", "ios", "Dock", "Resources", "GoogleService-Info.plist"))
ap.add_argument("--timeout", type=int, default=300)
a = ap.parse_args()

pl = open(a.plist).read()
get = lambda k: re.search(rf"<key>{k}</key>\s*<string>([^<]+)", pl).group(1)
KEY, PROJECT, APP, BID = get("API_KEY"), get("PROJECT_ID"), get("GOOGLE_APP_ID"), get("BUNDLE_ID")
DEBUG = json.load(open(os.path.expanduser("~/.config/configstore/firebase-appcheck.json")))["tokens"][APP]

def post(url, body, headers):
    req = urllib.request.Request(url, json.dumps(body).encode(), {"Content-Type": "application/json", **headers})
    t = time.time()
    try:
        with urllib.request.urlopen(req, timeout=a.timeout) as r:
            return r.status, json.load(r), time.time() - t
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}"), time.time() - t
    except Exception as e:
        return 0, {"error": {"message": repr(e)}}, time.time() - t

code, d, t = post(f"https://firebaseappcheck.googleapis.com/v1/projects/{PROJECT}/apps/{APP}:exchangeDebugToken?key={KEY}",
                  {"debugToken": DEBUG}, {"X-Ios-Bundle-Identifier": BID})
if code != 200: sys.exit(f"App Check exchange failed {code}: {d.get('error', {}).get('message')}")
print(f"app check token ok ({t*1000:.0f} ms)")
H = {"x-goog-api-key": KEY, "X-Ios-Bundle-Identifier": BID, "X-Firebase-AppCheck": d["token"]}

mime = "image/png" if a.image.lower().endswith(".png") else "image/jpeg"
body = {
    "contents": [{"role": "user", "parts": [
        {"text": "You are the senior receiving inspector at a package forwarding warehouse. Be strict about damage. "
                 "Return JSON: condition (intact|minor_damage|major_damage|no_parcel), damage_notes, contents, "
                 "hs6 (6 digits), handling (list), restricted (bool), packing (one sentence)."},
        {"inlineData": {"mimeType": mime, "data": base64.b64encode(open(a.image, "rb").read()).decode()}}]}],
    "generationConfig": {"responseMimeType": "application/json"},
}
url = f"https://firebasevertexai.googleapis.com/v1beta/projects/{PROJECT}/models/{a.model}:generateContent"
times = []
for i in range(a.n):
    code, d, t = post(url, body, H)
    if code == 200:
        times.append(t)
        u = d.get("usageMetadata", {})
        txt = "".join(p.get("text", "") for p in d["candidates"][0]["content"]["parts"] if not p.get("thought"))
        print(f"run {i+1}: {t:.1f} s  model={d.get('modelVersion')}  thinking={u.get('thoughtsTokenCount', 0)} tok\n{txt}")
    else:
        print(f"run {i+1}: FAILED {code} after {t:.1f} s: {d.get('error', {}).get('message', '')[:200]}")
if times:
    times.sort()
    print(f"\n{len(times)}/{a.n} ok  min {times[0]:.1f} s  median {times[len(times)//2]:.1f} s  max {times[-1]:.1f} s")
