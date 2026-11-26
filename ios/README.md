# Dock for iPhone

Needs: a Mac with **Xcode 27**, an iPhone 15 Pro or newer on **iOS 27** with Apple Intelligence on.

1. `git pull`, then open `ios/Dock.xcodeproj` in Xcode (packages resolve on first open, ~2 min).
2. Xcode → Settings → Accounts: add your Apple ID (free is fine).
3. Click the **Dock** target → Signing & Capabilities → Team: pick your Apple ID. If the bundle id is taken, change `com.viabox.dock` to anything unique.
4. Plug in the iPhone, pick it at the top, press ▶ Run. First time: on the phone, Settings → General → VPN & Device Management → trust your Apple ID, and turn on Developer Mode when asked.

Cloud features (package inspection, receipt log) turn on when `GoogleService-Info.plist` is added to `ios/Dock/`. Without it the label is read fully on the phone.
