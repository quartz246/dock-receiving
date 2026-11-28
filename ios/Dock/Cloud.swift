import Foundation
import UIKit
import FirebaseCore
import FirebaseAppCheck
import FirebaseAuth
import FirebaseFirestore
import FirebaseAILogic

/// Firebase wiring. Without GoogleService-Info.plist the app runs device-only (Apple's on-device model),
/// so it still works on the dock with no network.
enum Cloud {
    nonisolated(unsafe) static private(set) var enabled = false
    static let modelName = "gemini-3.1-flash-lite"  // own 500/day free quota; measured 1.8-3.9 s on the real shift photos, same answers as 3.5-flash-lite (3.5's 500/day ran out Nov 27)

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
            await Inventory.shared.listen()
        }
        // Warm-up once per launch: one tiny generateContent on the inspect model (TLS, App Check token, model routing),
        // so the first parcel is not the cold call; and the HTS RAG index is built off the main thread.
        Task.detached(priority: .utility) { _ = HtsRag.shared }
        Task {
            try? await Task.sleep(for: .seconds(1))
            await Engine.warmUp()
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
    /// A later cloud re-check updates the receipt's inspection fields; location and status stay until a person moves it.
    @MainActor static func updateReceipt(id: String, _ fields: [String: Any]) {
        guard enabled else { return }
        WarehouseLink.col("receipts").document(id).updateData(fields) { err in
            if let err { log.error("[Dock] receipt \(id, privacy: .public) re-check update failed: \(String(reflecting: err), privacy: .public)") }
            else { log.notice("[Dock] receipt \(id, privacy: .public) updated from the cloud re-check") }
        }
    }

    /// Document id = receipt id, so the barcode on the box opens the record.
    @MainActor static func saveReceipt(id: String, _ r: [String: Any]) {
        guard enabled else { return }
        var doc = r
        doc["createdAt"] = FieldValue.serverTimestamp()
        let t0 = Date()
        WarehouseLink.col("receipts").document(id).setData(doc) { err in
            let ms = Engine.ms(since: t0)
            if let err { log.error("[Dock] receipt \(id, privacy: .public) write failed: \(String(reflecting: err), privacy: .public)") }
            else { log.notice("[Dock] receipt \(id, privacy: .public) written in \(ms) ms") }
            let ok = err == nil
            // Shown only when the server acknowledged the write (offline writes confirm when the dock has signal).
            Task { @MainActor in
                FirebaseEvents.shared.add(ok ? "Firestore · receipts/\(id) saved · \(ms) ms" : "Firestore · receipt \(id) not saved yet", icon: "flame.fill", ok: ok)
            }
        }
    }
}

// MARK: - Firebase activity feed (what the cloud just did, on screen for a few seconds)

@MainActor
@Observable
final class FirebaseEvents {
    static let shared = FirebaseEvents()
    struct Event: Identifiable, Hashable {
        let id = UUID()
        let text: String
        let icon: String
        let ok: Bool
        let at: Date
    }
    private(set) var recent: [Event] = []
    func add(_ text: String, icon: String, ok: Bool = true) {
        recent.append(Event(text: text, icon: icon, ok: ok, at: Date()))
        if recent.count > 4 { recent.removeFirst(recent.count - 4) }
    }
}

// MARK: - Live inventory

/// What is in the building right now: receipts whose status is still in the warehouse.
/// With Firebase: a Firestore snapshot listener (includes this phone's pending offline writes).
/// Without Firebase: this phone's own receipts, kept in UserDefaults.
@MainActor
@Observable
final class Inventory {
    static let shared = Inventory()
    static let inStatuses = ["stored", "hold", "damage", "dg"]

    private(set) var items: [String: Warehouse.Stock] = [:]   // keyed by receipt id
    private(set) var live = false
    private(set) var lastError: String?
    @ObservationIgnored private var listener: ListenerRegistration?
    @ObservationIgnored private let key = "dock.inventory.v1"

