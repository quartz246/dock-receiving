# HTS classification without hts.viaboxwarehouse.com: a RAG on the device + Firebase AI Logic

The contents card used to call `https://hts.viaboxwarehouse.com` (`/api/lines`, `/api/classify`). Since Nov 2026 that
host answers this box with a Cloudflare 403, and the app must not depend on a server we run. The same code now runs
inside the app, shaped as retrieval-augmented generation.

## What the service does (read from hts-service, fleet2 copy = local copy, md5-identical data)

- No LLM, no embeddings, no destination-country logic, no API keys. Pure keyword retrieval (`classify/core.py`, `web/app.py`, Flask/waitress).
- Data: `data/rulings.sqlite` (10.4 MB: 26,031 CBP CROSS rulings, **subjects only, no ruling text**; TRAIN 22,729 dated
  2017-03-07..2025-09-18, TEST 3,302 sealed after 2025-09-19), `data/hts.sqlite` (18.8 MB: 29,860 HTS lines, revision
  2026HTSRev19), `data/index/bm25.pkl` (3.7 MB: BM25 postings, TRAIN subjects x4 + HTS line text).
- `/api/classify?q=` : BM25 (k1 1.2, b 0.75) over ruling subjects, top 60 rulings -> every HTS code they cite gets
  `score / sqrt(#codes in the ruling)`; candidate total = 0.75 x (rule score / max) + 0.25 x (BM25 over HTS line text / max);
  codes must exist in the schedule (`map_code` pads to 8/10 digits); chapters 98/99 dropped; schedule-only fallback
  lines if they share a 4-digit heading with a retrieved ruling; top 8; confidence high/medium/low from score share.
  Fields: `hts_code, hts_digits, description, duty_rate (= general), special, column2, unit, confidence, rulings[]`.
- `/api/lines?hs6=&q=` : HTS lines under an HS-6, ranked by word overlap with q, "Other" first on ties, parent text
  prepended for "Other" lines, duty inherited from the nearest parent line.
- The service's own eval (`eval/baseline.py`, sealed TEST, n=100 seed 42): top-1 HS6 24 %, top-5 45 %.
- Allowed / restricted / prohibited per destination is **not** in the service: it comes from the Gemini inspection
  (`destinationVerdict`, `destinationNote`) and the app's rules, unchanged.

## What the app does now

| Step | Where | Code |
|---|---|---|
| RETRIEVE: port of `/api/classify` + `/api/lines`, same float order and tie order | on device (iOS Swift, web JS) | `ios/Dock/HtsRag.swift`, `app/src/htsRag.js` |
| Passages: top 3 lines under Gemini's HS-6, then the rulings classifier's candidates (max 10), each with HS-6 heading text (`hs6.json`), US line text, duty and up to 3 citing CBP rulings | on device | `retrieve()` |
| GENERATE: the goods text + ONLY the passages; structured output `{passage, hts_code, rulings[], reason}` (web: `hts_code` is an enum of the retrieved codes) | Gemini `gemini-3.5-flash-lite` through Firebase AI Logic | `Hts.classify` (Engine.swift), `htsPickRag` (ai.js) |
| Offline / cloud failure: same passages, same schema | Apple on-device model (iOS) / Gemini Nano via AI Logic `PREFER_IN_CLOUD` (web) | same |
| Validate: the code must be one of the passages, cited rulings must be in the context; else retrieval top-1 is shown | on device | `HtsRag.validate`, `validatePick` |

