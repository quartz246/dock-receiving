import SwiftUI
import FoundationModels

@MainActor
@Observable
final class Dock {
    enum Step { case label, package }
    var step: Step = .label
    var photo: UIImage?
    var busy: String?
    var error: String?

    var label: LabelResult?
    var match: Rules.Match = .unknown
    var why: [String] = []
    var inspection: InspectResult?
    var hts: [HtsCandidate]?      // nil = not asked / unreachable
    var htsPick: HtsCandidate?
    var htsTried = false

    var customer: Rules.Customer? {
        switch match { case .match(let c), .corrected(let c, _), .nameMismatch(let c): c; case .unknown: nil }
    }
    var country: String { customer?.country ?? "unknown" }
    var shipLabels: [Rules.ShipLabel] {
        guard let i = inspection?.inspection else { return [] }
        return Rules.labels(weight: label?.read.weight ?? "", fragile: label?.read.fragile ?? false, inspection: i)
    }
    var queued: [CGImage] = []

    // live counters, kept across launches
    var nDevice = 0
    var nCloud = 0
    var nPII = 0
    var nRecv = 0
    var labelMs: [Int] = []
    private let ud = UserDefaults.standard

    init() { nDevice = ud.integer(forKey: "nDevice"); nCloud = ud.integer(forKey: "nCloud"); nPII = ud.integer(forKey: "nPII"); nRecv = ud.integer(forKey: "nRecv") }
    private func persist() { ud.set(nDevice, forKey: "nDevice"); ud.set(nCloud, forKey: "nCloud"); ud.set(nPII, forKey: "nPII"); ud.set(nRecv, forKey: "nRecv") }
    func bump(_ s: Source, label: Bool) {
        if s == .onDevice { nDevice += 1 } else { nCloud += 1 }
        if label && s == .cloud { nPII += 1 }
        persist()
    }

    /// Re-checked every few seconds: the model can finish downloading while the app is open.
    var deviceModel = Dock.modelStatus()
    func watchModel() async {
        while !Task.isCancelled {
            deviceModel = Dock.modelStatus()
            try? await Task.sleep(for: .seconds(3))
        }
    }
    nonisolated static func modelStatus() -> String {
        switch SystemLanguageModel.default.availability {
        case .available: "Apple on-device model ready"
        case .unavailable(.appleIntelligenceNotEnabled): "Turn on Apple Intelligence"
        case .unavailable(.modelNotReady): "On-device model downloading"
        case .unavailable(.deviceNotEligible): Cloud.enabled ? "No on-device model · cloud" : "No on-device model"
        default: "On-device model unavailable"
        }
    }

    func take(_ img: UIImage) {
        photo = img
        guard let cg = img.uprightCG() else { return }
        step == .label ? readLabel(cg) : inspect(cg)
    }

    func readLabel(_ cg: CGImage, forceCloud: Bool = false) {
        busy = forceCloud ? "Re-reading label in the cloud…" : "Reading label on this phone…"; error = nil
        Task {
            defer { busy = nil }
            do {
                var r = try await Engine.readLabel(cg, forceCloud: forceCloud)
                var read = r.read
                read.tracking = Rules.fixTracking(carrier: read.carrier, read.tracking)
                match = Rules.matchCustomer(Rules.customers, suite: read.suite, name: read.recipient)
                if case let .corrected(c, _) = match { read.suite = c.suite }
                r = LabelResult(read: read, ms: r.ms, source: r.source, ocr: r.ocr, barcodes: r.barcodes)
                label = r; labelMs.append(r.ms); bump(r.source, label: true)
                why = Rules.escalations(label: read, match: match, barcodes: r.barcodes)
                if why.isEmpty || !Cloud.enabled || r.source == .cloud { step = .package }
            } catch { self.error = error.localizedDescription }
        }
    }

    func inspect(_ cg: CGImage) {
        busy = "Inspecting in the cloud…"; error = nil
        Task {
            defer { busy = nil }
            do { let r = try await Engine.inspect(cg, country: country); inspection = r; bump(.cloud, label: false); await classify(r.inspection) }
            catch {
                let cloudErr = error.localizedDescription
                queued.append(cg)
                busy = "Cloud unavailable · checking on this phone…"
                if let r = try? await Engine.inspectOnDevice(cg, country: country) {
                    inspection = r; bump(.onDevice, label: false); await classify(r.inspection)
                    self.error = "Preliminary on-device check. Cloud check queued: \(cloudErr)"
                } else { self.error = "Package check queued: \(cloudErr)" }
            }
        }
    }