    var stock: [Warehouse.Stock] { Array(items.values) }
    func count(_ z: Zone) -> Int { items.values.filter { $0.zone == z.rawValue }.count }
    /// Parcels per map cell ("A-03" for a shelf bay, "FL-07" for a floor spot).
    var perCell: [String: Int] {
        var m: [String: Int] = [:]
        for s in items.values where !s.code.isEmpty { m[Warehouse.cell(s.code), default: 0] += 1 }
        return m
    }

    init() {
        if let d = UserDefaults.standard.data(forKey: key), let m = try? JSONDecoder().decode([String: Warehouse.Stock].self, from: d) { items = m }
    }

    /// The device moved to another warehouse: forget the old stock and listen to the new one.
    func relisten() {
        listener?.remove(); listener = nil
        items = [:]; live = false; persist()
        listen()
    }

    func listen() {
        guard Cloud.enabled, listener == nil else { return }
        let t0 = Date()
        listener = WarehouseLink.col("receipts")
            .whereField("status", in: Self.inStatuses)
            .addSnapshotListener { [weak self] snap, err in
                guard let snap else {
                    let msg = err.map { String(reflecting: $0) } ?? "no snapshot"
                    log.error("[Dock] inventory listen failed: \(msg, privacy: .public)")
                    Task { @MainActor in self?.lastError = "Live inventory unavailable" }
                    return
                }
                var m: [String: Warehouse.Stock] = [:]
                for d in snap.documents {
                    let x = d.data()
                    let loc = x["location"] as? [String: Any]
                    m[d.documentID] = Warehouse.Stock(suite: x["suite"] as? String ?? "", zone: loc?["zone"] as? String ?? "",
                                                      code: loc?["code"] as? String ?? "", condition: x["condition"] as? String ?? "",
                                                      goods: (x["customs_description"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? x["contents"] as? String,
                                                      status: x["status"] as? String, destinationVerdict: x["destination_verdict"] as? String,
                                                      weightLb: (x["weight_lb"] as? NSNumber)?.doubleValue, at: x["at"] as? String,
                                                      destination: x["destination"] as? String)
                }
                let n = m.count, pending = snap.metadata.hasPendingWrites
                log.notice("[Dock] inventory snapshot n=\(n) pending=\(pending) listening \(Engine.ms(since: t0) / 1000) s, fromCache=\(snap.metadata.isFromCache)")
                Task { @MainActor in
                    guard let self else { return }
                    self.items = m; self.live = true; self.lastError = nil; self.persist()
                }
            }
    }

    /// Outbound: mark these receipts shipped (batch update, same fields as the web), and drop them from the building.
    func markShipped(_ rids: [String], suite: String) {
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; iso.timeZone = TimeZone(identifier: "UTC")
        let at = iso.string(from: Date())
        let shipment = "S-\(suite)-\(at.prefix(10))"
        for r in rids { items[r] = nil }
        persist()
        guard Cloud.enabled else { return }
        let col = WarehouseLink.col("receipts")
        let b = Firestore.firestore().batch()
        for r in rids { b.updateData(["status": "shipped", "shipped_at": at, "shipment": shipment], forDocument: col.document(r)) }
        let t0 = Date(), n = rids.count
        b.commit { err in
            if let err { log.error("[Dock] ship \(shipment, privacy: .public) batch failed: \(String(reflecting: err), privacy: .public)") }
            else { log.notice("[Dock] ship \(shipment, privacy: .public) \(n) receipts shipped in \(Engine.ms(since: t0)) ms") }
        }
    }

    /// Optimistic add; the snapshot listener confirms it.
    func add(id: String, _ s: Warehouse.Stock) { items[id] = s; persist() }

    private func persist() {
        if let d = try? JSONEncoder().encode(items) { UserDefaults.standard.set(d, forKey: key) }
    }
}

// MARK: - Received today (this phone)

/// This phone's receiving log. No recipient name or street: suite only.
struct ReceiptLog: Codable, Identifiable, Hashable, Sendable {
    let id: String          // receipt id
    let suite: String
    let carrier: String
    let trackingTail: String
    let zone: String
    let code: String
    let condition: String
    let labelSource: String
    let packageSource: String
    let labelMs: Int?
    let at: Date
}

@MainActor
@Observable
final class ReceivedLog {
    static let shared = ReceivedLog()
    private(set) var all: [ReceiptLog] = []
    @ObservationIgnored private let key = "dock.received.v1"
    init() {
        if let d = UserDefaults.standard.data(forKey: key), let a = try? JSONDecoder().decode([ReceiptLog].self, from: d) { all = a }
    }
    var today: [ReceiptLog] { all.filter { Calendar.current.isDateInToday($0.at) }.sorted { $0.at > $1.at } }
    func add(_ r: ReceiptLog) {
        all.append(r)
        // Keep two weeks on the phone; the full history lives in Firestore.
        let cutoff = Date().addingTimeInterval(-14 * 86_400)
        all.removeAll { $0.at < cutoff }
        if let d = try? JSONEncoder().encode(all) { UserDefaults.standard.set(d, forKey: key) }
    }
}

// MARK: - Parcel photos (Firestore photos/{rid}: 320x240 JPEG thumbnails, same as the web)

@MainActor
@Observable
final class Photos {
    static let shared = Photos()
    struct Entry { let image: UIImage; let demo: Bool; let credit: String? }
    private(set) var cache: [String: Entry] = [:]
    /// Receipts that have no photo document (or the read failed): no placeholder for these.
    private(set) var missing: Set<String> = []
    @ObservationIgnored private var requested: Set<String> = []

    /// Fire-and-forget at put-away: encode off the main actor, then create photos/{rid} (rules: create only, jpg < 90,000 chars).
    func save(rid: String, photo: UIImage, at: String) {
        guard let cg = photo.uprightCG(maxSide: 960) else { return }
        Task {
            let t0 = Date()
            guard let b64 = await Task.detached(priority: .utility, operation: { await Self.encode(cg) }).value else { log.error("[Dock] photo \(rid, privacy: .public) encode failed"); return }
            if let d = Data(base64Encoded: b64), let img = UIImage(data: d) { cache[rid] = Entry(image: img, demo: false, credit: nil) }
            guard Cloud.enabled else { return }
            WarehouseLink.col("photos").document(rid).setData(["rid": rid, "jpg": b64, "at": at]) { err in
                let ms = Engine.ms(since: t0), kb = b64.count / 1024
                if let err { log.error("[Dock] photo \(rid, privacy: .public) write failed: \(String(reflecting: err), privacy: .public)") }
                else { log.notice("[Dock] photo \(rid, privacy: .public) saved \(kb) KB in \(ms) ms") }
                let ok = err == nil
                Task { @MainActor in
                    FirebaseEvents.shared.add(ok ? "Firestore · photos/\(rid) \(kb) KB saved · \(ms) ms" : "Firestore · photo \(rid) not saved yet", icon: "photo.fill", ok: ok)
                }
            }
        }
    }

    /// 320x240 aspect-fill JPEG, quality 0.6 (lower if it would break the 90,000-char rule), base64.
    nonisolated static func encode(_ cg: CGImage) async -> String? {
        let size = CGSize(width: 320, height: 240)
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1; fmt.opaque = true
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        guard w > 0, h > 0 else { return nil }
        let s = max(size.width / w, size.height / h)
        let rect = CGRect(x: (size.width - w * s) / 2, y: (size.height - h * s) / 2, width: w * s, height: h * s)
        let img = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in UIImage(cgImage: cg).draw(in: rect) }
        for q in [0.6, 0.45, 0.3] as [CGFloat] {
            if let d = img.jpegData(compressionQuality: q) {
                let b = d.base64EncodedString()
                if b.count < 90_000 { return b }
            }
        }
        return nil
    }

    /// One getDocument per receipt id, cached in memory for the session.
    func load(_ rid: String) {
        guard Cloud.enabled, cache[rid] == nil, !requested.contains(rid) else { return }
        requested.insert(rid)
        WarehouseLink.col("photos").document(rid).getDocument { [weak self] snap, err in
            let x = snap?.data()
            let jpg = x?["jpg"] as? String, demo = x?["demo"] as? Bool ?? false, credit = x?["credit"] as? String
            if let err { log.error("[Dock] photo \(rid, privacy: .public) read failed: \(String(reflecting: err), privacy: .public)") }
            Task { @MainActor in
                guard let self else { return }
                guard let jpg, let d = Data(base64Encoded: jpg), let img = UIImage(data: d) else { self.missing.insert(rid); return }
                self.cache[rid] = Entry(image: img, demo: demo, credit: credit)
            }
        }
    }
}

// MARK: - Receipt detail (receipts/{rid}, read on open)

struct ReceiptInfo: Sendable {
    var rid, suite, carrier, tracking: String
    var weightLb: Double?
    var condition, damageNotes, contents, customs: String
    var quantity: Int
    var sizeClass, lithium, hs6, hts10, destination, verdict: String
    var labels: [String]
    var zone, code, status: String
    var at: String?

