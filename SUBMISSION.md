# FireDock: Devpost submission text (#BuildHybridAI)

**Tagline:** FireDock: on-premise warehouse AI. No server required. The phone at the dock is the AI: it reads the label and picks the shelf, with zero uploads. Gemini comes in later, at shipping, only for photos of the goods.

## Inspiration
A forwarding warehouse takes in thousands of parcels a day for customers abroad. Each one raises two questions:
- right now: whose is it, and where does it go?
- later: what is inside, what is its harmonized (HS) code, and what goes on the customs declaration?

The first has to be fast and private: the label carries a customer's name and address. The second needs a strong model, and nobody should wait for it at the dock.

## What it does
**1 · Receiving station (on device only).** A camera sits above the receiving table.
- **Frame 1, the label:** read on the device through Firebase AI Logic's on-device path (text recognition + the on-device model, typed output): customer, carrier, tracking, weight. It never leaves the device.
- **Frame 2, the contents:** the photo is saved with the receipt. It is not analysed here.
- **Location:** the same on-device model picks the zone from the label facts. Code keeps hard limits (unknown customer → hold, marked damaged → cage, 50 lb or more → floor) and takes the free cell from live Firestore inventory.
- The screen carries a counter: **sent to cloud at receiving: 0**.

**2 · Shipment prep (cloud, later).** When a customer's parcels are ready to leave:
- **Gemini reads each saved contents photo** through Firebase AI Logic (multimodal, JSON schema): the goods, the quantity, the condition, and whether they can go to that country.
- **Harmonized code:** BM25 on the device retrieves 10 passages from 22,729 U.S. CBP ruling subjects in about 25 ms. Gemini must pick from those passages and cite the rulings; a pick that was not retrieved is rejected. The declaration carries the international 6-digit code.
- **Documents:** the app fills in a commercial invoice, a packing list (how to pack each parcel, which labels), a customs declaration and an export filing check, laid out as forms. Value, origin and signature are left for the shipper.
- **Print:** one tap prints them on the warehouse network (AirPrint, no internet needed), or queues them in Firestore for a print station. The demo has no print-station program consuming that queue.
- Then the shipment is picked and the receipts are marked shipped.

## How we built it (Firebase)
- **Firebase AI Logic:**
  - Gemini with image input and structured output (package assessment, HS pick, placement, pick path, claim draft)
  - on-device inference for label reading and for the fallback
- **App Check** (enforced) and **Anonymous Auth**: only the real app reaches Gemini.
- **Firestore:** receipts, photos and inventory, with security rules and offline writes that sync later.
- **Stack:** SwiftUI. The HS index is bundled in the app (`hts_rag.json`).

## Measured on an iPhone, real items (Nov 28 2026)

| Step | Path | Time |
|---|---|---|
| Label read | on device | 2.5–4.5 s |
| Location pick | on device | 1.2–1.4 s |
| Parcel at the station, label to stored | on device | 9–13 s, 0 cloud calls |
| Contents photo | Gemini | 2.1–3.6 s |
| HS retrieval | on device | 24–27 ms |
| HS pick | Gemini | 1.1–14.7 s (slow runs triggered a second, hedged request) |
| Shipment of 2 parcels, prep | Gemini | 7–29 s |

## Challenges
- **The on-device model made a wrong call.** It sent an 11.9 lb parcel to the large-box floor. Weight became a hard limit in code; the model chooses only inside the limits.
- **Grounding.** A free-form HS guess is not good enough for customs. Retrieval plus the reject rule replaced it.
- **Privacy.** The label is the one thing with a name and address on it, so it is the one thing no cloud model ever sees.

## What's next
A fixed camera with automatic frame capture, carrier label printing, destination duty estimates, and Android with Gemini Nano.

## Built with
swift, swiftui, firebase-ai-logic, gemini, foundation-models, app-check, firestore, firebase-auth