    /// HTS-10 from the Viabox classifier, cross-checked against Gemini's HS-6.
    func classify(_ i: Inspection) async {
        busy = "Looking up HTS code…"
        let q = i.customsDescription.isEmpty ? i.contents : i.customsDescription
        let r = await Hts.classify(q, hs6: i.hs6)
        hts = r?.lines; htsAgrees = r?.agrees ?? false; htsTried = true
        htsPick = r?.lines.first
    }
    var htsAgrees = false

    func receive() {
        let l = label?.read; let p = inspection?.inspection
        let rec: [String: Any] = [
            "suite": l?.suite ?? "", "carrier": l?.carrier ?? "", "tracking": l?.tracking ?? "", "weight": l?.weight ?? "",
            "sender": l?.sender ?? "", "label_source": label?.source.rawValue ?? "",
            "condition": p?.condition ?? "pending", "contents": p?.contents ?? "", "hs6": p?.hs6 ?? "",
            "handling": p?.handling ?? [], "restricted": p?.restricted ?? false, "platform": "ios",
            "customs_description": p?.customsDescription ?? "", "quantity": p?.quantity ?? 0, "lithium": p?.lithium ?? "",
            "hts10": htsPick?.hts_code ?? "", "hts_agrees_hs6": htsAgrees, "destination": country,
            "destination_verdict": p?.destinationVerdict ?? "", "labels": shipLabels.map(\.title),
        ]
        Cloud.saveReceipt(rec)
        nRecv += 1; persist()
        step = .label; photo = nil; label = nil; inspection = nil; hts = nil; htsPick = nil; htsTried = false; htsAgrees = false; why = []; match = .unknown; error = nil
    }
}