    init(rid: String, suite: String, carrier: String, tracking: String, weightLb: Double?, condition: String, damageNotes: String,
         contents: String, customs: String, quantity: Int, sizeClass: String, lithium: String, hs6: String, hts10: String,
         destination: String, verdict: String, labels: [String], zone: String, code: String, status: String, at: String?) {
        self.rid = rid; self.suite = suite; self.carrier = carrier; self.tracking = tracking; self.weightLb = weightLb
        self.condition = condition; self.damageNotes = damageNotes; self.contents = contents; self.customs = customs
        self.quantity = quantity; self.sizeClass = sizeClass; self.lithium = lithium; self.hs6 = hs6; self.hts10 = hts10
        self.destination = destination; self.verdict = verdict; self.labels = labels; self.zone = zone; self.code = code
        self.status = status; self.at = at
    }

    /// Only the fields shown on the detail sheet; recipient name and street are never stored, so never read.
    init(rid: String, _ x: [String: Any]) {
        func s(_ k: String) -> String { x[k] as? String ?? "" }
        let loc = x["location"] as? [String: Any]
        self.init(rid: rid, suite: s("suite"), carrier: s("carrier"), tracking: s("tracking"),
                  weightLb: (x["weight_lb"] as? NSNumber)?.doubleValue, condition: s("condition"),
                  damageNotes: [s("damage_notes"), s("damage_note_worker")].filter { !$0.isEmpty }.joined(separator: " · "),
                  contents: s("contents"), customs: s("customs_description"), quantity: (x["quantity"] as? NSNumber)?.intValue ?? 0,
                  sizeClass: s("size_class"), lithium: s("lithium"), hs6: s("hs6"), hts10: s("hts10"), destination: s("destination"),
                  verdict: s("destination_verdict"), labels: x["labels"] as? [String] ?? [], zone: loc?["zone"] as? String ?? "",
                  code: loc?["code"] as? String ?? "", status: s("status"), at: x["at"] as? String)
    }

    @MainActor static func fetch(_ rid: String) async -> ReceiptInfo? {
        guard Cloud.enabled else { return nil }
        let t0 = Date()
        return await withCheckedContinuation { (c: CheckedContinuation<ReceiptInfo?, Never>) in
            WarehouseLink.col("receipts").document(rid).getDocument { snap, err in
                let info = snap?.data().map { ReceiptInfo(rid: rid, $0) }
                if let err { log.error("[Dock] receipt \(rid, privacy: .public) read failed: \(String(reflecting: err), privacy: .public)") }
                else { log.notice("[Dock] receipt \(rid, privacy: .public) read in \(Engine.ms(since: t0)) ms found=\(info != nil)") }
                c.resume(returning: info)
            }
        }
    }
}
