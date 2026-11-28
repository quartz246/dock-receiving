# FireDock for Android

The industrial flow of the iPhone app (`../ios/Dock/Station.swift`), in Kotlin and Compose.

- **Receiving, on the device only.** Frame 1 is the label: read by the text reader that ships inside the app (ML Kit, no network), matched to the customer file. Frame 2 is the contents: saved, not analysed. The location comes from the safety limits in code (Gemini Nano picks inside them on phones that have it), and the free cell from the live inventory. The receipt goes to Firestore; with no connection it waits on the device and syncs later.
- **Shipment prep, in the cloud.** Gemini through Firebase AI Logic looks at each contents photo: description, quantity, HS code, packing. The app checks the HS code against the official 6-digit list, lays out the commercial invoice, packing list and customs declaration, and prints them with Android's print service (a printer on the warehouse network) or queues them in Firestore for the print station, without the consignee's name.
- **Settings.** Warehouse code (no login, same scheme as the iPhone app), printer, station name.

## State (Nov 28 2026)

- Builds; 4 rule tests and 4 screen renderings pass on the JVM (`docs/screenshots/`).
- **Not run on a phone.** The label reader, the camera, printing and the Gemini call have not been exercised: this box has no emulator access.
- **No Firebase yet.** The Firebase project has no Android app registered, so there is no `app/google-services.json` and the build is on-premise only (receiving works; stock is per session; shipment prep says so). To connect: register `com.viabox.dock` in the project, put `google-services.json` in `app/`, add the App Check debug token from logcat in the console.
- Differences from the iPhone app: no tariff-ruling retrieval (the HS code is Gemini's pick checked against the official list); no QR scan for the warehouse code (typed); the full contents photo stays on the device that received the parcel.

## Build

    JAVA_HOME=<jdk 21> ANDROID_HOME=<sdk> ./gradlew :app:assembleDebug :app:testDebugUnitTest

Hands-free run: `adb shell am start -n com.viabox.dock/.MainActivity --es DOCK_DEMO_SHIFT_AUTO 1 --es DOCK_DEMO_OUTBOUND 1`