struct ContentView: View {
    @State private var dock = Dock()
    @State private var showCamera = false
    @State private var sample = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    steps
                    viewer
                    HStack {
                        Button { showCamera = true } label: {
                            Text(dock.step == .label ? "Snap label" : "Snap package").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                        }.buttonStyle(.borderedProminent).disabled(dock.busy != nil)
                        Button("Sample") { loadSample() }.buttonStyle(.bordered).disabled(dock.busy != nil)
                    }
                    if let e = dock.error { Text(e).font(.footnote).foregroundStyle(.orange) }
                    if let l = dock.label { labelCard(l) }
                    if let p = dock.inspection { packageCard(p); customsCard(p.inspection); labelsCard(p.inspection) }
                    if dock.label != nil && dock.step == .package {
                        Button { dock.receive() } label: { Text("Receive & next").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6) }
                            .buttonStyle(.borderedProminent).tint(.green)
                    }
                }.padding()
            }
            .safeAreaInset(edge: .bottom) { meters }
            .navigationTitle("Dock")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Text(dock.deviceModel).font(.caption2).foregroundStyle(.green) } }
            .task { await dock.watchModel() }
            .sheet(isPresented: $showCamera) { CameraPicker { dock.take($0) }.ignoresSafeArea() }
        }
    }

    var steps: some View {
        HStack {
            stepChip("1 · Label", active: dock.step == .label, done: dock.step == .package)
            stepChip("2 · Package", active: dock.step == .package, done: false)
        }
    }
    func stepChip(_ t: String, active: Bool, done: Bool) -> some View {
        Text(t).font(.subheadline.bold()).frame(maxWidth: .infinity).padding(10)
            .foregroundStyle(done ? .green : active ? .primary : .secondary)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(done ? .green : active ? .primary : .secondary.opacity(0.4)))
    }

    var viewer: some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 14).fill(.black).aspectRatio(4 / 3, contentMode: .fit)
            if let p = dock.photo { Image(uiImage: p).resizable().scaledToFill().frame(maxWidth: .infinity).aspectRatio(4 / 3, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 14)) }
            HStack {
                if dock.busy != nil { ProgressView().tint(.white) }
                Text(dock.busy ?? (dock.step == .label ? "Point at the shipping label" : "Show the whole parcel")).foregroundStyle(.white)
            }.padding(10).frame(maxWidth: .infinity).background(.black.opacity(0.55))
        }.clipShape(RoundedRectangle(cornerRadius: 14))
    }

    func badge(_ s: Source) -> some View {
        Text(s.rawValue).font(.caption2.bold()).padding(.horizontal, 8).padding(.vertical, 3)
            .background((s == .onDevice ? Color.green : Color.blue).opacity(0.2), in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(s == .onDevice ? .green : .blue)
    }

    func labelCard(_ l: LabelResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text("LABEL").font(.caption.bold()).foregroundStyle(.secondary); Spacer(); badge(l.source); Text(String(format: "%.1f s", Double(l.ms) / 1000)).font(.caption).foregroundStyle(.secondary) }
            Text(customerName(l)).font(.title.bold())
            Text(l.read.suite).font(.title3.monospaced()).foregroundStyle(.green)
            Text(matchText).font(.caption).foregroundStyle(matchColor)
            row("Carrier", l.read.carrier)
            row("Tracking", l.read.tracking + (l.barcodes.contains { Rules.norm($0).contains(Rules.norm(l.read.tracking)) } ? "  ✓ barcode" : ""))
            row("From", l.read.sender); row("Weight", l.read.weight); row("Fragile", l.read.fragile ? "YES" : "no")
            if !dock.why.isEmpty {
                Text("⚠ " + dock.why.joined(separator: " · ")).font(.footnote).foregroundStyle(.orange)
                if Cloud.enabled && l.source == .onDevice && dock.step == .label {
                    Text("Send the label photo to the cloud to re-read it? It contains the customer's name and address.").font(.footnote)
                    HStack {
                        Button("Re-read in cloud") { if let cg = dock.photo?.uprightCG() { dock.readLabel(cg, forceCloud: true) } }.buttonStyle(.borderedProminent)
                        Button("Fix by hand") { dock.step = .package }.buttonStyle(.bordered)
                    }
                }
            }
        }.padding().background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }

    func packageCard(_ r: InspectResult) -> some View {
        let p = r.inspection
        let hs = Rules.hsLookup(p.hs6)
        return VStack(alignment: .leading, spacing: 6) {
            HStack { Text("PACKAGE").font(.caption.bold()).foregroundStyle(.secondary); Spacer(); badge(r.source); Text(String(format: "%.1f s", Double(r.ms) / 1000)).font(.caption).foregroundStyle(.secondary) }
            Text(p.condition.replacingOccurrences(of: "_", with: " ").uppercased()).font(.title2.bold())
                .foregroundStyle(p.condition == "intact" ? .green : p.condition == "minor_damage" ? .orange : .red)
            row("Contents", p.contents)
            row("HS code", hs.map { "\($0.0) — \($0.1)" } ?? (p.hs6.isEmpty ? "—" : "\(p.hs6) ✗ not a valid HS-6 code"))
            if !p.damageNotes.isEmpty { row("Damage", p.damageNotes) }
            HStack {
                if p.restricted { chip("⚠ RESTRICTED FOR AIR", .red) }
                ForEach(Array(Set(p.handling + ((dock.label?.read.fragile ?? false) ? ["fragile"] : []))).sorted(), id: \.self) { chip($0.replacingOccurrences(of: "_", with: " ").uppercased(), .gray) }
                if p.photosNeeded { chip("PHOTOS TO CUSTOMER", .gray) }
            }
            Text("📦 " + p.packing).font(.footnote)
        }.padding().background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }

    func customsCard(_ p: Inspection) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text("CUSTOMS").font(.caption.bold()).foregroundStyle(.secondary); Spacer(); Text("→ \(dock.country)").font(.caption.bold()) }
            row("Goods", p.customsDescription); row("Qty", "\(p.quantity)")
            if p.customsDescription.lowercased() == "unknown" || p.contents.lowercased() == "unknown" {
                Text("⚠ Contents unknown: open and inspect, or ask the customer for the invoice before customs.").font(.footnote).foregroundStyle(.orange)
            }
            if let c = dock.hts, !c.isEmpty {
                ForEach(c, id: \.self) { h in
                    Button { dock.htsPick = h } label: {
                        HStack(alignment: .top) {
                            Image(systemName: dock.htsPick == h ? "checkmark.circle.fill" : "circle")
                            VStack(alignment: .leading) {
                                Text(h.hts_code).font(.callout.monospaced().bold())
                                Text(h.description + (h.duty_rate.map { " · duty \($0)" } ?? "")).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                            }
                        }
                    }.buttonStyle(.plain)
                }
                Text(dock.htsAgrees ? "✓ CBP rulings classifier agrees with Gemini HS-6" : "⚠ rulings classifier disagrees with Gemini: check the pick").font(.caption).foregroundStyle(dock.htsAgrees ? .green : .orange)
            } else if dock.htsTried {
                Text("HTS service unreachable: using Gemini HS-6 \(p.hs6)").font(.caption).foregroundStyle(.orange)
            }
            let v = p.destinationVerdict
            HStack { chip(v.uppercased() + " TO \(dock.country)", v == "allowed" ? .green : v == "restricted" ? .orange : .red) }
            if !p.destinationNote.isEmpty { Text(p.destinationNote).font(.footnote) }
        }.padding().background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }

    func labelsCard(_ p: Inspection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("LABELS TO APPLY").font(.caption.bold()).foregroundStyle(.secondary)
            ForEach(dock.shipLabels, id: \.self) { l in
                HStack {
                    Text(l.title).font(.caption.bold()).padding(6).frame(minWidth: 120, alignment: .leading)
                        .background(labelColor(l.color).opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                    Text(l.detail).font(.caption)
                }
            }
            if let img = contentsLabelImage(p) {
                ShareLink(item: Image(uiImage: img), preview: SharePreview("Contents label", image: Image(uiImage: img))) {
                    Label("Print contents label", systemImage: "printer").frame(maxWidth: .infinity)
                }.buttonStyle(.bordered)
            }
        }.padding().background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }
    func labelColor(_ c: String) -> Color { switch c { case "red": .red; case "orange": .orange; case "yellow": .yellow; default: .gray } }

    func contentsLabelImage(_ p: Inspection) -> UIImage? {
        let r = ImageRenderer(content: ContentsLabel(suite: dock.label?.read.suite ?? "", country: dock.country, goods: p.customsDescription,
                                                     qty: p.quantity, hts: dock.htsPick?.hts_code ?? p.hs6, weight: dock.label?.read.weight ?? "",
                                                     lithium: p.lithium, marks: dock.shipLabels.map(\.title).filter { $0 != "CONTENTS" }))
        r.scale = 3
        return r.uiImage
    }

    func chip(_ t: String, _ c: Color) -> some View { Text(t).font(.caption2.bold()).padding(6).background(c.opacity(0.35), in: RoundedRectangle(cornerRadius: 6)) }
    func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top) { Text(k).foregroundStyle(.secondary).frame(width: 80, alignment: .leading); Text(v.isEmpty ? "—" : v).font(.callout.monospaced()) }.font(.callout)
    }
    func customerName(_ l: LabelResult) -> String {
        switch dock.match { case .match(let c), .corrected(let c, _), .nameMismatch(let c): c.name; case .unknown: l.read.recipient }
    }
    var matchText: String {
        switch dock.match {
        case .match: "✓ customer on file"
        case .corrected(_, let from): "✓ corrected from \(from)"
        case .nameMismatch: "✗ name does not match suite"
        case .unknown: "✗ suite not on file"
        }
    }
    var matchColor: Color { switch dock.match { case .match: .green; case .corrected: .orange; default: .red } }

    var meters: some View {
        HStack {
            meter("\(dock.nDevice)", "on device", .green); meter("\(dock.nCloud)", "cloud", .blue); meter("\(dock.nPII)", "labels to cloud", .primary)
            meter(dock.labelMs.isEmpty ? "–" : String(format: "%.1fs", Double(dock.labelMs.reduce(0, +)) / Double(dock.labelMs.count) / 1000), "avg read", .primary)
            meter("\(dock.nRecv)", "received", .primary)
        }.padding(.vertical, 8).background(.ultraThinMaterial)
    }
    func meter(_ v: String, _ k: String, _ c: Color) -> some View {
        VStack { Text(v).font(.headline.monospacedDigit()).foregroundStyle(c); Text(k.uppercased()).font(.system(size: 9)).foregroundStyle(.secondary) }.frame(maxWidth: .infinity)
    }

    func loadSample() {
        let names = dock.step == .label ? ["L03", "L05"] : ["pkg1", "pkg2"]
        let n = names[sample % names.count]; sample += 1
        if let url = Bundle.main.url(forResource: n, withExtension: "jpg"), let img = UIImage(contentsOfFile: url.path) { dock.take(img) }
    }
}

