import Foundation
import FoundationModels
import FirebaseCore
import FirebaseAuth
import FirebaseAppCheck
import FirebaseFirestore
import FirebaseAILogic
// Firebase self-check: every Firebase product this app uses, called for real on this device, with the time it took.
// A line says PASS only after the call came back. Launch with DOCK_DEMO_FIREBASE_CHECK=1; grep "[FirebaseCheck]".
@Generable
struct CheckWord {
    @Guide(description: "The single word ok")
    var word: String
}

struct TimedOut: Error {}
@MainActor final class Once { private var done = false; func take() -> Bool { if done { return false }; done = true; return true } }
/// Runs `f`, or throws TimedOut after `seconds`. A call that never returns (and ignores cancellation) is left behind,
/// so it cannot hold up the rest of the check.
@MainActor
func limit<T: Sendable>(_ seconds: Double, _ f: @escaping @MainActor () async throws -> T) async throws -> T {
    let once = Once()
    return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
        Task { @MainActor in
            do { let v = try await f(); if once.take() { cont.resume(returning: v) } }
            catch { if once.take() { cont.resume(throwing: error) } }
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            if once.take() { cont.resume(throwing: TimedOut()) }
        }
    }
}

enum FirebaseCheck {
    @MainActor static var stage = ""
    @MainActor static var rows: [(name: String, ok: Bool, detail: String, ms: Int)] = []

    @MainActor
    static func run() async {
        guard ProcessInfo.processInfo.environment["DOCK_DEMO_FIREBASE_CHECK"] == "1" else { return }
        rows = []
        struct Problem: LocalizedError { let text: String; var errorDescription: String? { text } }
        func step(_ name: String, _ f: @escaping @MainActor () async throws -> String) async {
            let t0 = Date()
            var ok = true, detail = ""
            do { detail = try await limit(20, f) }
            catch is TimedOut { ok = false; detail = "timed out after 20 s" + (stage.isEmpty ? "" : " at stage: \(stage)") }
            catch { ok = false; detail = "\((error as NSError).domain) \((error as NSError).code): \(error.localizedDescription)" + (stage.isEmpty ? "" : " (stage: \(stage))") }
            stage = ""
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            rows.append((name, ok, detail, ms))
            log.notice("[FirebaseCheck] \(ok ? "PASS" : "FAIL", privacy: .public) \(name, privacy: .public) · \(String(detail.prefix(160)), privacy: .public) · \(ms) ms")
        }
        guard FirebaseApp.app() != nil else { log.error("[FirebaseCheck] FAIL no Firebase project in this build"); return }
        for _ in 0..<40 where Auth.auth().currentUser == nil { try? await Task.sleep(for: .seconds(0.25)) }
        await step("Authentication (anonymous)") {
            let u = try await { if let u = Auth.auth().currentUser { return u }; return try await Auth.auth().signInAnonymously().user }()
            return "signed in, anonymous=\(u.isAnonymous)"
        }
        await step("Cloud Firestore (write, read back from the server, delete)") {
            let ref = Firestore.firestore().collection("warehouses").document(WarehouseLink.newCode()).collection("meta").document("check")
            let stamp = Int(Date().timeIntervalSince1970)
            stage = "write sent, waiting for the server to confirm"
            try await ref.setData(["v": 1, "check": stamp])
            stage = "write confirmed, reading back from the server"
            let back = try await ref.getDocument(source: .server)
            stage = "read back, deleting"
            try await ref.delete()
            guard back.data()?["check"] as? Int == stamp else { throw Problem(text: "read back a different value") }
            return "round trip ok"
        }
        await step("App Check") {
            let t = try await AppCheck.appCheck().token(forcingRefresh: false)
            return "token received (\(t.token.count) characters)"
        }
        await step("Firebase AI Logic · Gemini in the cloud") {
            let w = try await LanguageModelSession(model: Cloud.gemini, instructions: "You answer with one word.").respond(to: "Reply with the single word: ok", generating: CheckWord.self).content
            return "\"\(w.word)\" from \(Cloud.modelName)"
        }
        await step("Firebase AI Logic · on-device model (same session API)") {
            guard SystemLanguageModel.default.isAvailable else { throw Problem(text: "no on-device model on this device") }
            let w = try await LanguageModelSession(model: SystemLanguageModel.default, instructions: "You answer with one word.").respond(to: "Reply with the single word: ok", generating: CheckWord.self).content
            return "\"\(w.word)\" on this device"
        }
        let pass = rows.filter(\.ok).count
        log.notice("[FirebaseCheck] done \(pass)/\(rows.count) pass")
    }
}
