# FireDock

**On-premise AI checks every box. A cloud back office does the paperwork. Powered by Firebase hybrid AI.**

FireDock runs the receiving table and the shipping desk of a small parcel warehouse from a phone. The AI on the device
reads each label and looks at each box as it arrives; Gemini in the cloud prepares the shipping paperwork in the
background, so it is ready before the shipment is picked.

Built for #BuildHybridAI. The full write-up with measurements is in [SUBMISSION.md](SUBMISSION.md); the demo video is
in [`video/`](video/).

## Why it matters

A small freight forwarder, a pack-and-ship store or a mailbox shop has a few people and no back office. Every parcel
raises two kinds of work. Right now: whose is it, is it damaged, does it carry a lithium battery, where does it go.
Later: what is inside, what is its HS code, how must it be packed, which filings does the shipment need. The first has
to be fast and private, because a label carries a customer's name and address. The second needs a strong model, and
nobody should wait for it at the counter.

## What it does

- **Receiving, on the device.** The label is read on the phone: customer, carrier, tracking, weight. The on-device
  model also looks at the box and sorts it: damaged goes to the cage, lithium to the dangerous-goods area.
- **Storing and picking.** Each parcel gets a shelf; stock is shared across devices through Firestore.
- **Shipment prep, in the cloud.** Gemini builds a checklist for the shipment from its contents, destination and
  customs rules: fragile packing, lithium marks, HS codes, filings.
- **Paperwork.** A dangerous-goods sheet for lithium shipments, and the export filing prepared when the value rule in
  the code says one is needed.
- **No login.** Devices join a warehouse with a code.

## Firebase AI Logic at runtime (hybrid)

Every AI step is a typed call through the Firebase AI Logic SDK: the on-device model at the receiving table, Gemini for
the paperwork.

| Platform | Where it is imported and called |
|---|---|
| iPhone (Swift) | `ios/Dock/Cloud.swift` (model setup), `ios/Dock/Engine.swift` (on-device and cloud calls, retries), `ios/Dock/Station.swift` (parcel look, checklist, dangerous-goods sheet, export filing), `ios/Dock/FilingAgent.swift`, `ios/Dock/FirebaseCheck.swift` (self-test) |
| Android (Kotlin) | `android/app/src/main/java/com/viabox/dock/Station.kt`, `FirebaseCheck.kt` |
| Web | `app/src/ai.js`, `app/src/paperwork.js`, `app/src/firebase.js`, `app/src/fbcheck.js` |

Also used: Firebase Authentication (anonymous), Cloud Firestore, App Check, Hosting.

## Build and run

You need your own Firebase project with Firebase AI Logic (Gemini Developer API), Anonymous Authentication, Firestore
and App Check enabled. The client config files are not in this repository.

### iPhone

Needs a Mac with Xcode 27 and an iPhone 15 Pro or newer on iOS 27 with Apple Intelligence on.

1. Open `ios/Dock.xcodeproj` (generated from `ios/project.yml` with XcodeGen; packages resolve on first open).
2. Select the Dock target, set your signing team, and change the bundle id to your own.
3. Download your app's `GoogleService-Info.plist` from the Firebase console into `ios/Dock/`. Without it the label is
   still read on the phone, and the cloud steps are off.
4. Run on the phone. On first run Xcode's console prints an App Check debug token; register it in the Firebase console
   under App Check → Apps → Manage debug tokens.

Details: [ios/README.md](ios/README.md).

### Android

Needs JDK 21 and the Android SDK.

```sh
# put your app's google-services.json in android/app/
cd android
./gradlew :app:assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

Settings → "Run the Firebase check" tests sign-in, Firestore, App Check and both AI paths on the phone. Details:
[android/README.md](android/README.md).

### Web app

The same warehouse in a browser. The front page (`app/index.html`) shows the video and opens a warehouse: the sample
one, a new one of your own, or one joined with a code from a phone. Then receiving (`app/receiving.html`), paperwork
and stock (`app/office.html`) and the print station (`app/print.html`). The web app does not speak or listen. Firebase AI Logic is called from `app/src/ai.js` (label on the device with Chrome's built-in
model, parcel check with Gemini) and `app/src/paperwork.js` (checklist, dangerous-goods sheet, export filing).

```sh
cd app
npm install
# app/.env.local:  VITE_FIREBASE_CONFIG={"apiKey":"…","projectId":"…","appId":"…"}   (your web app's config, never committed)
#                  VITE_RECAPTCHA_SITE_KEY=…   (App Check, reCAPTCHA Enterprise key for your domain)
npm run dev        # or: npx vite build && firebase deploy --only hosting
```

Firestore rules and indexes are in `firestore.rules` and `firestore.indexes.json`.

## What was measured, and what was not

Measured numbers are in [SUBMISSION.md](SUBMISSION.md). The iPhone app is the one shown in the video.

- **Android** (moto g 5G 2022, Android 13, Nov 29): a full shift ran on the phone. Labels read on the device in
  0.2 to 0.8 s with no cloud call at receiving; a box with a UN3481 lithium mark was sent to dangerous goods from the
  text read on the box; shipment prep, the checklist (2.0 s), the dangerous-goods sheet (2.3 s) and the export filing
  (2.8 s) ran on Gemini through Firebase AI Logic. That phone has no on-device model, so visible damage is the
  worker's call there and the storage zone comes from the rules.
- **Web** (the hosted site in Chrome, Nov 29): a new warehouse was created from the front page and a sample parcel
  went through label, parcel check, tariff line and put-away; shipment prep, the checklist and the extra documents ran
  on Gemini with App Check on. The label is read on the device only in a Chrome that has the built-in model; in a
  browser without one it is read by Gemini and the page marks it "Cloud".
- The export filing is prepared, not submitted to any government system.

## Credits

Sample photos and data sources are listed in [CREDITS.md](CREDITS.md). The shipping labels in the demo are synthetic
and all names on them are fictional.

## License

Apache License 2.0, see [LICENSE](LICENSE).