/// 4x6 contents label (CN23-style draft) for the thermal printer.
struct ContentsLabel: View {
    let suite: String, country: String, goods: String, qty: Int, hts: String, weight: String, lithium: String, marks: [String]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("CONTENTS · CUSTOMS DECLARATION (CN23 draft)").font(.system(size: 13, weight: .bold))
            Divider().overlay(.black)
            HStack { Text(suite).font(.system(size: 28, weight: .heavy, design: .monospaced)); Spacer(); Text("→ \(country)").font(.system(size: 24, weight: .heavy)) }
            Text(goods).font(.system(size: 18, weight: .semibold))
            HStack { Text("Qty \(qty)"); Spacer(); Text(weight) }.font(.system(size: 16, design: .monospaced))
            Text("HS/HTS \(hts)").font(.system(size: 20, weight: .bold, design: .monospaced))
            if lithium != "none" && !lithium.isEmpty { Text(lithium == "battery_only" ? "UN3480 LITHIUM ION BATTERIES · CARGO AIRCRAFT ONLY" : "UN3481 LITHIUM ION BATTERIES " + (lithium == "in_equipment" ? "CONTAINED IN" : "PACKED WITH") + " EQUIPMENT").font(.system(size: 13, weight: .bold)) }
            if !marks.isEmpty { Text(marks.joined(separator: " · ")).font(.system(size: 14, weight: .heavy)) }
            Spacer()
            Text("Viabox · Dock receiving · \(Date().formatted(date: .abbreviated, time: .shortened))").font(.system(size: 10))
        }
        .padding(16).frame(width: 400, height: 600, alignment: .topLeading)
        .foregroundStyle(.black).background(.white)
    }
}
