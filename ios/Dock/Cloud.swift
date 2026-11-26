import Foundation
import FirebaseCore
import FirebaseAppCheck
import FirebaseAuth
import FirebaseFirestore
import FirebaseAILogic

/// Firebase wiring. Without GoogleService-Info.plist the app runs device-only (Apple's on-device model),
/// so it still works on the dock with no network.
enum Cloud {
    nonisolated(unsafe) static private(set) var enabled = false
    static let modelName = "gemini-3.5-flash-lite"  // measured ~2 s per parcel photo vs 6-180 s for gemini-4-hydrogen

    static func configure() {
        guard Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist") != nil else { return }
        // Firebase AI Logic requires App Check. Debug tokens are accepted for the hackathon build.
        AppCheck.setAppCheckProviderFactory(AppCheckDebugProviderFactory())
        FirebaseApp.configure()
        enabled = true
        Task {
            let t0 = Date()
            do { _ = try await Auth.auth().signInAnonymously(); log.notice("[Dock] anon auth ok in \(Engine.ms(since: t0)) ms") }
            catch { log.error("[Dock] anon auth failed: \(String(reflecting: error), privacy: .public)") }
        }
        Task {
            let t0 = Date()
            do { let t = try await AppCheck.appCheck().token(forcingRefresh: false); log.notice("[Dock] app check token ok in \(Engine.ms(since: t0)) ms, expires \(t.expirationDate, privacy: .public)") }
            catch { log.error("[Dock] app check token failed: \(String(reflecting: error), privacy: .public)") }
        }
    }

    static var ai: FirebaseAI { FirebaseAI.firebaseAI(backend: .googleAI()) }
    static var gemini: GeminiLanguageModel { ai.geminiLanguageModel(name: modelName) }

    /// Receipts never store the recipient's name or street: the suite identifies the customer.
    /// Fire-and-forget: Firestore's offline cache queues the write until the dock has signal.
    @MainActor static func saveReceipt(_ r: [String: Any]) {
        guard enabled else { return }
        var doc = r
        doc["createdAt"] = FieldValue.serverTimestamp()
        _ = Firestore.firestore().collection("receipts").addDocument(data: doc)
    }
}