UI: the card is unchanged (HTS code, description, duty, agrees/disagrees with Gemini HS-6) plus the CBP ruling numbers
under each line and two RAG step lines: "Retrieved n passages on device in X ms" -> "Gemini · Firebase AI Logic picked
HTS … citing ruling N…" (also in the Firebase feed on iOS). Logs: `[Dock] rag retrieve n= ms=`, `[Dock] rag generate
source=cloud|device|none ms= cited= pick=`. Receipts gain `hts_rulings`.

## Data: bundle vs Hosting

`hts_rag.json` (built by `bench/hts/build_pack.py` from the service's sqlite + pkl; asserts the index order and doc
lengths match `bm25.pkl`): 22,729 TRAIN rulings `[number, collection, date, subject, codes]` + 29,860 HTS lines.
**6.55 MB raw, 1.20 MB gzip, 0.83 MB xz.** iOS: bundled in the app (`ios/Dock/Resources`, ~0.8-1.2 MB of the
compressed IPA). Web: `app/public/data/hts_rag.json`, served by Firebase Hosting (`firebase.json` hosting -> `app/dist`),
1.2 MB on the wire with gzip, fetched once at start and cached. The index is rebuilt from it at first use (node: 0.34 s).
Sealed TEST rulings are not in the pack.

## Firestore vector search?

Not used. Classic `findNearest` is in the server SDKs only; the web/iOS client SDKs reach vector search only through
Firestore **Pipelines** (`findNearest` stage, Firestore Enterprise edition; firebase JS 13.4.0 ships it in
`firestore/pipelines`). Our database is the existing one (Standard, not checked from the console). Embeddings: the
Firebase AI Logic client SDK (firebase 13.4.0 `@firebase/ai`) has no embed call, so the query vector could not be made
through AI Logic without a server. On-device BM25 retrieval costs nothing, works offline and matches the service exactly.

## Parity and accuracy (measured; scripts in `bench/hts/`)

Retrieval port vs the ORIGINAL service code (`classify/core.py` run unmodified on this box under
`systemd-run --user --scope -p MemoryMax=8G`; `/api/lines` and a 60-query `/api/classify` check against the original
`web/app.py` still running on fleet2, LAN 192.0.2.10:8101):

| Set | n | top-1 HS6 port = original | full top-8 list + confidence + cited rulings identical | `/api/lines` identical |
|---|---|---|---|---|
| CBP sealed TEST sample (baseline.py selection, seed 42) | 500 | 500/500 | 500/500 | 490/490 |
| bench/hs/items.json | 20 | 20/20 | 20/20 | 20/20 |
| real-photo contents (SHIFT_REAL.md) | 5 | 5/5 | 5/5 | 5/5 |
| live fleet2 service, `/api/classify` | 60 | 60/60 | 60/60 | |

Latency: original classify median 10.8 ms (Python, this box); port median 1.9 ms, p90 5.1 ms (node); index build 0.34 s.

Accuracy vs labels, top-1 HS6 (`bench/hts/rag_bench.mjs`; Gemini = `gemini-3.5-flash-lite` through Firebase AI Logic,
temperature 0, text only). "Gemini alone" = Gemini's HS-6 from the description (stands in for the inspection's hs6 and is
the hint the app RAG gets). Labels: CBP TEST = the ruling's own codes (98/99 removed); items20 = hand labels;
real5 = the HS-6 Gemini gave 3/3 from the photo (not a broker's answer).

| Set | n | service top-1 | Gemini alone | RAG, no hint | RAG as in the app | label in passages | picks rejected |
|---|---|---|---|---|---|---|---|
| CBP TEST | 100 | 22 % | 45 % | 36 % | **49 %** | n/a | 0 |
| items20 | 20 | 20 % | 90 % | 55 % | **95 %** | 95 % | 0 |
| real5 | 5 | 20 % | 60 % | 40 % | 60 % | 80 % | 0 |

Generate step: median 1.07 s, p90 1.20 s (cloud, network included); retrieve median 4 ms. The web app's own SDK path
(`bench/hts/web_rag_probe.mjs`, Chrome, dev server) measured 0.96-1.78 s per pick, `inferenceSource` in_cloud.
CBP TEST row: run of 2026-11-27 parsed from the bench log (the run was then throttled by HTTP 429 on items 113+).

Where the port is worse or loses:
- The service's own retrieval is weak (22 % top-1): it ranks on ruling subjects only. RAG with no hint (36 %) is still
  below Gemini alone (45 %); the app always has the inspection's HS-6, and with it RAG beats Gemini alone on every set
  (49 vs 45, 19 vs 18, 3 vs 3). That is the shipped mode.
- real5 Tonies: text "Tonies audio figurines" -> Gemini HS-6 8523.52 (smart media), RAG kept it. With the photo's
  HS-6 950300 (what the phone has) the web probe picked 9503.00.00.90 citing N289496. Apparel: "women's knit and woven
  tops" -> 6106 (blouses) both with and without the photo hint; the label 6110.20 (sweaters) is Gemini's own photo answer.
- Darbukas without a hint retrieve no 9206 passage (picked 7116, pearl articles); with the photo HS-6 920600 they pass.

Not checked: the Swift port was not compiled or run here (no Xcode); its first-use index build time on a phone; Apple
on-device model pick quality; Gemini Nano pick quality on web (cloud was reachable in every run).

## Quota

The Dock project's free tier is 500 generateContent requests per day per model (`gemini-3.5-flash-lite`,
`GenerateRequestsPerDayPerProjectPerModel-FreeTier`, measured 2026-11-27). The RAG pick is one more call per parcel
(inspect + pick = 2), so about 250 parcels a day on the free tier. While the shared quota pause is on (`CloudQuota`,
ai.js `cloudQuota`), the pick goes straight to the on-device model, or the retrieval top-1 is shown; no request is sent.
The parity bench above used about 410 of the 500 calls of 2026-11-27 (rag_bench.mjs); do not rerun it on the app's
project on a demo day.
