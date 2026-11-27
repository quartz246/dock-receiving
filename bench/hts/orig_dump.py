"""Run the ORIGINAL hts-service classifier (classify/core.py, unmodified) on the parity set and dump its answers.

Sets: sealed TEST sample (eval/baseline.py's selection: seed 42), bench/hs/items.json (20), real shift contents (5).
Usage: python3 bench/hts/orig_dump.py /path/to/hts-service OUT.json [--n 500]
"""
import json, os, random, sys, time
SVC, OUT = sys.argv[1], sys.argv[2]
N = int(sys.argv[sys.argv.index("--n") + 1]) if "--n" in sys.argv else 500
sys.path.insert(0, SVC); sys.path.insert(0, os.path.join(SVC, "data"))
from classify.core import Classifier, norm_code
import split as split_mod
HERE = os.path.dirname(os.path.abspath(__file__))

con = split_mod.connect(os.path.join(SVC, "data", "rulings.sqlite"))
test = split_mod.test_rows(con, purpose=split_mod.EVALUATION)
codes_of = lambda raw: [c for c in (raw or "").split(",") if norm_code(c)]
usable = [r for r in test if r["subject"] and codes_of(r["hts_codes"])]
sample = random.Random(42).sample(usable, min(N, len(usable)))
items = [{"set": "cbp_test", "id": f'{r["collection"]} {r["ruling_number"]}', "q": r["subject"],
          "hs6": sorted({(norm_code(c) + "000000")[:6] for c in codes_of(r["hts_codes"]) if norm_code(c)[:2] not in ("98", "99")})}
         for r in sample]
items += [{"set": "items20", "id": f"i{k}", "q": x["q"], "hs6": x["hs6"]} for k, x in enumerate(json.load(open(os.path.join(HERE, "..", "hs", "items.json"))))]
# Real-photo contents (video/SHIFT_REAL.md): contents text as Gemini returned it; label = the HS-6 Gemini gave 3/3 from the photo.
REAL = [("7566 apparel", "Women's knit and woven tops", "611020"), ("7538 freezer", "Frigidaire Gallery 7.0 cu ft chest freezer", "841830"),
        ("7526 darbukas", "Mother-of-pearl darbuka drums", "920600"), ("7565 sequin dress", "Maggy London sequin dress", "610443"),
        ("7567 Tonies", "Tonies audio figurines", "950300")]
items += [{"set": "real5", "id": i, "q": q, "hs6": [h]} for i, q, h in REAL]

clf = Classifier()
for it in items:
    t = time.perf_counter(); r = clf.classify(it["q"]); it["orig_ms"] = (time.perf_counter() - t) * 1000
    it["orig"] = [{"hts_digits": c["hts_digits"], "score": c["score"], "confidence": c["confidence"],
                   "rulings": [x["ruling_number"] for x in c["rulings"]]} for c in r["candidates"]]
json.dump(items, open(OUT, "w"), indent=0)
ms = sorted(i["orig_ms"] for i in items)
print(f"{len(items)} items, original classify median {ms[len(ms)//2]:.1f} ms p90 {ms[int(len(ms)*.9)]:.1f} ms")
