import SwiftUI
import CoreImage.CIFilterBuiltins
import FirebaseFirestore
import VisionKit

// Warehouse code: how a second device joins the same warehouse with no login.
//
// There is no account. Every device is an anonymous Firebase user. A warehouse is a place in Firestore whose name is
// a long random code (26 characters, 130 bits): `warehouses/<code>/receipts`, `/photos`, `/meta`. Whoever holds the
// code can read and write that warehouse; nobody can list warehouses, so a code cannot be found, only given.
// One device shows the code (QR and text) in Settings; another scans or types it and is in the same warehouse:
// same stock, same receipts, same print-station queue. Works on the Spark plan: no Functions, no custom tokens.
//
// A device with no code is on the shared demo warehouse (the top-level collections), as before.
// Joining SWITCHES the device to the other warehouse; it does not merge. What the device stored before stays where
// it was. Joining, replacing the code and starting a warehouse need a connection once; after that the Firestore cache
// works offline as it always did. The station name and the printer stay per device.

@MainActor
@Observable
final class WarehouseLink {
    static let shared = WarehouseLink()
    nonisolated static let key = "warehouse.code"
    nonisolated static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    private(set) var code: String? = UserDefaults.standard.string(forKey: WarehouseLink.key)
    var busy = false
    var note: String?
    var error: String?
    /// Demo flag: show the code card in Settings.
    var showCode = false

    /// The collection for this device's warehouse. Safe from any thread (reads UserDefaults).
    nonisolated static func col(_ name: String) -> CollectionReference {
        let db = Firestore.firestore()
        if let c = UserDefaults.standard.string(forKey: key), valid(c) { return db.collection("warehouses").document(c).collection(name) }
        return db.collection(name)
    }
    nonisolated static func valid(_ c: String) -> Bool { c.count == 26 && c.allSatisfy { alphabet.contains($0) } }
    /// What a person typed or a QR held -> the code (spaces and dashes out, look-alike letters mapped).
    nonisolated static func clean(_ raw: String) -> String {
        var s = raw.uppercased()
        if let r = s.range(of: "FIREDOCK:") { s = String(s[r.upperBound...]) }
        return String(s.compactMap { ch -> Character? in
            switch ch { case "O": "0"; case "I", "L": "1"; case "U": "V"; default: alphabet.contains(ch) ? ch : nil }
        })
    }
    /// 26 characters as XXXXX-XXXXX-… for reading aloud or typing.
    static func grouped(_ c: String) -> String {
        stride(from: 0, to: c.count, by: 5).map { i in String(Array(c)[i..<min(i + 5, c.count)]) }.joined(separator: "-")
    }
    /// First 4 characters, for logs. Never the whole code.
    var prefix: String { code.map { String($0.prefix(4)) + "…" } ?? "demo" }
    var qrText: String? { code.map { "FIREDOCK:" + $0 } }

    static func newCode() -> String {
        var g = SystemRandomNumberGenerator()
        return String((0..<26).map { _ in alphabet[Int(UInt8.random(in: 0...255, using: &g) & 31)] })
    }

    private func use(_ c: String?) {
        code = c
        if let c { UserDefaults.standard.set(c, forKey: Self.key) } else { UserDefaults.standard.removeObject(forKey: Self.key) }
        Inventory.shared.relisten()
    }
    private func begin() -> Bool {
        guard Cloud.enabled else { error = "Firebase is not configured in this build."; return false }
        busy = true; error = nil; note = nil
        return true
    }
    private static func iso() -> String { ISO8601DateFormatter().string(from: Date()) }

    /// Start a new, empty warehouse on this device and show its code.
    func create() async {
        guard begin() else { return }
        defer { busy = false }
        let c = Self.newCode()
        do {
            try await Firestore.firestore().collection("warehouses").document(c).collection("meta").document("info").setData(["v": 1, "created": Self.iso()])
            let before = prefix
            use(c)
            note = "This device started a new warehouse. Show the code to add another device."
            log.notice("[Dock] warehouse created before=\(before, privacy: .public) after=\(self.prefix, privacy: .public) code_length=\(c.count)")
        } catch {
            self.error = "Could not start a warehouse: a connection is needed once. (\((error as NSError).code))"
            log.error("[Dock] warehouse create failed: \(String(reflecting: error), privacy: .public)")
        }
    }

    /// Join the warehouse this code names. Checked on the server, so a mistyped code is refused.
    @discardableResult
    func join(_ raw: String) async -> Bool {
        let c = Self.clean(raw)
        guard Self.valid(c) else { error = "A warehouse code has 26 letters and digits. This one has \(c.count)."; return false }
        guard begin() else { return false }
        defer { busy = false }
        do {
            let snap = try await Firestore.firestore().collection("warehouses").document(c).collection("meta").document("info").getDocument(source: .server)
            guard snap.exists else { error = "No warehouse has this code. It may have been replaced."; log.error("[Dock] warehouse join refused: no such warehouse"); return false }
            let before = prefix, n = Inventory.shared.stock.count
            use(c)
            note = "This device is now in that warehouse."
            log.notice("[Dock] warehouse joined before=\(before, privacy: .public) stock_before=\(n) after=\(self.prefix, privacy: .public)")
            return true
        } catch {
            self.error = "Could not join: a connection is needed once. (\((error as NSError).code))"
            log.error("[Dock] warehouse join failed: \(String(reflecting: error), privacy: .public)")
            return false
        }
    }

