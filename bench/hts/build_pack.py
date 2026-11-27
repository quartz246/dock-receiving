"""Build the Dock HTS RAG pack from the hts-service data (no network).

Reads hts-service/data/{rulings.sqlite,hts.sqlite,index/bm25.pkl} (TRAIN rulings only, in the index's own order)
and writes app/public/data/hts_rag.json + ios/Dock/Resources/hts_rag.json. The app rebuilds the same BM25 index
from these rows at first use (ruling subject x4, HTS line description_flat), see app/src/htsRag.js, ios/Dock/HtsRag.swift.
Usage: python3 bench/hts/build_pack.py [/path/to/hts-service]
"""
import json, os, pickle, re, shutil, sqlite3, sys
from collections import Counter

SVC = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/hts-service")
HERE = os.path.dirname(os.path.abspath(__file__)); REPO = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, SVC)
from classify.core import tokenize, norm_code  # the service's own tokenizer, for the self-check

blob = pickle.load(open(os.path.join(SVC, "data/index/bm25.pkl"), "rb"))
rc = sqlite3.connect(os.path.join(SVC, "data/rulings.sqlite")); rc.row_factory = sqlite3.Row
rows = {r["id"]: r for r in rc.execute("SELECT id, collection, ruling_number, ruling_date, split, subject, hts_codes, text FROM rulings WHERE split='TRAIN'")}
rulings = []
for i, rid in enumerate(blob["ruling_ids"]):
    r = rows[rid]
    assert r["split"] == "TRAIN" and not r["text"]  # index = subject only (no ruling text in this corpus)
    toks = Counter(tokenize(r["subject"]))
    assert sum(toks.values()) * blob["meta"]["subject_weight"] == blob["doc_len"][i], rid
    codes = [norm_code(c) for c in (r["hts_codes"] or "").split(",") if norm_code(c)]
    rulings.append([r["ruling_number"], r["collection"], r["ruling_date"], r["subject"] or "", ",".join(codes)])

hc = sqlite3.connect(os.path.join(SVC, "data/hts.sqlite")); hc.row_factory = sqlite3.Row
rev = dict(hc.execute("SELECT key, value FROM meta")).get("revision")
lines = []
for r in hc.execute("SELECT * FROM hts_lines"):  # same order as Classifier.lines
    lines.append([r["id"], r["htsno"] or "", r["htsno_digits"] or "", r["description_flat"] or "", r["unit"] or "",
                  r["general"] or "", r["special"] or "", r["other"] or "", r["chapter"] or 0])
sched = [l[0] for l in lines if tokenize(l[3])]
assert sched == list(blob["sched_ids"]), "schedule index order differs"
pack = {"source": "hts-service data: CBP CROSS rulings (TRAIN split) + USITC HTS; public-domain US government data",
        "revision": rev, "test_cutoff": blob["meta"]["test_cutoff"], "subject_weight": blob["meta"]["subject_weight"],
        "rulings_cols": ["ruling_number", "collection", "date", "subject", "codes"], "rulings": rulings,
        "lines_cols": ["id", "htsno", "digits", "description", "unit", "general", "special", "column2", "chapter"], "lines": lines}
out = os.path.join(REPO, "app/public/data/hts_rag.json")
with open(out, "w") as f: json.dump(pack, f, separators=(",", ":"), ensure_ascii=False)
shutil.copy(out, os.path.join(REPO, "ios/Dock/Resources/hts_rag.json"))
print(f"rulings {len(rulings)}  lines {len(lines)}  sched {len(sched)}  revision {rev}  {os.path.getsize(out)/1e6:.2f} MB")
