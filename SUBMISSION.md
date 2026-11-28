# FireDock: Devpost submission text (#BuildHybridAI)

**Tagline:** Every box in a forwarding warehouse needs five answers. Firebase AI Logic gives them: the label read on the phone, the photo judged by Gemini, the customs code picked from retrieved CBP rulings.

## Inspiration
A package forwarding warehouse receives hundreds of boxes a day for customers abroad. Each one needs five answers:
- whose is it?
- is it damaged?
- what's inside?
- can it ship to that country?
- where does it go?

Today a receiver types all of it by hand, and the label carries a customer's name and address.

## What it does
- **Label (on device):** the shipping label is read on the iPhone through Firebase AI Logic's on-device path. Names and addresses never go to the cloud ("labels sent to cloud: 0").
- **Inspect (Gemini):** the box photo goes to Gemini 3.1 Flash-Lite through Firebase AI Logic (structured output), which returns the damage grade, contents, size and handling.
  - If nothing outside says what's inside, FireDock asks for the box to be opened, then inspects the contents photo.
- **Customs code (HTS RAG):** BM25 on the phone retrieves 10 passages from 22,729 U.S. CBP ruling subjects in about 20 ms.
  - Gemini then picks the HTS-10 line from those passages and cites the rulings.
  - A pick that is not among the retrieved lines is rejected.
- **Put away (Firebase AI decides):** Gemini through Firebase AI Logic chooses the zone (customer shelf, large box floor, damage cage, dangerous goods, or hold) and gives its reason.
  - The on-device model takes over when the cloud is unavailable.
  - Code keeps safety limits (a crushed box can never go to a customer shelf) and takes the free cell from live Firestore inventory.
  - The receipt and photo are written to Firestore with offline persistence.
- **Ship (Firebase AI decides the pick path):** the customer who has waited longest goes first, and Gemini orders the pick stops. The answer is used only if it is exactly the same stops.

## How we built it (Firebase)
- **Firebase AI Logic:**
  - Gemini (photo inspection, HTS pick, put-away zone, pick path) with structured output
  - on-device inference for label reading and the fallback
- **App Check** (enforced) and **Anonymous Auth**: only the real app reaches Gemini.
- **Firestore:** receipts, photos and inventory, with security rules and offline writes.
- **Stack:** SwiftUI. The HTS index is bundled (`hts_rag.json`, a port of the warehouse's HTS service).

## Measured on an iPhone, one silent real-box take (Nov 28 2026)

| Step | Time |
|---|---|
| Label read on device | 2.3–4.5 s |
| Box inspection (Gemini) | 2.4–3.1 s |
| Contents inspection (Gemini) | 2.7–3.7 s |
| HTS retrieval on device | 11–34 ms |
| HTS generation (Gemini) | 1.2–3.6 s |
| Firestore receipt write | 179–316 ms |

Placement decision (Gemini): 0.8–1.0 s. Pick path (Gemini): 1.4 s.

## Challenges
- **Speed.** The free-tier quota and first-call latency forced one cloud call per photo, a hedge request, and a shared quota pause.
- **Grounding.** Customs codes had to be grounded: the RAG plus the reject rule replaced free-form HS guesses.

## Built with
swift, swiftui, firebase-ai-logic, gemini, foundation-models, app-check, firestore, firebase-auth