    /// Back to the shared demo warehouse. The warehouse itself is not touched.
    func leave() {
        let before = prefix
        use(nil); note = "This device left the warehouse."; error = nil
        log.notice("[Dock] warehouse left before=\(before, privacy: .public) after=demo")
    }

    /// Replace the code: everything moves to a new code and the old one stops working. Other devices must join again.
    func rotate() async {
        guard let old = code, begin() else { return }
        defer { busy = false }
        let db = Firestore.firestore(), new = Self.newCode()
        let from = db.collection("warehouses").document(old), to = db.collection("warehouses").document(new)
        do {
            var moved = 0
            for name in ["meta", "receipts", "photos"] {
                let docs = try await from.collection(name).getDocuments(source: .server).documents
                for chunk in stride(from: 0, to: docs.count, by: 200).map({ Array(docs[$0..<min($0 + 200, docs.count)]) }) {
                    let b = db.batch()
                    for d in chunk { b.setData(d.data(), forDocument: to.collection(name).document(d.documentID)); b.deleteDocument(d.reference) }
                    try await b.commit()
                    moved += chunk.count
                }
            }
            try await to.collection("meta").document("info").setData(["v": 1, "replaced": Self.iso()], merge: true)
            let before = prefix
            use(new)
            note = "The code was replaced. The old code no longer works: other devices join again with the new one."
            log.notice("[Dock] warehouse code replaced before=\(before, privacy: .public) after=\(self.prefix, privacy: .public) documents_moved=\(moved)")
        } catch {
            self.error = "Could not replace the code: a connection is needed. Nothing was changed on this device. (\((error as NSError).code))"
            log.error("[Dock] warehouse rotate failed: \(String(reflecting: error), privacy: .public)")
        }
    }

    static func qr(_ text: String) -> UIImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8); f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)), let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Camera that reads the QR code another device shows.
struct CodeScanner: UIViewControllerRepresentable {
    let found: (String) -> Void
    static var supported: Bool { DataScannerViewController.isSupported && DataScannerViewController.isAvailable }
    func makeCoordinator() -> Coordinator { Coordinator(found) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let v = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        v.delegate = context.coordinator
        try? v.startScanning()
        return v
    }
    func updateUIViewController(_ v: DataScannerViewController, context: Context) {}
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        var done = false
        init(_ f: @escaping (String) -> Void) { found = f }
        func dataScanner(_ s: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for i in items { if case .barcode(let b) = i, let t = b.payloadStringValue, !done { done = true; s.stopScanning(); found(t) } }
        }
    }
}

/// The Settings section.
struct WarehouseSection: View {
    @State private var link = WarehouseLink.shared
    @State private var typed = ""
    @State private var show = false
    @State private var scanning = false
    @State private var confirmRotate = false

    var body: some View {
        Section {
            if let code = link.code {
                LabeledContent("This device", value: "in a warehouse with a code")
                Button(show || link.showCode ? "Hide the code" : "Add a device to this warehouse") { show.toggle(); link.showCode = false }
                if show || link.showCode {
                    VStack(spacing: 10) {
                        if let t = link.qrText, let img = WarehouseLink.qr(t) {
                            Image(uiImage: img).interpolation(.none).resizable().scaledToFit().frame(width: 200, height: 200)
                                .padding(8).background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                        }
                        Text(WarehouseLink.grouped(code)).font(.system(.footnote, design: .monospaced)).multilineTextAlignment(.center).textSelection(.enabled)
                        Text("On the other device: Settings, Join a warehouse, then scan this or type it. Anyone with this code is in the warehouse, so show it only to your own devices.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity)
                }
                Button("Replace the code") { confirmRotate = true }.disabled(link.busy)
                Button("Leave this warehouse", role: .destructive) { link.leave(); show = false }.disabled(link.busy)
            } else {
                LabeledContent("This device", value: "demo warehouse")
                Button { Task { await link.create(); show = link.code != nil } } label: { Label("Start a warehouse and get a code", systemImage: "qrcode") }.disabled(link.busy)
                if CodeScanner.supported { Button { scanning = true } label: { Label("Join a warehouse: scan the code", systemImage: "qrcode.viewfinder") }.disabled(link.busy) }
                TextField("or type the code", text: $typed).textInputAutocapitalization(.characters).autocorrectionDisabled().font(.system(.body, design: .monospaced))
                Button("Join with this code") { Task { if await link.join(typed) { typed = "" } } }.disabled(link.busy || WarehouseLink.clean(typed).count < 26)
            }
            if link.busy { ProgressView() }
            if let e = link.error { Text(e).font(.footnote).foregroundStyle(.orange) }
            if let n = link.note { Text(n).font(.footnote).foregroundStyle(.green) }
        } header: { Text("Warehouse") } footer: {
            Text("No login. A second device joins this warehouse with its code and sees the same stock, receipts and print queue. Joining needs a connection once. The station name and the printer stay with each device.")
        }
        .sheet(isPresented: $scanning) {
            CodeScanner { t in scanning = false; Task { await link.join(t) } }.ignoresSafeArea()
        }
        .confirmationDialog("Replace the code? Every other device has to join again with the new one.", isPresented: $confirmRotate, titleVisibility: .visible) {
            Button("Replace the code", role: .destructive) { Task { await link.rotate(); show = true } }
        }
    }
}
