# FireDock: Devpost submission text (#BuildHybridAI)

**Tagline:** Ship abroad without the paperwork headache. FireDock works out the item, the harmonized code, the packing and the labels from a photo, with Firebase AI Logic: private things on the phone, pixels to Gemini, and it keeps working with no signal.

## Inspiration
For a small business, shipping abroad is not hard because of the box. It is hard because of the paperwork:
- what is this item, officially?
- what is its harmonized (HS) code?
- can it go to that country?
- how must it be packed, and which labels go on the box?

Today that is typed by hand from a label, looked up in a tariff book, and guessed. Mistakes mean a parcel held at customs or sent back.

## What it does
You tell FireDock what you run (online seller, shop, cafe or forwarder) and where you ship. Then, per parcel:
- **Label (on device):** the shipping label is read on the iPhone through Firebase AI Logic's on-device path. Names, addresses and tracking numbers are never typed and never sent to the cloud ("labels sent to cloud: 0").
- **Package assessment (Gemini, multimodal):** the box photo goes to Gemini 3.1 Flash-Lite through Firebase AI Logic with a JSON schema. It returns the condition, the contents, the size and the handling.
  - If nothing outside says what is inside, FireDock says so and asks for the box to be opened, then reads the contents photo.
- **Harmonized code (retrieval on the phone + Gemini):** BM25 on the phone retrieves 10 passages from 22,729 U.S. CBP ruling subjects in about 20 ms. Gemini must pick from those passages and cite the rulings; a pick that was not retrieved is rejected.
  - The export paperwork carries the international 6-digit HS code. The U.S. line and the rulings are shown as the evidence.
- **Destination check:** whether the item can go to the chosen country.
- **Customs declaration, drafted:** goods description, quantity, HS code, weight, how to pack it, and which labels go on the box (for example a double-wall box, void fill and a fragile label for hand drums).
- **Where it waits (Firebase AI decides):** Gemini chooses the place for the parcel and gives its reason; the on-device model takes over when the cloud is unavailable. Code keeps the safety limits and takes the free cell from live Firestore inventory.
- **Damage claim:** for a damaged parcel, a claim to the carrier or sender is drafted from the inspection.
- **Hybrid handoff:** with no signal, or when the cloud times out, the same request runs on the phone. The result is marked preliminary and checked again when the phone is back online.

## How we built it (Firebase)
- **Firebase AI Logic:**
  - Gemini with image input and structured output (package assessment, HS pick, placement, pick path, claim draft)
  - on-device inference for label reading and for the fallback
- **App Check** (enforced) and **Anonymous Auth**: only the real app reaches Gemini.
- **Firestore:** receipts, photos and inventory, with security rules and offline writes that sync later.
- **Stack:** SwiftUI. The HS index is bundled in the app (`hts_rag.json`).

## Measured on an iPhone, real boxes (Nov 28 2026)

| Step | Path | Time |
|---|---|---|
| Label read | on device | 2.7–4.9 s |
| Package assessment | Gemini | 2–8.8 s |
| HS retrieval | on device | 11–34 ms |
| HS pick | Gemini | 1.2–3.6 s |
| Placement decision | Gemini | 0.8–8 s |
| Pick path | Gemini | 0.9–1.4 s |
| Firestore receipt write | | 179–316 ms |

In one recorded take the cloud call timed out after 20 s and the same request was answered on the phone.

## Challenges
- **Grounding.** A free-form HS guess is not good enough for customs. Retrieval plus the reject rule replaced it.
- **Export, not import.** The first version put a U.S. 10-digit import line and a U.S. duty rate on an export form. The declaration now carries the international HS-6 and no U.S. duty.
- **Privacy.** The label is the one thing with a customer's name and address on it, so it is the one thing that never leaves the phone.

## What's next
Carrier label printing, destination duty estimates, and Android with Gemini Nano.

## Built with
swift, swiftui, firebase-ai-logic, gemini, foundation-models, app-check, firestore, firebase-auth
