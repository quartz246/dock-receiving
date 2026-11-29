import SwiftUI
import FoundationModels
import FirebaseAILogic
import FirebaseFirestore

// FireDock, industrial flow. Two stations, two models, one Firebase AI Logic app.
//
//  RECEIVING STATION  (a camera fixed above the receiving table; on device only)
//    1. label frame    -> the on-device model reads it: customer, carrier, tracking, weight
//    2. parcel frame   -> the on-device model looks at it: visible damage, a lithium battery mark. The photo is saved
//                         with the receipt; what the goods are is worked out later, at shipment prep.
//    3. location       -> the on-device model picks the zone from those facts; code keeps the safety limits
//                         and takes the free cell from the live inventory
//    Nothing a model reads at receiving leaves the building: the label carries the customer's name and address.
//
//  SHIPMENT PREP  (later, when a customer's parcels are ready to leave; cloud)
//    Gemini through Firebase AI Logic looks at each saved contents photo and writes the description, quantity,
//    harmonized code (retrieval on the phone + Gemini's pick), packing, labels and the customs declaration.

@MainActor
@Observable
final class Station {
    static let shared = Station()

    enum Phase: Int { case waiting, label, contents, placing, stored }
    struct Saved: Hashable { let rid: String; let code: String; let zone: Zone; let seconds: Double }

    // MARK: Receiving (on device)
    var phase: Phase = .waiting
    var labelPhoto: UIImage?
    var contentsPhoto: UIImage?
    var label: LabelResult?
    var customer: Rules.Customer?
    var damaged = false
    /// Who said it is damaged: "camera" (the on-device model saw it) or "worker" (the button).
    var damageBy = ""
    /// What the on-device model saw on the parcel photo.
    var look: ParcelSeen?
    var battery: Bool { look?.battery == true }
    /// Shown in the Receiving header; set in Settings.
    var stationName: String = StationSettings.name { didSet { StationSettings.name = stationName.isEmpty ? "STATION 01" : stationName } }
    var decision: Warehouse.Decision?
    var busy: String?
    var error: String?
    var saved: Saved?
    var savedCount = 0
    var rid = ""
    /// Model calls made at this station that went to the cloud. Stays 0 by construction; shown on the screen.
    private(set) var cloudCallsAtReceiving = 0
    @ObservationIgnored private var started = Date()
    @ObservationIgnored private var gen = 0
    let inventory = Inventory.shared

    var known: Bool { customer != nil }
    var shortName: String {
        let parts = (customer?.name ?? label?.read.recipient ?? "").split(separator: " ").map(String.init)
        guard let first = parts.first else { return "" }
        if parts.count > 1, let i = parts.last?.first { return "\(first) \(i)." }
        return first
    }

    /// The overhead camera delivered a frame: the first is the label, the second the contents.
    func frame(_ img: UIImage) {
        switch phase {
        case .waiting, .stored: reset(); started = Date(); labelPhoto = img; phase = .label; readLabel(img)
        case .label: if label != nil { contentsPhoto = img; phase = .contents; lookAt(img) } else { labelPhoto = img; readLabel(img) }
        case .contents, .placing: contentsPhoto = img
        }
    }

    func reset() {
        gen += 1
        phase = .waiting; labelPhoto = nil; contentsPhoto = nil; label = nil; customer = nil; damaged = false; damageBy = ""; look = nil
        decision = nil; busy = nil; error = nil; rid = ""
    }

    private func readLabel(_ img: UIImage) {
        guard let cg = img.uprightCG() else { return }
        let g = gen
        busy = "Reading the label on this device…"; error = nil
        Task {
            defer { if g == gen { busy = nil } }
            do {
                // Vision OCR + the on-device model. Engine.readLabel only falls back to Gemini on a phone with no
                // on-device model at all; this station refuses that fallback so a label can never leave the device.
                guard SystemLanguageModel.default.isAvailable else { throw DockError.noModel }
                var r = try await Engine.readLabelCached(cg)
                guard g == gen else { return }
                var read = r.read
                read.tracking = Rules.fixTracking(carrier: read.carrier, read.tracking)
                let m = Rules.matchCustomer(Rules.customers, suite: read.suite, name: read.recipient)
                switch m {
                case .match(let c), .nameMismatch(let c): customer = c
                case .corrected(let c, _): customer = c; read.suite = c.suite
                case .unknown: customer = nil
                }
                r = LabelResult(read: read, ms: r.ms, source: r.source, ocr: r.ocr, barcodes: r.barcodes)
                if r.source == .cloud { cloudCallsAtReceiving += 1 }
                label = r
                log.notice("[Dock] station label source=\(r.source.stored, privacy: .public) ms=\(r.ms) customer_on_file=\(self.known)")
            } catch {
                guard g == gen else { return }
                self.error = "Label not read: \(error.localizedDescription)"
                log.error("[Dock] station label failed: \(String(reflecting: error), privacy: .public)")
            }
        }
    }

    static let lookInstructions = """
    You look at one photo of a parcel at a receiving station: the outside of the box, or the opened box.
    condition: damaged only if the box or the goods are visibly crushed, torn open, punctured, wet or spilled. A normal box is intact.
    battery: lithium only if you see a lithium battery mark, a UN3480, UN3481, UN3090 or UN3091 number, the words lithium battery, or loose batteries or power banks.
    The reason is under 12 words and says only what is visible.
    """

    /// The on-device model looks at the parcel photo: visible damage, a lithium battery mark. The photo stays on the device.
    /// If the model cannot take a photo on this device, it classifies from the text printed on the box (read on the device
    /// too) and damage stays the worker's call. A UN number printed on the box counts whatever the model says.
    private func lookAt(_ img: UIImage) {
        guard let cg = img.uprightCG(maxSide: 1024) else { place(); return }
        let g = gen
        busy = "Looking at the parcel on this device…"
        Task {
            let t0 = Date()
            var seen: ParcelSeen?
            let printed = ((try? await Engine.ocr(cg))?.0 ?? "").uppercased()
            let squeezed = printed.replacingOccurrences(of: " ", with: "")
            let un = ["UN3480", "UN3481", "UN3090", "UN3091"].first { squeezed.contains($0) } ?? ""
            if SystemLanguageModel.default.isAvailable {
                do {
                    let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: Self.lookInstructions)
                    let r = try await session.respond(generating: ParcelLook.self) {
                        "Look at this parcel photo. Is it damaged? Does it show a lithium battery mark or batteries?"
                        Attachment(cg)
                    }
                    seen = ParcelSeen(damaged: r.content.condition == "damaged", battery: r.content.battery == "lithium", reason: r.content.reason, source: "on-device image")
                } catch {
                    log.error("[Dock] station look: the on-device model did not take the photo: \(String(reflecting: error), privacy: .public)")
                    do {
                        let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: Self.lookInstructions)
                        let text = "Text printed on the parcel, read on the device:\n" + (printed.isEmpty ? "(no text)" : String(printed.prefix(600)))
                        let r = try await session.respond(to: text, generating: ParcelLook.self)
                        seen = ParcelSeen(damaged: false, battery: r.content.battery == "lithium", reason: r.content.reason, source: "on-device text")
                    } catch {
                        log.error("[Dock] station look: text classification failed: \(String(reflecting: error), privacy: .public)")
                    }
                }
            }
            guard g == gen else { return }
            var s = seen ?? ParcelSeen(damaged: false, battery: false, reason: "not looked at on this device", source: "none")
            if !un.isEmpty {
                if !s.battery { s.reason = un + " printed on the box" }
                s.battery = true; s.un = un
                if s.source == "none" { s.source = "text read on device" }
            }
            s.ms = Engine.ms(since: t0)
            look = s
            if s.damaged { damaged = true; damageBy = "camera" }
            log.notice("[Dock] station look source=\(s.source, privacy: .public) class=\(s.kind, privacy: .public) condition=\(s.damaged ? "damaged" : "intact", privacy: .public) battery=\(s.battery ? "lithium" : "none", privacy: .public) un=\(s.un.isEmpty ? "-" : s.un, privacy: .public) reason=\(s.reason, privacy: .public) ms=\(s.ms)")
            place()
        }
    }

    static let placeInstructions = """
    You assign a storage zone to a parcel at the receiving station of a forwarding warehouse, from its label facts only.
    shelf: a normal parcel for a customer on file.
    floor: a parcel of 50 lb or more, it cannot go on a shelf.
    cage: the parcel is damaged (seen by the camera or marked by the worker).
    dg: the parcel shows a lithium battery mark or battery goods, and is not damaged.
    hold: the customer is not on file, or the label could not be matched.
    The reason is under 10 words and uses only the facts given.
    """

    /// The zones the safety limits allow, whatever the model answers.
    var allowed: Set<Zone> {
        if !known { return [.hold] }
        if damaged { return [.cage, .hold] }
        if battery { return [.dg] }
        // Measured on the phone: the on-device model once sent an 11.9 lb parcel to the floor. Weight is a limit, not a judgment.
        guard let lb = label.flatMap({ Rules.pounds($0.read.weight) }) else { return [.shelf, .floor] }
        return lb >= 50 ? [.floor] : [.shelf]
    }

    /// The on-device model picks the zone from the label facts; code keeps the limits and finds the free cell.
    func place() {
        guard let l = label?.read else { return }
        let g = gen
        phase = .placing
        busy = "Choosing the location on this device…"
        if rid.isEmpty { rid = Warehouse.receiptId() }
        let lb = Rules.pounds(l.weight)
        let facts = [
            "Customer on file: " + (known ? "yes" : "no"),
            "Carrier: " + (l.carrier.isEmpty ? "unknown" : l.carrier),
            "Weight: " + (lb.map { "\(Int($0.rounded())) lb" } ?? "not on the label"),
            "Label says fragile: " + (l.fragile ? "yes" : "no"),
            "Damaged: " + (damaged ? "yes, " + (damageBy == "camera" ? "seen by the camera" : "marked by the worker") : "no"),
            "Lithium battery mark or battery goods seen by the camera: " + (battery ? "yes" : "no"),
        ].joined(separator: "\n")
        Task {
            defer { if g == gen { busy = nil } }
            let t0 = Date()
            var zone: Zone?, reason = "", by: Source?
            if SystemLanguageModel.default.isAvailable {
                do {
                    let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: Self.placeInstructions)
                    let k = try await session.respond(to: facts, generating: PlacePick.self).content
                    zone = Zone(rawValue: k.zone); reason = k.reason; by = .onDevice
                } catch { log.error("[Dock] station placement on-device failed: \(String(reflecting: error), privacy: .public)") }
            }
            guard g == gen else { return }
            let ms = Engine.ms(since: t0)
            let ok = allowed
            if let z = zone, !ok.contains(z) {
                log.error("[Dock] station placement outside the limits: zone=\(z.rawValue, privacy: .public)")
                zone = nil
            }
            // No model answer, or one outside the limits: the limits themselves decide.
            let fallback: Zone = !known ? .hold : damaged ? .cage : battery ? .dg : (lb ?? 0) >= 50 ? .floor : .shelf
            let z = zone ?? fallback
            var d = Warehouse.assign(zone: z, why: [zone == nil ? Self.limitReason(z) : reason], suite: l.suite, inStock: inventory.stock)
            d.by = zone == nil ? nil : by; d.ms = ms
            decision = d
            log.notice("[Dock] station placement source=\(zone == nil ? "limits" : "on-device", privacy: .public) zone=\(d.zone.rawValue, privacy: .public) cell=\(d.code, privacy: .public) ms=\(ms)")
        }
    }
    static func limitReason(_ z: Zone) -> String {
        switch z { case .hold: "customer not on file"; case .cage: "damaged"; case .dg: "lithium battery"; case .floor: "50 lb or more"; default: "customer on file" }
    }

    func toggleDamaged() { damaged.toggle(); damageBy = damaged ? "worker" : ""; if phase == .placing || phase == .contents { decision = nil; place() } }

    /// Put away: the receipt and the contents photo are saved. The contents wait for shipment prep.
    func store() {
        guard let l = label?.read, let loc = decision else { return }
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; iso.timeZone = TimeZone(identifier: "UTC")
        let at = iso.string(from: Date())
        let lb = Rules.pounds(l.weight).map { ($0 * 10).rounded() / 10 }
        let country = customer?.country ?? "unknown"
        var doc: [String: Any] = [
            "rid": rid, "suite": l.suite, "carrier": l.carrier, "tracking": l.tracking,
            "weight_lb": lb.map { $0 as Any } ?? NSNull(),
            "label_source": label?.source.stored ?? "", "package_source": "",
            "condition": damaged ? "major_damage" : "not_inspected", "contents": "", "customs_description": "",
            "prep": "pending", "destination": country, "destination_verdict": "",
            "location": ["zone": loc.zone.rawValue, "code": loc.code], "status": loc.zone.status, "platform": "ios",
            "placed_by": loc.by?.stored ?? "limits", "station": "receiving-01",
            "at": at, "day": String(at.prefix(10)), "has_photo": contentsPhoto != nil,
        ]
        if damaged { doc[damageBy == "camera" ? "damage_seen_on_device" : "damage_marked_by_worker"] = true }
        if let s = look {
            // The model's free-text reason stays on the device: it describes a photo that can show the label.
            doc["seen"] = ["class": s.kind, "condition": s.damaged ? "damaged" : "intact", "battery": s.battery ? "lithium" : "none", "un": s.un,
                           "source": s.source, "ms": s.ms] as [String: Any]
            if s.battery { doc["handling"] = ["lithium_battery"] }
        }
        Cloud.saveReceipt(id: rid, doc)
        if let photo = contentsPhoto {
            Photos.shared.save(rid: rid, photo: photo, at: at)      // small thumbnail for the lists
            ContentsStore.save(rid: rid, photo: photo)              // the frame Gemini will look at in shipment prep
        }
        inventory.add(id: rid, .init(suite: l.suite, zone: loc.zone.rawValue, code: loc.code, condition: damaged ? "major_damage" : "",
                                    goods: nil, status: loc.zone.status, destinationVerdict: nil, weightLb: lb, at: at, destination: country))
        ReceivedLog.shared.add(.init(id: rid, suite: l.suite, carrier: l.carrier, trackingTail: String(l.tracking.suffix(6)), zone: loc.zone.rawValue,
                                     code: loc.code, condition: damaged ? "major_damage" : "not_inspected", labelSource: label?.source.rawValue ?? "",
                                     packageSource: "", labelMs: label?.ms, at: Date()))
        let secs = Date().timeIntervalSince(started)
        saved = Saved(rid: rid, code: loc.code, zone: loc.zone, seconds: secs)
        savedCount += 1
        phase = .stored
        if Shipping.readyZones.contains(loc.zone.rawValue) || loc.zone == .dg { if let dock { prepareInBackground(suite: l.suite, dock: dock) } }
        log.notice("[Dock] station stored \(self.rid, privacy: .public) -> \(loc.code, privacy: .public) in \(String(format: "%.1f", secs), privacy: .public) s cloud_calls_at_receiving=\(self.cloudCallsAtReceiving)")
    }

    // MARK: Shipment prep (cloud)

    struct Prep: Hashable {
        enum State: Hashable { case waiting, working, ready, failed(String) }
        var state: State = .waiting
        var goods = ""
        var quantity = 1
        var hs6 = ""
        var usLine = ""
        var rulings: [String] = []
        var condition = ""
        var verdict = ""
        var verdictNote = ""
        var packing = ""
        var labels: [String] = []
        var inspectMs = 0
        var hsMs = 0
        var retrieved = 0
        var retrieveMs = 0
        /// Lithium status Gemini found on the contents photo ("" = none), and the dangerous goods sheet it drafted.
        var lithium = ""
        var dg: DgDraft?
        /// Prepared before this session (the receipt already carries its goods).
        var earlier = false
    }
    /// Demo: prepare this customer's shipment instead of the one that has waited longest.
    var focusSuite: String?
    /// The shipment that just left, shown until the worker moves on.
    var shipped: String?
    func shipment(_ dock: Dock) -> Shipping.Shipment? { dock.shipments.first { $0.suite == focusSuite } ?? dock.shipments.first }
    var prep: [String: Prep] = [:]
    var prepping = false
    /// The customs declaration per shipment (suite), once every parcel is prepared.
    var declarations: [String: String] = [:]
    /// The shipping documents per shipment (suite), filled in from what Gemini found, ready to view and print.
    var docs: [String: [ShipDoc]] = [:]
    /// What happened to the documents: sent to a printer on the warehouse network, or queued in Firestore.
    var printNote: [String: String] = [:]
    var viewing: ShipDoc?
    /// Declared value per parcel line, USD (typed at shipment prep; demo: DOCK_DEMO_VALUES="tops=180,drums=3200").
    var values: [String: Double] = [:]
    /// Per shipment: Gemini's decision on whether an export filing (EEI) is needed, and the draft when it is.
    var eei: [String: EeiDraft] = [:]
    /// The values the latest question to Gemini was asked for; an older answer is dropped.
    @ObservationIgnored var eeiAsked: [String: String] = [:]
    /// The practice run of the filing agent (FilingAgent.swift): which shipment's sheet is open, and the demo flag's state.
    var filingFor: String?
    /// Set by the Receiving screen and the demo driver: where the shipments are read from for the background prep.
    @ObservationIgnored weak var dock: Dock?
    var filingAuto = false
    var practiceDone = false
    /// The rule, in code: a line worth more than USD 2,500 needs an export filing (EEI). No model decides this.
    static let eeiThreshold = 2500.0
    /// The shipment checklist per suite, built by Gemini from contents, destination and customs facts.
    var checklist: [String: [CheckItem]] = [:]
    @ObservationIgnored var checklistAsked: [String: String] = [:]

    func prepState(_ p: Shipping.Parcel) -> Prep {
        if let s = prep[p.rid] { return s }
        if let g = p.stock.goods, !g.isEmpty, g.lowercased() != "unknown" { return Prep(state: .ready, goods: g, earlier: true) }
        return Prep()
    }
    func allReady(_ x: Shipping.Shipment) -> Bool { x.parcels.allSatisfy { prepState($0).state == .ready } }

    /// Firebase AI orders the pick stops of this shipment (Gemini online, the on-device model offline).
    func requestPath(_ x: Shipping.Shipment, dock: Dock) {
        let base = x.stops, key = Dock.pathKey(base)
        guard base.count >= 2, dock.aiPath[key] == nil, !dock.pathAsked.contains(key) else { return }
        dock.pathAsked.insert(key)
        let codes = base.map(\.code)
        Task {
            guard let c = await PathPlanner.decide(stops: codes) else { dock.pathAsked.remove(key); return }
            dock.aiPath[key] = c
            log.notice("[Dock] pick path source=\(c.source == .cloud ? "cloud" : "on-device", privacy: .public) stops=\(c.order.joined(separator: ">"), privacy: .public) ms=\(c.ms)")
        }
    }
    func ship(_ x: Shipping.Shipment, dock: Dock) {
        dock.inventory.markShipped(x.parcels.map(\.rid), suite: x.suite)
        dock.shippedCount += 1
        shipped = "\(x.suite) → \(Dock.countryFull(x.country)) · \(x.parcels.count) parcel\(x.parcels.count == 1 ? "" : "s")"
        if focusSuite == x.suite { focusSuite = nil }
        log.notice("[Dock] shipment \(x.suite, privacy: .public) picked and shipped, \(x.parcels.count) parcels")
    }

    /// Gemini looks at every saved contents photo of this shipment and prepares the paperwork.
    func prepare(_ x: Shipping.Shipment) async {
        guard !prepping else { return }
        prepping = true
        defer { prepping = false }
        let country = Dock.countryFull(x.country)
        let t0 = Date()
        log.notice("[Dock] prep start suite=\(x.suite, privacy: .public) parcels=\(x.parcels.count) country=\(country, privacy: .public)")
        for p in x.parcels where prepState(p).state != .ready {
            var s = Prep(state: .working)
            prep[p.rid] = s
            guard let cg = await ContentsStore.load(rid: p.rid) else {
                s.state = .failed("no contents photo on file"); prep[p.rid] = s
                log.error("[Dock] prep \(p.rid, privacy: .public) no contents photo")
                continue
            }
            do {
                let r = try await Engine.inspect(cg, country: country, contents: true)
                let i = r.inspection
                s.goods = i.customsDescription.isEmpty || i.customsDescription.lowercased() == "unknown" ? i.contents : i.customsDescription
                s.quantity = max(i.quantity, 1); s.condition = i.condition; s.verdict = i.destinationVerdict; s.verdictNote = i.destinationNote
                s.inspectMs = r.ms; s.hs6 = Dock.hs6Text(i.hs6)
                let plan = Packing.plan(i, condition: i.condition, weightLb: p.stock.weightLb, fragileLabel: false)
                s.packing = plan.summary
                s.labels = Rules.labels(weight: p.stock.weightLb.map { "\($0) LB" } ?? "", fragile: false, inspection: i).map(\.title)
                prep[p.rid] = s
                // Harmonized code: passages retrieved on the phone, Gemini picks from them and cites the rulings.
                let h0 = Date()
                if let h = await Hts.classify(s.goods, hs6: i.hs6) {
                    s.hsMs = Engine.ms(since: h0); s.retrieved = h.rag.passages; s.retrieveMs = h.rag.retrieveMs
                    if let top = h.lines.first { s.usLine = top.hts_code; s.rulings = top.rulings; s.hs6 = Dock.hs6Text(top.hts_code) }
                }
                // Lithium batteries: Gemini drafts the dangerous goods sheet (UN number, packing, marks, the rules it relies on).
                s.lithium = !i.lithium.isEmpty && i.lithium != "none" ? i.lithium : (i.handling.contains("lithium_battery") ? "to confirm" : "")
                if !s.lithium.isEmpty { s.dg = await draftDG(goods: s.goods, lithium: s.lithium, country: country, rid: p.rid) }
                s.state = .ready
                prep[p.rid] = s
                if let g = s.dg, !g.by.isEmpty {
                    Cloud.updateReceipt(id: p.rid, ["dg": ["un": g.un, "configuration": g.configuration, "packing": g.packing, "marks": g.marks, "limits": g.limits, "citations": g.citations, "status": "draft, the shipper confirms"] as [String: Any]])
                }
                Cloud.updateReceipt(id: p.rid, [
                    "prep": "ready", "package_source": "in_cloud", "condition": i.condition, "contents": i.contents, "customs_description": s.goods,
                    "quantity": s.quantity, "hs6": s.hs6.filter(\.isNumber), "hts10": s.usLine, "hts_rulings": s.rulings,
                    "destination_verdict": i.destinationVerdict, "pack_summary": s.packing, "labels": s.labels,
                ])
                var st = p.stock; st.goods = s.goods; st.destinationVerdict = i.destinationVerdict
                inventory.add(id: p.rid, st)
                log.notice("[Dock] prep \(p.rid, privacy: .public) goods=\(s.goods, privacy: .public) qty=\(s.quantity) hs6=\(s.hs6, privacy: .public) verdict=\(s.verdict, privacy: .public) inspect_ms=\(s.inspectMs) hs_ms=\(s.hsMs)")
            } catch {
                s.state = .failed(error.localizedDescription); prep[p.rid] = s
                log.error("[Dock] prep \(p.rid, privacy: .public) failed: \(String(reflecting: error), privacy: .public)")
            }
        }
        let done = x.parcels.filter { prepState($0).state == .ready }
        if !done.isEmpty {
            applyDemoValues(done)
            declarations[x.suite] = declaration(x, parcels: done)
            await draftEEI(x, parcels: done)
            docs[x.suite] = buildDocs(x, parcels: done)
            await draftChecklist(x, parcels: done)
            log.notice("[Dock] prep documents suite=\(x.suite, privacy: .public) n=\(self.docs[x.suite]?.count ?? 0)")
        }
        log.notice("[Dock] prep done suite=\(x.suite, privacy: .public) ready=\(done.count)/\(x.parcels.count) in \(Engine.ms(since: t0)) ms")
    }

    /// The export declaration: the international 6-digit code per line. The US line and the rulings are the evidence.
    func declaration(_ x: Shipping.Shipment, parcels: [Shipping.Parcel]) -> String {
        var lines = ["CUSTOMS DECLARATION (draft)", "Consignee suite: \(x.suite)", "Ship to: " + Dock.countryFull(x.country), ""]
        for (n, p) in parcels.enumerated() {
            let s = prepState(p)
            lines.append("\(n + 1). \(s.goods)" + (s.earlier ? "" : " × \(s.quantity)"))
            if s.earlier { lines.append("   Prepared earlier: code and packing are on the receipt \(p.rid)"); continue }
            lines.append("   HS code: " + (s.hs6.isEmpty ? "to be confirmed" : s.hs6)
                         + (s.usLine.isEmpty ? "" : " · from US line \(s.usLine)" + (s.rulings.isEmpty ? "" : ", CBP rulings " + s.rulings.prefix(2).joined(separator: ", "))))
            if let w = p.stock.weightLb { lines.append("   Weight as received: \(String(format: "%.1f", w)) lb") }
            if !s.packing.isEmpty { lines.append("   Packing: " + s.packing) }
            if !s.labels.isEmpty { lines.append("   Labels: " + s.labels.joined(separator: ", ")) }
            if !s.verdict.isEmpty { lines.append("   Destination check: " + s.verdict + (s.verdictNote.isEmpty ? "" : " · " + s.verdictNote)) }
        }
        lines += ["", "Value and country of origin: to be filled in by the shipper"]
        return lines.joined(separator: "\n")
    }
}

/// One shipping document, filled in by the app from the typed results and laid out as a form: parties in boxes, a
/// ruled table, lines to fill in. Demo data only: the shipper block says so, and value, origin and signature are left
/// for the shipper. `text` is the same content as plain lines (what is queued in Firestore).
/// What the on-device model reports about the parcel photo at receiving.
@Generable
struct ParcelLook {
    @Guide(description: "Condition of the box or goods in the photo", .anyOf(["intact", "damaged"]))
    var condition: String
    @Guide(description: "lithium if a lithium battery mark, a UN3480, UN3481, UN3090 or UN3091 number, or batteries are visible; otherwise none", .anyOf(["none", "lithium"]))
    var battery: String
    @Guide(description: "What is visible that led to this, under 12 words")
    var reason: String
}

struct ParcelSeen: Hashable {
    var damaged: Bool
    var battery: Bool
    var reason: String
    /// "on-device image", "on-device text", "text read on device" or "none".
    var source: String
    var un = ""
    var ms = 0
    var kind: String { damaged ? "damaged" : battery ? "lithium_battery" : "ordinary" }
    var title: String {
        if damaged { return battery ? "Damaged · lithium battery" : "Damaged" }
        if battery { return "Lithium battery" + (un.isEmpty ? "" : " · " + un) }
        return "No damage, no battery mark"
    }
}

/// What Gemini suggests for the export filing. Suggestions only: a person confirms each code before filing.
@Generable
struct EeiSuggestion {
    @Guide(description: "AES licence code. C33 means no licence required (NLR). Use 'to confirm' if the goods may need a licence.", .anyOf(["C33", "to confirm"]))
    var licenseCode: String
    @Guide(description: "AES export information code. OS is the general code for a sale of goods; GS is for gifts; use 'to confirm' if unclear.", .anyOf(["OS", "GS", "to confirm"]))
    var exportInfoCode: String
    @Guide(description: "D if the goods were made in the United States, F if foreign-made, ? if it cannot be known from the description.", .anyOf(["D", "F", "?"]))
    var origin: String
    @Guide(description: "One short sentence on what the filer must check before filing. No invented numbers.")
    var note: String
}

/// Gemini prepares the export filing for the lines the value rule selected. It does not decide whether one is needed.
@Generable
struct EeiPrep {
    @Guide(description: "The section of 15 CFR Part 30 that requires this filing", .anyOf(["15 CFR 30.2(a)(1)", "15 CFR 30.2(a)(1)(iv)", "to confirm"]))
    var citation: String
    @Guide(description: "AES licence code. C33 means no licence required (NLR). Use 'to confirm' if the goods may need a licence.", .anyOf(["C33", "to confirm"]))
    var licenseCode: String
    @Guide(description: "AES export information code. OS is the general code for a sale of goods; GS is for gifts; use 'to confirm' if unclear.", .anyOf(["OS", "GS", "to confirm"]))
    var exportInfoCode: String
    @Guide(description: "D if the goods were made in the United States, F if foreign-made, ? if it cannot be known from the description.", .anyOf(["D", "F", "?"]))
    var origin: String
    @Guide(description: "One short sentence on what the filer must check before filing. No invented numbers.")
    var note: String
}

/// One line of the shipment checklist.
@Generable
struct CheckDraftItem {
    @Guide(description: "What to do, as a short instruction, at most 12 words")
    var task: String
    @Guide(description: "Why, from the facts given, at most 16 words")
    var why: String
    @Guide(description: "The kind of task", .anyOf(["packing", "label", "document", "filing", "check"]))
    var kind: String
}
@Generable
struct CheckDraft {
    @Guide(description: "The checklist for this shipment, in the order the work is done, 4 to 9 items")
    var items: [CheckDraftItem]
}
struct CheckItem: Hashable, Identifiable {
    var task: String
    var why: String
    var kind: String
    var done = false
    /// "Gemini · Firebase AI Logic", or "rule" for an item the app added because the facts require it.
    var by: String
    var id: String { task }
}

/// Gemini's draft of the dangerous goods sheet for a parcel with lithium batteries. Marks and citations are kept only if
/// they are on the app's own lists (Station.dgMarks, Station.dgCitations).
@Generable
struct DgSuggestion {
    @Guide(description: "UN number for the lithium cells or batteries in this parcel", .anyOf(["UN3480", "UN3481", "UN3090", "UN3091", "to confirm"]))
    var unNumber: String
    @Guide(description: "How the batteries are shipped", .anyOf(["batteries alone", "packed with equipment", "contained in equipment", "to confirm"]))
    var configuration: String
    @Guide(description: "How to pack it, at most 35 words: protection against short circuit, movement and accidental activation, and the outer packaging")
    var packing: String
    @Guide(description: "Marks and labels needed on the parcel. Each item copied exactly from the list of marks in the prompt.")
    var marks: [String]
    @Guide(description: "Limits that apply, at most 30 words, such as state of charge, cargo aircraft only or quantity per package. Write 'to confirm' where the watt-hour rating is not known.")
    var limits: String
    @Guide(description: "The rules relied on. Each item copied exactly from the list of rules in the prompt.")
    var citations: [String]
}

struct DgDraft: Hashable {
    var un = ""
    var configuration = ""
    var packing = ""
    var marks: [String] = []
    var limits = ""
    var citations: [String] = []
    /// Marks or citations the model wrote that are not on the app's lists; they are not shown.
    var dropped = 0
    var by = ""
    var ms = 0
}

struct EeiDraft: Hashable {
    var forRids: [String]
    /// The values this was decided for.
    var key = ""
    /// The value rule's answer (code): a filing is needed.
    var required = false
    var lines: [Int] = []
    var citation = ""
    /// Gemini answered and the codes below are its draft. false: needed, but it could not be prepared; retry.
    var prepared = false
    var licenseCode = ""
    var exportInfoCode = ""
    var origin = ""
    var note = ""
    var by = ""
    var ms = 0
}

struct ShipDoc: Identifiable, Hashable {
    let id: String
    let title: String
    let note: String
    var ref = ""
    var date = ""
    var boxes: [[String]] = []        // [label, value]
    var columns: [String] = []
    var widths: [CGFloat] = []        // fractions of the table width
    var rows: [[String]] = []
    var remarksTitle = ""
    var remarks: [String] = []
    var fields: [String] = []         // labels of the lines the shipper fills in
    var mark = ""                     // dangerous goods sheet: the UN number to draw on the lithium battery mark
    var photoRid = ""                 // dangerous goods sheet: the receipt whose parcel photo is shown
    var text: String {
        var l = [title.uppercased(), "Reference: \(ref)   Date: \(date)", ""]
        l += boxes.map { "\($0[0]): \($0[1])" }
        l.append(""); l.append(columns.joined(separator: " | "))
        l += rows.map { $0.joined(separator: " | ") }
        if !remarks.isEmpty { l.append(""); l.append(remarksTitle); l += remarks.map { "- " + $0 } }
        l.append(""); l += fields.map { $0 + ": ____________" }
        return l.joined(separator: "\n")
    }
}

extension Station {
    static let demoShipper = "FireDock Demo Forwarding\n(demo data, not a real company)"

    /// DOCK_DEMO_VALUES="tops=180,drums=3200": a declared value for the parcel whose description contains the word.
    func applyDemoValues(_ parcels: [Shipping.Parcel]) {
        guard let flag = ProcessInfo.processInfo.environment["DOCK_DEMO_VALUES"], !flag.isEmpty else { return }
        for part in flag.split(separator: ",") {
            let kv = part.split(separator: "=").map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2, let v = Double(kv[1]) else { continue }
            for p in parcels where values[p.rid] == nil && prepState(p).goods.lowercased().contains(kv[0].lowercased()) { values[p.rid] = v }
        }
        log.notice("[Dock] demo values set for \(self.values.count) parcels")
    }

    /// The typed value changed: the rule is applied again, the filing is prepared again if needed, the documents follow.
    func valuesChanged(_ x: Shipping.Shipment) {
        let done = x.parcels.filter { prepState($0).state == .ready }
        guard !done.isEmpty else { return }
        Task { await draftEEI(x, parcels: done); docs[x.suite] = buildDocs(x, parcels: done); await draftChecklist(x, parcels: done) }
    }
    /// The export filing could not be prepared (Gemini did not answer): try again.
    func retryEEI(_ x: Shipping.Shipment) { eeiAsked[x.suite] = nil; valuesChanged(x) }

    /// A line worth more than USD 2,500 needs Electronic Export Information filed in AES: that is decided here, in code.
    /// From there Gemini, through Firebase AI Logic, prepares the filing (codes, origin, the rule, what to check); all of
    /// it is marked to confirm. If Gemini does not answer after three tries the filing stays listed as needed, not
    /// prepared. The app does not file anything.
    func draftEEI(_ x: Shipping.Shipment, parcels: [Shipping.Parcel]) async {
        let over = parcels.enumerated().filter { (values[$0.element.rid] ?? 0) > Self.eeiThreshold }
        let key = parcels.map { "\($0.rid)=\(Int(values[$0.rid] ?? 0))" }.joined(separator: ",")
        guard !over.isEmpty else {
            eei[x.suite] = nil; eeiAsked[x.suite] = nil
            log.notice("[Dock] EEI needed=false (no line over USD 2,500, rule in code) values=\(key, privacy: .public)")
            return
        }
        guard eeiAsked[x.suite] != key else { return }
        eeiAsked[x.suite] = key
        let t0 = Date()
        let country = Dock.countryFull(x.country)
        var d = EeiDraft(forRids: over.map(\.element.rid))
        d.key = key; d.required = true; d.lines = over.map { $0.offset + 1 }
        let lines = over.map { n, p -> String in
            let s = prepState(p)
            return "Line \(n + 1): \(s.goods), quantity \(s.quantity), tariff number \(s.usLine.isEmpty ? (s.hs6.isEmpty ? "unknown" : s.hs6) : s.usLine), declared value USD \(Int(values[p.rid] ?? 0))"
        }.joined(separator: "\n")
        if Cloud.enabled {
            let prompt = "Shipment from the United States to \(country). These lines are each worth more than USD 2,500, so Electronic Export Information must be filed in the Automated Export System:\n\(lines)\nPrepare the filing: the codes, the origin, the rule, and what the filer must check."
            do {
                let r = try await Engine.cloudTry("EEI filing") {
                    let session = LanguageModelSession(model: Cloud.gemini, instructions: "You help a small US freight forwarder prepare Electronic Export Information (EEI) for the Automated Export System. You suggest the codes; a person confirms them before filing. Never invent an ITN, an EIN or a licence number.")
                    return try await session.respond(to: prompt, generating: EeiPrep.self).content
                }
                d.prepared = true; d.citation = r.citation
                d.licenseCode = r.licenseCode; d.exportInfoCode = r.exportInfoCode; d.origin = r.origin; d.note = r.note
                d.by = "Gemini · Firebase AI Logic"; d.ms = Engine.ms(since: t0)
            } catch { log.error("[Dock] EEI filing not prepared: \(String(reflecting: error), privacy: .public)") }
        }
        guard eeiAsked[x.suite] == key else { return }     // the values changed while Gemini was answering
        eei[x.suite] = d
        if !d.prepared { eeiAsked[x.suite] = nil }          // the next change or Retry asks again
        log.notice("[Dock] EEI needed=true (rule in code: line over USD 2,500) lines=\(d.lines.map(String.init).joined(separator: ","), privacy: .public) prepared_by=\(d.prepared ? d.by : "nobody: could not prepare, retry", privacy: .public) citation=\(d.citation, privacy: .public) license=\(d.licenseCode, privacy: .public) code=\(d.exportInfoCode, privacy: .public) origin=\(d.origin, privacy: .public) values=\(key, privacy: .public) ms=\(d.ms)")
    }

    /// The shipment checklist: Gemini, through Firebase AI Logic, lists what has to be done before this shipment leaves,
    /// from the contents, the destination and the customs facts. Items the facts make mandatory (lithium mark, export
    /// filing, damaged goods) are added by the app if the model left them out. Ticks are kept on the receipt in Firestore.
    func draftChecklist(_ x: Shipping.Shipment, parcels: [Shipping.Parcel]) async {
        let country = Dock.countryFull(x.country)
        let need = eei[x.suite]?.required == true
        let facts = parcels.enumerated().map { n, p -> String in
            let s = prepState(p)
            var f = ["Parcel \(n + 1): \(s.goods), quantity \(s.quantity)"]
            if let w = p.stock.weightLb { f.append(String(format: "%.1f lb", w)) }
            if !s.hs6.isEmpty { f.append("HS \(s.hs6)") }
            if let v = values[p.rid] { f.append("declared value USD \(Int(v))") }
            if !s.condition.isEmpty { f.append("condition \(s.condition.replacingOccurrences(of: "_", with: " "))") }
            if !s.lithium.isEmpty { f.append("lithium batteries: \(s.lithium.replacingOccurrences(of: "_", with: " "))" + (s.dg.map { $0.un.isEmpty ? "" : " (\($0.un))" } ?? "")) }
            if !s.labels.isEmpty { f.append("labels: " + s.labels.joined(separator: ", ")) }
            if !s.packing.isEmpty { f.append("packing note: " + s.packing) }
            if !s.verdict.isEmpty { f.append("destination check: " + s.verdict) }
            return f.joined(separator: "; ")
        }.joined(separator: "\n")
        let key = facts + "|\(need)"
        guard checklistAsked[x.suite] != key else { return }
        checklistAsked[x.suite] = key
        let t0 = Date()
        var items: [CheckItem] = []
        if Cloud.enabled {
            let prompt = "Shipment from the United States to \(country), \(parcels.count) parcel\(parcels.count == 1 ? "" : "s"):\n\(facts)\nExport filing (EEI) in AES: \(need ? "needed, a line is over USD 2,500" : "not needed for value").\nDocuments the app has drafted: commercial invoice, packing list, customs declaration\(need ? ", AES export filing" : "")\(parcels.contains { prepState($0).dg != nil } ? ", dangerous goods sheet" : "").\nWrite the checklist of what must be done before this shipment leaves."
            do {
                let r = try await Engine.cloudTry("shipment checklist") {
                    let session = LanguageModelSession(model: Cloud.gemini, instructions: "You write the pre-shipment checklist for a small US shipper: packing, marks and labels, documents, filings and checks, from the facts given only. Each item is one action a worker can tick off. Do not invent regulations, numbers or fees. A person confirms everything.")
                    return try await session.respond(to: prompt, generating: CheckDraft.self).content
                }
                items = r.items.prefix(10).map { CheckItem(task: $0.task, why: $0.why, kind: $0.kind, by: "Gemini · Firebase AI Logic") }
            } catch { log.error("[Dock] checklist not built: \(String(reflecting: error), privacy: .public)") }
        }
        guard checklistAsked[x.suite] == key else { return }
        let fromModel = items.count
        func has(_ words: [String]) -> Bool { items.contains { i in words.contains { i.task.lowercased().contains($0) } } }
        if parcels.contains(where: { !prepState($0).lithium.isEmpty }), !has(["lithium", "battery"]) {
            items.append(CheckItem(task: "Apply the lithium battery mark and check the dangerous goods sheet", why: "a parcel holds lithium batteries", kind: "label", by: "rule"))
        }
        if need, !has(["eei", "aes", "export filing", "electronic export"]) {
            items.append(CheckItem(task: "File the export filing (EEI) in AES and write the ITN on the invoice", why: "a line is worth more than USD 2,500", kind: "filing", by: "rule"))
        }
        if parcels.contains(where: { prepState($0).verdict == "restricted" }), !has(["restrict", "destination"]) {
            items.append(CheckItem(task: "Check the destination restriction before shipping", why: "a parcel is restricted at the destination", kind: "check", by: "rule"))
        }
        if items.isEmpty { checklistAsked[x.suite] = nil }
        let old = Dictionary((checklist[x.suite] ?? []).map { ($0.task, $0.done) }, uniquingKeysWith: { a, _ in a })
        for i in items.indices { items[i].done = old[items[i].task] ?? false }
        checklist[x.suite] = items
        saveChecklist(x)
        log.notice("[Dock] checklist suite=\(x.suite, privacy: .public) items=\(items.count) from_gemini=\(fromModel) added_by_rule=\(items.count - fromModel) ms=\(Engine.ms(since: t0)): \(items.map { "[\($0.kind)] \($0.task)" }.joined(separator: " | "), privacy: .public)")
    }
    func saveChecklist(_ x: Shipping.Shipment) {
        guard let first = x.parcels.first, let items = checklist[x.suite] else { return }
        Cloud.updateReceipt(id: first.rid, ["checklist": items.map { ["task": $0.task, "why": $0.why, "kind": $0.kind, "done": $0.done, "by": $0.by] as [String: Any] }])
    }
    func tick(_ x: Shipping.Shipment, _ item: CheckItem) {
        guard let i = checklist[x.suite]?.firstIndex(where: { $0.task == item.task }) else { return }
        checklist[x.suite]![i].done.toggle()
        saveChecklist(x)
    }

    /// Right after a parcel is put away, and before anyone picks it: the shipment it belongs to is prepared in the
    /// background (contents photo to Gemini, codes, documents, checklist), so Ship prep opens with everything ready.
    /// The app makes these calls itself while it is open and online; there is no server. The label is never sent.
    func prepareInBackground(suite: String, dock: Dock) {
        guard Cloud.enabled, ProcessInfo.processInfo.environment["DOCK_DEMO_NO_BACKGROUND"] != "1" else { return }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            while prepping { try? await Task.sleep(for: .milliseconds(400)) }
            guard let x = dock.shipments.first(where: { $0.suite == suite }), !allReady(x) || docs[suite] == nil else { return }
            log.notice("[Dock] background prep start suite=\(suite, privacy: .public) parcels=\(x.parcels.count)")
            await prepare(x)
            log.notice("[Dock] background prep done suite=\(suite, privacy: .public) documents=\(self.docs[suite]?.count ?? 0) checklist=\(self.checklist[suite]?.count ?? 0)")
        }
    }

    /// The only marks and rules a dangerous goods sheet may show. Anything else the model writes is dropped.
    static let dgMarks = ["Lithium battery mark with the UN number and a phone number", "Class 9A lithium battery hazard label", "Cargo Aircraft Only label"]
    static let dgCitations = ["49 CFR 173.185", "IATA DGR Packing Instruction 965", "IATA DGR Packing Instruction 966", "IATA DGR Packing Instruction 967",
                              "IATA DGR Packing Instruction 968", "IATA DGR Packing Instruction 969", "IATA DGR Packing Instruction 970"]

    /// Gemini, through Firebase AI Logic, drafts the dangerous goods sheet for a parcel with lithium batteries.
    func draftDG(goods: String, lithium: String, country: String, rid: String) async -> DgDraft {
        var d = DgDraft()
        guard Cloud.enabled else { return d }
        let t0 = Date()
        let prompt = """
        Parcel leaving the United States for \(country) by air or ground. Goods: \(goods). Lithium battery status seen on the photo: \(lithium.replacingOccurrences(of: "_", with: " ")).
        Marks you may choose from:
        \(Self.dgMarks.map { "- " + $0 }.joined(separator: "\n"))
        Rules you may cite:
        \(Self.dgCitations.map { "- " + $0 }.joined(separator: "\n"))
        Prepare the dangerous goods sheet for this parcel.
        """
        do {
            let session = LanguageModelSession(model: Cloud.gemini, instructions: "You prepare a draft dangerous goods sheet for a parcel that contains lithium cells or batteries, for a small US shipper. Use only the marks and rules listed in the prompt, copied exactly. Do not invent section numbers, watt-hour ratings or phone numbers. Where a fact is not known, write 'to confirm'. A person confirms every item before shipping.")
            let r = try await session.respond(to: prompt, generating: DgSuggestion.self).content
            func keep(_ got: [String], _ allowed: [String]) -> [String] {
                allowed.filter { a in got.contains { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(a) == .orderedSame } }
            }
            d.un = r.unNumber; d.configuration = r.configuration; d.packing = r.packing; d.limits = r.limits
            d.marks = keep(r.marks, Self.dgMarks); d.citations = keep(r.citations, Self.dgCitations)
            d.dropped = (r.marks.count - d.marks.count) + (r.citations.count - d.citations.count)
            d.by = "Gemini · Firebase AI Logic"; d.ms = Engine.ms(since: t0)
        } catch { log.error("[Dock] DG sheet draft failed: \(String(reflecting: error), privacy: .public)") }
        log.notice("[Dock] DG sheet \(rid, privacy: .public) by=\(d.by.isEmpty ? "none (left to fill in)" : d.by, privacy: .public) un=\(d.un, privacy: .public) as=\(d.configuration, privacy: .public) marks=\(d.marks.count) citations=\(d.citations.joined(separator: "; "), privacy: .public) dropped=\(d.dropped) ms=\(d.ms)")
        return d
    }

    /// Commercial invoice, packing list, customs declaration and the export filing check for one shipment.
    func buildDocs(_ x: Shipping.Shipment, parcels: [Shipping.Parcel]) -> [ShipDoc] {
        let country = Dock.countryFull(x.country)
        let who = Rules.customers.first { $0.suite == x.suite }
        let consignee = (who.map { $0.name + "\n" } ?? "") + "Suite \(x.suite)\n" + country
        let day = Date().formatted(date: .abbreviated, time: .omitted)
        let ref = "S-\(x.suite)"
        let items = parcels.enumerated().map { n, p -> (Int, Shipping.Parcel, Prep) in (n + 1, p, prepState(p)) }
        func lb(_ p: Shipping.Parcel) -> String { p.stock.weightLb.map { String(format: "%.1f lb", $0) } ?? "to weigh" }
        func hs(_ s: Prep) -> String { s.hs6.isEmpty ? "to confirm" : s.hs6 }
        let total = String(format: "%.1f lb", parcels.reduce(0) { $0 + ($1.stock.weightLb ?? 0) })

        var inv = ShipDoc(id: ref + "-invoice", title: "Commercial invoice", note: "\(items.count) line\(items.count == 1 ? "" : "s")" + (items.allSatisfy { values[$0.1.rid] != nil } ? " · values as declared" : " · value left for the shipper"), ref: ref, date: day)
        inv.boxes = [["Shipper / exporter", Self.demoShipper], ["Consignee", consignee], ["Country of destination", country], ["Total gross weight", total]]
        inv.columns = ["No", "Description of goods", "Qty", "HS code", "Weight", "Unit value", "Total"]
        inv.widths = [0.06, 0.38, 0.07, 0.14, 0.13, 0.11, 0.11]
        func usd(_ v: Double?) -> String { v.map { String(format: "$%.2f", $0) } ?? "" }
        func value(_ p: Shipping.Parcel) -> Double? { values[p.rid] }
        inv.rows = items.map { n, p, s in ["\(n)", s.goods, "\(s.quantity)", hs(s), lb(p), usd(value(p).map { $0 / Double(max(s.quantity, 1)) }), usd(value(p))] }
        inv.fields = ["Currency and total value", "Country of origin", "Reason for export", "Terms of sale (Incoterms)", "Signature and date"]

        var pack = ShipDoc(id: ref + "-packing", title: "Packing list", note: "how to pack each parcel, labels, pick location", ref: ref, date: day)
        pack.boxes = [["Consignee", consignee], ["Parcels", "\(items.count)"], ["Total gross weight", total], ["Shipper", Self.demoShipper]]
        pack.columns = ["Parcel", "Receipt", "Pick from", "Contents", "Qty", "Weight"]
        pack.widths = [0.09, 0.16, 0.13, 0.40, 0.08, 0.14]
        pack.rows = items.map { n, p, s in ["\(n) of \(items.count)", p.rid, p.stock.code, s.goods, "\(s.quantity)", lb(p)] }
        pack.remarksTitle = "HOW TO PACK"
        pack.remarks = items.map { n, _, s in "Parcel \(n): " + (s.packing.isEmpty ? "standard single-wall box" : s.packing) + (s.labels.isEmpty ? "" : " Labels: " + s.labels.joined(separator: ", ") + ".") }
        pack.fields = ["Packed by", "Checked by"]

        var cus = ShipDoc(id: ref + "-customs", title: "Customs declaration", note: "HS codes with the rulings they came from", ref: ref, date: day)
        cus.boxes = [["Sender", Self.demoShipper], ["Addressee", consignee], ["Country of destination", country], ["Category of item", "Sale of goods  /  Gift  /  Other: ______"]]
        cus.columns = ["No", "Detailed description of contents", "Qty", "Net weight", "Value", "HS tariff no.", "Origin"]
        cus.widths = [0.06, 0.38, 0.07, 0.13, 0.11, 0.14, 0.11]
        cus.rows = items.map { n, p, s in ["\(n)", s.goods, "\(s.quantity)", lb(p), "", hs(s), ""] }
        cus.remarksTitle = "HOW THE HS CODES WERE CLASSIFIED"
        cus.remarks = items.map { n, _, s in "Line \(n): HS \(hs(s))" + (s.usLine.isEmpty ? "" : " from US tariff line \(s.usLine)") + (s.rulings.isEmpty ? "" : ", CBP rulings " + s.rulings.prefix(3).joined(separator: ", ")) + "." }
        cus.fields = ["Total value and currency", "Signature of sender and date"]

        var exp = ShipDoc(id: ref + "-export", title: "Export filing check", note: "export filing decision and destination check per line", ref: ref, date: day)
        exp.boxes = [["Exporter", Self.demoShipper], ["Ultimate consignee", consignee], ["Country of destination", country], ["Port and carrier", "to be filled in"]]
        exp.columns = ["No", "Goods", "HS / Schedule B", "Destination check", "Line value", "EEI needed"]
        exp.widths = [0.06, 0.34, 0.15, 0.19, 0.13, 0.13]
        let d0 = eei[x.suite]
        func needs(_ p: Shipping.Parcel) -> String { value(p).map { $0 > Self.eeiThreshold ? "YES" : "no" } ?? "value needed" }
        exp.rows = items.map { n, p, s in ["\(n)", s.goods, hs(s), s.verdict.isEmpty ? "not checked" : s.verdict, usd(value(p)), needs(p)] }
        exp.remarksTitle = "RULE (UNITED STATES)"
        let overLines = items.filter { (value($0.1) ?? 0) > Self.eeiThreshold }
        var decision = ["Electronic Export Information (EEI) is filed in AES when one Schedule B line is worth more than USD 2,500, or when the goods need an export licence."]
        if !overLines.isEmpty {
            decision.append("Line \(overLines.map { "\($0.0)" }.joined(separator: ", ")) over USD 2,500: an export filing is needed. "
                            + (d0?.prepared == true ? "Prepared by \(d0!.by): see the document \"AES export filing (EEI)\"." : "NEEDED: COULD NOT PREPARE (no answer from Gemini). RETRY."))
        } else if items.allSatisfy({ value($0.1) != nil }) {
            decision.append("No line is over USD 2,500: no EEI for value. Exemption citation: NOEEI 30.37(a).")
        } else {
            decision.append("Enter the declared value per line to decide.")
        }
        exp.remarks = decision + items.compactMap { (n, _, s) -> String? in s.verdictNote.isEmpty ? nil : "Line \(n): \(s.verdictNote)" }
        exp.fields = ["ITN or exemption citation", "Filed by and date"]
        var out = [inv, pack, cus, exp]
        if !overLines.isEmpty {
            let d = eei[x.suite]
            func sug(_ v: String?) -> String { (v ?? "").isEmpty ? "to fill in" : v! + " (suggested, confirm)" }
            let ready = d?.prepared == true
            var e = ShipDoc(id: ref + "-eei", title: "AES export filing (EEI)", note: ready ? "prepared for ACE AESDirect · not filed" : "needed · could not prepare, retry", ref: ref, date: day)
            e.boxes = [["U.S. Principal Party in Interest (USPPI)", Self.demoShipper + "\nEIN: to fill in"], ["Ultimate consignee", consignee],
                       ["Country of ultimate destination", country], ["Date of export · Mode of transport", "\(day) · to fill in (air / vessel)"],
                       ["Export information code", sug(d?.exportInfoCode)], ["Licence code", sug(d?.licenseCode)],
                       ["ITN", "__________________  issued by AES when filed"], ["Status", ready ? "PREPARED FOR FILING IN ACE AESDIRECT. NOT FILED." : "NEEDED: COULD NOT PREPARE. RETRY. NOT FILED."]]
            e.columns = ["Line", "Schedule B / HTS", "Commodity description", "Qty", "Shipping weight", "Value (USD)", "D/F"]
            e.widths = [0.07, 0.15, 0.34, 0.07, 0.14, 0.13, 0.10]
            e.rows = overLines.map { n, p, s in ["\(n)", s.usLine.isEmpty ? hs(s) : s.usLine, s.goods, "\(s.quantity)", lb(p), usd(value(p)), (d?.origin ?? "").isEmpty ? "?" : d!.origin] }
            e.remarksTitle = "HOW THIS WAS PREPARED"
            e.remarks = ["Why this filing: the lines listed are each worth more than USD 2,500 (the app's rule)." + (ready ? " Rule cited by the model: \(d!.citation) (confirm)." : ""),
                         "Description, quantity and tariff number come from the shipment prep (Gemini through Firebase AI Logic, checked against the tariff rulings).",
                         ready ? "Codes suggested by \(d!.by)" + (d!.note.isEmpty ? "." : ": \(d!.note)") : "Gemini did not answer: the codes are left to fill in. Retry when the connection is back.",
                         "This app does not file with AES and cannot issue an ITN. Demo data: not a real company, EIN or filing."]
            e.fields = ["Filed in AESDirect by", "ITN and date"]
            out.append(e)
        }
        let dgItems = items.filter { $0.2.dg != nil }
        if let first = dgItems.first {
            func c(_ v: String) -> String { v.isEmpty ? "to fill in" : v == "to confirm" ? v : v + " (confirm)" }
            var g = ShipDoc(id: ref + "-dg", title: "Dangerous goods sheet · lithium batteries", note: "UN number, packing, marks · draft, the shipper confirms", ref: ref, date: day)
            g.boxes = [["Shipper", Self.demoShipper], ["Consignee", consignee], ["Country of destination", country],
                       ["Status", "DRAFT. The shipper confirms every item. Carrier rules vary."]]
            g.columns = ["Parcel", "Goods", "UN number", "Shipped as", "Marks and labels needed"]
            g.widths = [0.09, 0.29, 0.14, 0.17, 0.31]
            g.rows = dgItems.map { n, _, s in ["\(n)", s.goods, c(s.dg!.un), c(s.dg!.configuration), s.dg!.marks.isEmpty ? "to fill in" : s.dg!.marks.map { $0 + " (confirm)" }.joined(separator: "; ")] }
            g.remarksTitle = "HOW TO PACK, LIMITS AND THE RULES RELIED ON"
            g.remarks = dgItems.flatMap { n, _, s -> [String] in
                let d = s.dg!
                return ["Parcel \(n), packing (confirm): " + (d.packing.isEmpty ? "to fill in" : d.packing),
                        "Parcel \(n), limits (confirm): " + (d.limits.isEmpty ? "to fill in" : d.limits),
                        "Parcel \(n), rules cited (confirm): " + (d.citations.isEmpty ? "to fill in" : d.citations.joined(separator: "; "))]
            } + [(first.2.dg!.by.isEmpty ? "No model draft: the sheet is left to fill in." : "Drafted by \(first.2.dg!.by) from the contents photo. Rules and marks are limited to a fixed list in the app; anything else the model wrote is not shown."),
                 "A damaged or defective lithium battery must not be shipped by air."]
            g.fields = ["Watt-hour rating or lithium content", "Phone number on the lithium battery mark", "Checked by and date"]
            g.mark = first.2.dg!.un; g.photoRid = first.1.rid
            out.append(g)
        }
        return out
    }

    /// Print on the warehouse network: AirPrint needs the local network only, no internet.
    func printDocs(_ list: [ShipDoc], suite: String) {
        let c = UIPrintInteractionController.shared
        let info = UIPrintInfo(dictionary: nil)
        info.jobName = "FireDock \(suite) · \(list.count == 1 ? list[0].title : "\(list.count) documents")"
        info.outputType = .grayscale
        c.printInfo = info
        c.printingItems = list.compactMap { DocPrint.image($0) }
        // A printer chosen in Settings: straight to it, no sheet.
        if let url = PrinterChoice.shared.url {
            log.notice("[Dock] print to the chosen printer suite=\(suite, privacy: .public) docs=\(list.count)")
            c.print(to: UIPrinter(url: url)) { [weak self] _, done, err in
                log.notice("[Dock] print to printer completed=\(done) error=\(err?.localizedDescription ?? "none", privacy: .public)")
                self?.printNote[suite] = done ? "Sent to \(PrinterChoice.shared.name ?? "the printer") on the warehouse network" : "The printer did not take the job: \(err?.localizedDescription ?? "not reachable")"
            }
            return
        }
        log.notice("[Dock] print sheet opened suite=\(suite, privacy: .public) docs=\(list.count)")
        c.present(animated: true) { [weak self] _, done, err in
            log.notice("[Dock] print sheet closed completed=\(done) error=\(err?.localizedDescription ?? "none", privacy: .public)")
            if done { self?.printNote[suite] = "Sent to the printer on the warehouse network" }
        }
    }

    /// Queue the documents in Firestore for the warehouse's print station. With no connection the write waits on the
    /// device and syncs when the connection is back.
    func queuePrint(_ x: Shipping.Shipment) {
        guard let list = docs[x.suite], !list.isEmpty else { return }
        let iso = ISO8601DateFormatter(); iso.timeZone = TimeZone(identifier: "UTC")
        let at = iso.string(from: Date())
        for (i, p) in x.parcels.enumerated() {
            var f: [String: Any] = ["print_status": "queued", "print_queued_at": at, "print_docs": list.map(\.title)]
            if i == 0 {
                let name = Rules.customers.first { $0.suite == x.suite }?.name ?? ""
                f["shipment_docs"] = list.map { ["title": $0.title, "text": name.isEmpty ? $0.text : $0.text.replacingOccurrences(of: name, with: "(name on file)")] }
            }
            Cloud.updateReceipt(id: p.rid, f)
        }
        if let first = list.first {
            let name = Rules.customers.first { $0.suite == x.suite }?.name ?? ""
            let queued = name.isEmpty ? first.text : first.text.replacingOccurrences(of: name, with: "(name on file)")
            let line = queued.split(separator: "\n").first { $0.hasPrefix("Consignee") }.map(String.init) ?? "-"
            log.notice("[Dock] print queued consignee line as written to Firestore: \(line, privacy: .public) (customer name present: \(!name.isEmpty && queued.contains(name)))")
        }
        printNote[x.suite] = Cloud.enabled ? "Queued in Firestore for the print station · \(list.count) documents" : "Kept on this device: no Firebase configured"
        log.notice("[Dock] print queued in Firestore suite=\(x.suite, privacy: .public) docs=\(list.count) receipts=\(x.parcels.count)")
    }
}

/// A document as a US Letter page image for the print sheet (the same view that is shown on screen).
@MainActor
enum DocPrint {
    static func image(_ d: ShipDoc) -> UIImage? {
        let r = ImageRenderer(content: DocPage(doc: d, width: 612))
        r.scale = 3
        return r.uiImage
    }
}

/// The form itself: white page, title bar, party boxes, ruled table, remarks, lines to fill in. `width` is the page
/// width in points; everything scales from it (612 = US Letter).
struct DocPage: View {
    let doc: ShipDoc
    let width: CGFloat
    private var k: CGFloat { width / 612 }
    private var inner: CGFloat { width - 2 * 30 * k }
    private let rule = Color.black.opacity(0.55)

    func cell(_ t: String, _ w: CGFloat, head: Bool = false) -> some View {
        Text(t).font(.system(size: (head ? 7.5 : 8.5) * k, weight: head ? .heavy : .regular))
            .frame(width: w - 8 * k, alignment: .leading).padding(.horizontal, 4 * k).padding(.vertical, 5 * k)
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .background(head ? Color(white: 0.87) : Color.white)
            .overlay(Rectangle().stroke(rule, lineWidth: 0.6 * k))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9 * k) {
            HStack(alignment: .bottom) {
                Text(doc.title.uppercased()).font(.system(size: 19 * k, weight: .heavy)).tracking(0.5 * k)
                Spacer()
                VStack(alignment: .trailing, spacing: 1 * k) {
                    Text("Reference  \(doc.ref)").font(.system(size: 8.5 * k, weight: .semibold, design: .monospaced))
                    Text("Date  \(doc.date)").font(.system(size: 8.5 * k, design: .monospaced))
                }
            }
            Rectangle().fill(.black).frame(height: 2 * k)
            // parties and facts, two boxes per row
            VStack(spacing: 0) {
                ForEach(Array(stride(from: 0, to: doc.boxes.count, by: 2)), id: \.self) { i in
                    HStack(spacing: 0) {
                        ForEach(i ..< min(i + 2, doc.boxes.count), id: \.self) { j in
                            VStack(alignment: .leading, spacing: 2 * k) {
                                Text(doc.boxes[j][0].uppercased()).font(.system(size: 6.5 * k, weight: .heavy)).foregroundStyle(Color(white: 0.35))
                                Text(doc.boxes[j][1]).font(.system(size: 9 * k)).fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(6 * k).frame(width: inner / 2, alignment: .topLeading).frame(maxHeight: .infinity, alignment: .topLeading)
                            .overlay(Rectangle().stroke(rule, lineWidth: 0.6 * k))
                        }
                    }.fixedSize(horizontal: false, vertical: true)
                }
            }
            // the table
            VStack(spacing: 0) {
                HStack(spacing: 0) { ForEach(doc.columns.indices, id: \.self) { c in cell(doc.columns[c].uppercased(), inner * doc.widths[c], head: true) } }
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(doc.rows.indices, id: \.self) { r in
                    HStack(spacing: 0) { ForEach(doc.columns.indices, id: \.self) { c in cell(c < doc.rows[r].count ? doc.rows[r][c] : "", inner * doc.widths[c]) } }
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !doc.remarks.isEmpty {
                VStack(alignment: .leading, spacing: 3 * k) {
                    Text(doc.remarksTitle).font(.system(size: 6.5 * k, weight: .heavy)).foregroundStyle(Color(white: 0.35))
                    ForEach(doc.remarks, id: \.self) { t in Text(t).font(.system(size: 8.5 * k)).fixedSize(horizontal: false, vertical: true) }
                }
                .padding(6 * k).frame(width: inner, alignment: .leading).overlay(Rectangle().stroke(rule, lineWidth: 0.6 * k))
            }
            if !doc.mark.isEmpty {
                HStack(alignment: .top, spacing: 14 * k) {
                    VStack(alignment: .leading, spacing: 3 * k) {
                        LithiumMark(un: doc.mark, k: k)
                        Text("Lithium battery mark (drawing for reference)").font(.system(size: 6.5 * k)).foregroundStyle(Color(white: 0.4))
                    }
                    if let photo = UIImage(contentsOfFile: ContentsStore.folder.appendingPathComponent(doc.photoRid + ".jpg").path) {
                        VStack(alignment: .leading, spacing: 3 * k) {
                            Image(uiImage: photo).resizable().scaledToFit().frame(height: 110 * k).overlay(Rectangle().stroke(rule, lineWidth: 0.6 * k))
                            Text("Parcel photo taken at receiving · \(doc.photoRid)").font(.system(size: 6.5 * k)).foregroundStyle(Color(white: 0.4))
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 11 * k) {
                ForEach(doc.fields, id: \.self) { f in
                    HStack(alignment: .bottom, spacing: 6 * k) {
                        Text(f).font(.system(size: 8.5 * k, weight: .semibold)).fixedSize()
                        Rectangle().fill(rule).frame(height: 0.7 * k)
                    }
                }
            }.padding(.top, 6 * k)
            Spacer(minLength: 0)
            Text("Draft prepared by FireDock with Firebase AI Logic · demo data · the shipper checks and signs · \(doc.id)")
                .font(.system(size: 6.5 * k)).foregroundStyle(Color(white: 0.4))
        }
        .padding(30 * k)
        .frame(width: width, height: width * 792 / 612, alignment: .topLeading)
        .background(.white)
        .foregroundStyle(.black)
        .environment(\.colorScheme, .light)
    }
}

/// The lithium battery mark, drawn here for reference on the sheet: red hatched border, the battery group symbol, the UN
/// number, a line for the phone number. The mark put on the parcel is the printed one at regulation size.
struct LithiumMark: View {
    let un: String
    let k: CGFloat
    var body: some View {
        VStack(spacing: 4 * k) {
            HStack(alignment: .bottom, spacing: 5 * k) {
                ForEach(0 ..< 3, id: \.self) { i in
                    VStack(spacing: 0) {
                        Rectangle().fill(Color.black).frame(width: 6 * k, height: 3 * k)
                        RoundedRectangle(cornerRadius: 2 * k).stroke(Color.black, lineWidth: 1.6 * k).frame(width: 14 * k, height: 26 * k)
                            .overlay { if i == 2 { Image(systemName: "bolt.fill").font(.system(size: 11 * k)).foregroundStyle(Color.black) } }
                    }
                }
                Image(systemName: "flame.fill").font(.system(size: 24 * k)).foregroundStyle(Color.black)
            }
            Text(un.hasPrefix("UN") ? un : "UN ____").font(.system(size: 14 * k, weight: .heavy)).foregroundStyle(Color.black)
            Text("phone: ______________").font(.system(size: 6 * k)).foregroundStyle(Color.black)
        }
        .frame(width: 124 * k, height: 110 * k)
        .background(Color.white)
        .overlay(Rectangle().strokeBorder(Color(red: 0.84, green: 0.12, blue: 0.14), style: StrokeStyle(lineWidth: 6 * k, dash: [5 * k, 5 * k])))
    }
}

/// A document on screen, as the sheet of paper that will be printed.
struct DocSheet: View {
    let doc: ShipDoc
    let onPrint: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ScrollView {
                    DocPage(doc: doc, width: max(200, geo.size.width - 20))
                        .clipShape(.rect(cornerRadius: 4)).shadow(radius: 6).padding(10)
                }
            }
            .background(Color(white: 0.16))
            .navigationTitle(doc.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { Button { onPrint() } label: { Label("Print", systemImage: "printer.fill") } }
            }
        }
    }
}

/// The contents frames, kept on the station at full working size until shipment prep sends them to Gemini.
enum ContentsStore {
    static var folder: URL {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("contents", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    @MainActor static func save(rid: String, photo: UIImage) {
        guard let cg = photo.uprightCG(maxSide: 1280) else { return }
        let url = folder.appendingPathComponent(rid + ".jpg")
        Task.detached(priority: .utility) {
            if let d = UIImage(cgImage: cg).jpegData(compressionQuality: 0.8) {
                try? d.write(to: url, options: .atomic)
                log.notice("[Dock] contents photo \(rid, privacy: .public) kept on the station, \(d.count / 1024) KB")
            }
        }
    }
    /// The frame saved at receiving; if this device did not receive the parcel, the thumbnail from Firestore.
    @MainActor static func load(rid: String) async -> CGImage? {
        if let img = UIImage(contentsOfFile: folder.appendingPathComponent(rid + ".jpg").path), let cg = img.uprightCG(maxSide: 1280) { return cg }
        if let e = Photos.shared.cache[rid] { return e.image.cgImage }
        guard Cloud.enabled, let snap = try? await WarehouseLink.col("photos").document(rid).getDocument(),
              let jpg = snap.data()?["jpg"] as? String, let d = Data(base64Encoded: jpg), let img = UIImage(data: d) else { return nil }
        return img.cgImage
    }
}

// MARK: - Receiving station screen

/// FireDock look: black, the system's own type, one accent. No outlined boxes, no monospace.
enum Theme {
    static let accent = Color(hex: 0xFF5A1F)
    static let card = Color(white: 0.11)
    static let fill = Color(white: 0.17)
}

struct StationView: View {
    let dock: Dock
    @State private var st = Station.shared
    @State private var showCamera = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    header
                    cameraFrame
                    stage(1, "LABEL", done: st.label != nil, active: st.phase == .label) { labelStage }
                    stage(2, "PARCEL", done: st.contentsPhoto != nil, active: st.phase == .label && st.label != nil) { contentsStage }
                    stage(3, "LOCATION", done: st.decision != nil, active: st.phase == .placing) { locationStage }
                    if let e = st.error { Text(e).font(.footnote).foregroundStyle(Theme.accent).frame(maxWidth: .infinity, alignment: .leading) }
                    controls
                }
                .padding(14)
            }
            .task { st.dock = dock }
            .navigationTitle("Receiving")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if st.phase != .waiting { Button { st.reset() } label: { Image(systemName: "arrow.counterclockwise") }.accessibilityLabel("Start over") }
                }
            }
            .sheet(isPresented: $showCamera) { CameraPicker { img in st.frame(img) }.ignoresSafeArea() }
            .sensoryFeedback(.success, trigger: st.savedCount)
        }
    }

    var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "video.fill").font(.title3).foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(st.stationName) · Overhead camera").font(.subheadline.weight(.semibold))
                Text("On device only · Firebase AI Logic").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                Text("\(st.cloudCallsAtReceiving)").font(.title2.monospacedDigit().weight(.heavy)).foregroundStyle(st.cloudCallsAtReceiving == 0 ? .green : .orange)
                Text("sent to cloud").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(14).background(Theme.card, in: .rect(cornerRadius: 16))
    }

    /// What the overhead camera sees: the label frame, then the contents frame.
    var cameraFrame: some View {
        let photo = st.contentsPhoto ?? st.labelPhoto
        return ZStack {
            RoundedRectangle(cornerRadius: 20).fill(Theme.card)
            if let photo {
                Image(uiImage: photo).resizable().scaledToFit().clipShape(.rect(cornerRadius: 20))
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "shippingbox").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text("Place the parcel under the camera, label up").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            // viewfinder corners
            GeometryReader { g in
                let w = g.size.width, h = g.size.height, L: CGFloat = 26, m: CGFloat = 10
                Path { p in
                    let corners: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [(m, m, 1, 1), (w - m, m, -1, 1), (m, h - m, 1, -1), (w - m, h - m, -1, -1)]
                    for (x, y, dx, dy) in corners {
                        p.move(to: CGPoint(x: x + L * dx, y: y)); p.addLine(to: CGPoint(x: x, y: y)); p.addLine(to: CGPoint(x: x, y: y + L * dy))
                    }
                }.stroke(Color.white.opacity(0.85), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
            VStack {
                HStack {
                    Text(st.contentsPhoto != nil ? "2 · Parcel" : st.labelPhoto != nil ? "1 · Label" : "Live")
                        .font(.caption.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 4).background(.black.opacity(0.7), in: .capsule)
                    Spacer()
                    if let b = st.busy {
                        HStack(spacing: 6) { ProgressView().controlSize(.small).tint(.white); Text(b).font(.caption2.weight(.semibold)) }
                            .padding(.horizontal, 8).padding(.vertical, 4).background(.black.opacity(0.7), in: .capsule)
                    }
                }
                Spacer()
            }.padding(16)
        }
        .aspectRatio(16 / 10, contentMode: .fit)
    }

    func stage<V: View>(_ n: Int, _ title: String, done: Bool, active: Bool, @ViewBuilder _ content: () -> V) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(n).circle").font(.title2)
                .foregroundStyle(done ? Color.green : active ? Color.white : Color(white: 0.35))
            VStack(alignment: .leading, spacing: 4) {
                Text(title.capitalized).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                content()
            }
            Spacer(minLength: 0)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: .rect(cornerRadius: 16))
    }

    func deviceTag(_ ms: Int?) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "cpu.fill").font(.system(size: 9, weight: .bold))
            Text("On device · Firebase AI Logic" + (ms.map { " · " + String(format: "%.1f s", Double($0) / 1000) } ?? "")).font(.system(size: 10, weight: .bold))
        }.foregroundStyle(.secondary)
    }

    @ViewBuilder var labelStage: some View {
        if let l = st.label {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(l.read.suite.isEmpty ? "No suite" : l.read.suite).font(.title3.weight(.heavy))
                Text(st.known ? st.shortName : "not on file").font(.subheadline.weight(.semibold)).foregroundStyle(st.known ? Color.primary : Color.orange)
                if let c = st.customer?.country { Text("→ " + Dock.countryFull(c)).font(.subheadline).foregroundStyle(.secondary) }
            }
            Text([l.read.carrier, l.read.tracking.isEmpty ? "" : "…" + String(l.read.tracking.suffix(6)), l.read.weight].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
            deviceTag(l.ms)
        } else {
            Text("Customer, carrier, tracking and weight, read on this device.").font(.subheadline).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder var contentsStage: some View {
        if st.contentsPhoto != nil {
            if let s = st.look {
                Label(s.title, systemImage: s.damaged ? "exclamationmark.triangle.fill" : s.battery ? "battery.100percent.bolt" : "checkmark.shield.fill")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(s.damaged || s.battery ? Theme.accent : Color.primary)
                Text(s.reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if s.source != "none" { deviceTag(s.ms) }
            } else {
                Text("Photo saved with the receipt").font(.subheadline.weight(.semibold))
            }
        } else {
            Text("Put the parcel under the camera. Local AI checks it for damage and battery marks.").font(.subheadline).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder var locationStage: some View {
        if let d = st.decision {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(d.code).font(.system(size: 44, weight: .heavy, design: .rounded)).foregroundStyle(.white).minimumScaleFactor(0.5).lineLimit(1)
                Text(d.zone.name).font(.subheadline.weight(.semibold))
            }
            Text(d.why.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            if d.by == .onDevice { deviceTag(d.ms) } else { Text("Set by the safety limits").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary) }
        } else {
            Text("The on-device model picks the zone. The free cell comes from live inventory.").font(.subheadline).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder var controls: some View {
        if st.phase == .stored, let s = st.saved {
            VStack(spacing: 6) {
                Label("\(s.rid) stored at \(s.code)", systemImage: "checkmark.seal.fill").font(.headline).foregroundStyle(.green)
                Text(String(format: "%.0f s at the station · contents wait for shipment prep", s.seconds)).font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity).padding(.vertical, 6)
            Button { st.reset() } label: { Label("Next parcel", systemImage: "arrow.right") }.buttonStyle(BigButton())
        } else if st.decision != nil {
            HStack(spacing: 10) {
                Button { st.toggleDamaged() } label: { Label(st.damaged ? "Damaged" : "Mark damaged", systemImage: "exclamationmark.triangle") }
                    .buttonStyle(BigButton(prominent: st.damaged))
                Button { st.store() } label: { Label("Store", systemImage: "checkmark.circle.fill") }.buttonStyle(BigButton())
            }
        } else {
            Button { showCamera = true } label: { Label(st.label == nil ? "Capture label" : "Capture parcel", systemImage: "camera.fill") }
                .buttonStyle(BigButton()).disabled(st.busy != nil)
        }
        Text("\(dock.received.today.count) parcels received today").font(.caption2).foregroundStyle(.secondary)
    }
}

// MARK: - Shipment prep screen

struct PrepView: View {
    let dock: Dock
    @State private var st = Station.shared

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 12) {
                        header.id("top")
                        if let done = st.shipped {
                            VStack(spacing: 10) {
                                Image(systemName: "checkmark.seal.fill").font(.system(size: 64)).foregroundStyle(.green)
                                Text("Shipped").font(.title2.weight(.heavy))
                                Text(done).font(.headline)
                                Text("Receipts marked shipped in Firestore").font(.caption).foregroundStyle(.secondary)
                                Button { st.shipped = nil } label: { Label("Next shipment", systemImage: "arrow.right") }.buttonStyle(BigButton())
                            }.frame(maxWidth: .infinity).padding(.vertical, 20).card().id("shipped")
                        } else if let x = st.shipment(dock) {
                            shipmentCard(x)
                            ForEach(x.parcels) { p in parcelRow(p).id(p.rid) }
                            if let items = st.checklist[x.suite], !items.isEmpty { checklistCard(items, x).id("checklist") }
                            if let list = st.docs[x.suite] { docsCard(list, x).id("paper") }
                            if st.allReady(x) { pickCard(x).id("pick") }
                        } else {
                            ContentUnavailableView("No shipment waiting", systemImage: "shippingbox", description: Text("Parcels received at the station show up here by customer."))
                        }
                    }
                    .padding(14)
                }
                .onChange(of: dock.scrollTo) { _, id in if let id { withAnimation(.easeInOut(duration: 0.6)) { proxy.scrollTo(id, anchor: .top) }; dock.scrollTo = nil } }
            }
            .navigationTitle("Shipment prep")
            .navigationBarTitleDisplayMode(.inline)
            .sensoryFeedback(.success, trigger: dock.shippedCount)
        }
    }

    var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "cloud.fill").font(.title3).foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("Shipment prep · Cloud").font(.subheadline.weight(.semibold))
                Text("Gemini · Firebase AI Logic reads the saved contents photos").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(14).background(Theme.card, in: .rect(cornerRadius: 16))
    }

    func shipmentCard(_ x: Shipping.Shipment) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(x.suite).font(.title2.weight(.heavy))
                Spacer()
                Text("→ " + Dock.countryFull(x.country)).font(.headline)
            }
            Text("\(x.parcels.count) parcel\(x.parcels.count == 1 ? "" : "s") · " + String(format: "%.0f lb", x.lb) + " · waiting longest").font(.caption).foregroundStyle(.secondary)
            if !st.allReady(x) {
                Button { Task { await st.prepare(x) } } label: {
                    Label(st.prepping ? "Gemini is reading the contents…" : "Prepare shipment", systemImage: "wand.and.stars")
                }.buttonStyle(BigButton()).disabled(st.prepping)
            }
        }.card()
    }

    func cloudTag(_ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "cloud.fill").font(.system(size: 9, weight: .bold))
            Text(text).font(.system(size: 10, weight: .bold))
        }.foregroundStyle(Theme.accent)
    }

    func parcelRow(_ p: Shipping.Parcel) -> some View {
        let s = st.prepState(p)
        return HStack(alignment: .top, spacing: 12) {
            ParcelThumb(rid: p.rid, width: 96, height: 72, alwaysTile: true)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(p.stock.code).font(.caption.weight(.bold)).padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(.black).background((Zone(rawValue: p.stock.zone) ?? .shelf).color, in: .rect(cornerRadius: 5))
                    Text(p.rid).font(.caption2).foregroundStyle(.secondary)
                }
                switch s.state {
                case .waiting:
                    Label("Contents photo saved at receiving. Not analysed yet.", systemImage: "clock.fill").font(.caption).foregroundStyle(.secondary)
                case .working:
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text(s.goods.isEmpty ? "Gemini is reading the photo…" : "Finding the harmonized code…").font(.caption) }
                    if !s.goods.isEmpty { Text("\(s.goods) × \(s.quantity)").font(.subheadline.weight(.semibold)) }
                case .failed(let why):
                    Label(why, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(Theme.accent)
                case .ready where s.earlier:
                    Text(s.goods).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                    Text("Prepared earlier").font(.caption).foregroundStyle(.secondary)
                case .ready:
                    Text("\(s.goods) × \(s.quantity)").font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Text("HS " + (s.hs6.isEmpty ? "?" : s.hs6)).font(.subheadline.weight(.heavy)).foregroundStyle(Theme.accent)
                        if s.verdict == "prohibited" || s.verdict == "restricted" { Text(s.verdict.uppercased()).font(.caption2.weight(.heavy)).foregroundStyle(.red) }
                    }
                    if !s.packing.isEmpty { Text(s.packing).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    HStack(spacing: 6) {
                        Text("Declared value").font(.caption).foregroundStyle(.secondary)
                        TextField("USD", value: Binding(get: { st.values[p.rid] }, set: { st.values[p.rid] = $0; if let x = st.shipment(dock) { st.valuesChanged(x) } }), format: .currency(code: "USD"))
                            .keyboardType(.decimalPad).font(.subheadline.weight(.semibold)).frame(maxWidth: 130)
                            .padding(.horizontal, 8).padding(.vertical, 4).background(Theme.fill, in: .rect(cornerRadius: 8))
                        if (st.values[p.rid] ?? 0) > Station.eeiThreshold { Text("over $2,500 · export filing").font(.caption2.weight(.semibold)).foregroundStyle(Theme.accent) }
                    }
                    if let g = s.dg { Text("Lithium battery · " + (g.un.isEmpty ? "dangerous goods sheet to fill in" : g.un + " · dangerous goods sheet drafted")).font(.caption2.weight(.semibold)).foregroundStyle(Theme.accent) }
                    cloudTag("Gemini · Firebase AI Logic · photo " + String(format: "%.1f s", Double(s.inspectMs) / 1000))
                    if s.retrieved > 0 {
                        Text("HS: \(s.retrieved) passages retrieved on the phone in \(s.retrieveMs) ms, Gemini picked" + (s.rulings.first.map { ", ruling \($0)" } ?? ""))
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Spacer(minLength: 0)
        }.card()
    }

    func checklistCard(_ items: [CheckItem], _ x: Shipping.Shipment) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Shipment checklist", systemImage: "checklist").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.accent)
                Spacer()
                Text("\(items.filter(\.done).count) of \(items.count)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            ForEach(items) { i in
                Button { st.tick(x, i) } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: i.done ? "checkmark.circle.fill" : "circle").font(.title3).foregroundStyle(i.done ? Color.green : Color(white: 0.45))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(i.task).font(.subheadline.weight(.semibold)).strikethrough(i.done).multilineTextAlignment(.leading)
                            Text(i.why + (i.by == "rule" ? " · added by rule" : "")).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            cloudTag("Built by Gemini · Firebase AI Logic from contents, destination and customs")
        }.card()
    }

    func docsCard(_ list: [ShipDoc], _ x: Shipping.Shipment) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Documents ready", systemImage: "doc.text.fill").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.accent)
            ForEach(list) { d in
                HStack(spacing: 10) {
                    Image(systemName: "doc.richtext.fill").font(.title3).foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(d.title).font(.subheadline.weight(.semibold))
                        Text(d.note).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button("View") { st.viewing = d }.buttonStyle(.bordered).controlSize(.small)
                    Button { st.printDocs([d], suite: x.suite) } label: { Image(systemName: "printer.fill") }.buttonStyle(.bordered).controlSize(.small)
                        .accessibilityLabel("Print \(d.title)")
                }
            }
            if let d = st.eei[x.suite], d.required, !d.prepared {
                Button { st.retryEEI(x) } label: { Label("Export filing needed · could not prepare · Retry", systemImage: "arrow.clockwise").frame(maxWidth: .infinity, minHeight: 40) }
                    .buttonStyle(.bordered).tint(.orange)
            }
            if st.eei[x.suite]?.prepared == true {
                Button { st.filingFor = x.suite } label: { Label("Practice run: Firebase AI fills the filing form", systemImage: "wand.and.stars").frame(maxWidth: .infinity, minHeight: 40) }
                    .buttonStyle(.bordered)
                    .sheet(isPresented: Binding(get: { st.filingFor == x.suite }, set: { if !$0 { st.filingFor = nil } })) {
                        let f = st.filingData(x)
                        FilingSheet(suite: x.suite, data: f.data, missing: f.missing, lineCount: f.lines, auto: st.filingAuto)
                    }
            }
            HStack(spacing: 10) {
                Button { st.printDocs(list, suite: x.suite) } label: { Label("Print all", systemImage: "printer.fill").frame(maxWidth: .infinity, minHeight: 40) }
                    .buttonStyle(.borderedProminent).tint(.orange)
                Button { st.queuePrint(x) } label: { Label("Print station", systemImage: "icloud.and.arrow.up.fill").frame(maxWidth: .infinity, minHeight: 40) }
                    .buttonStyle(.bordered)
            }
            Text(st.printNote[x.suite] ?? "Print all: a printer on the warehouse network, no internet needed. Print station: queued in Firestore.")
                .font(.caption2).foregroundStyle(st.printNote[x.suite] == nil ? Color.secondary : Color.green).fixedSize(horizontal: false, vertical: true)
        }
        .card()
        .sheet(item: Bindable(st).viewing) { d in DocSheet(doc: d) { st.viewing = nil; DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { st.printDocs([d], suite: x.suite) } } }
    }

    func pickCard(_ x: Shipping.Shipment) -> some View {
        let stops = dock.stops(x), choice = dock.pathChoice(x)
        return VStack(alignment: .leading, spacing: 10) {
            Text(stops.count > 1 ? "Pick path" : "Pick").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            WarehouseMap(occupancy: dock.inventory.perCell, targets: Set(stops.map { Warehouse.cell($0.code) }))
            HStack(spacing: 6) {
                ForEach(Array(stops.enumerated()), id: \.element.id) { i, s in
                    if i > 0 { Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.secondary) }
                    Text(s.code).font(.subheadline.weight(.bold)).padding(.horizontal, 8).padding(.vertical, 4)
                        .foregroundStyle(.black).background((Zone(rawValue: s.zone) ?? .shelf).color, in: .rect(cornerRadius: 6))
                }
            }
            if let c = choice {
                HStack(spacing: 4) {
                    Image(systemName: c.source == .cloud ? "cloud.fill" : "cpu.fill").font(.system(size: 9, weight: .bold))
                    Text((c.source == .cloud ? "Gemini" : "On device") + " · Firebase AI Logic · " + String(format: "%.1f s", Double(c.ms) / 1000) + " · " + c.reason).font(.system(size: 10, weight: .bold))
                }.foregroundStyle(c.source == .cloud ? .orange : .green)
            }
            Button { st.ship(x, dock: dock) } label: { Label("All picked · ship it", systemImage: "checkmark.circle.fill") }.buttonStyle(BigButton())
        }
        .card()
        .task(id: x.suite) { st.requestPath(x, dock: dock) }
    }
}

// MARK: - The site at a glance (Today tab): which model sees what, and when

struct SiteDiagram: View {
    func node(_ icon: String, _ title: String, _ sub: String, _ color: Color) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon).font(.title3).foregroundStyle(color)
            Text(title).font(.system(size: 11, weight: .heavy)).multilineTextAlignment(.center)
            Text(sub).font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 10).padding(.horizontal, 4)
        .background(color.opacity(0.12), in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(color.opacity(0.5), lineWidth: 1))
    }
    var arrow: some View { Image(systemName: "arrow.right").font(.caption.weight(.bold)).foregroundStyle(.secondary) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("HOW THIS SITE RUNS").font(.caption.weight(.heavy)).tracking(0.8).foregroundStyle(.secondary)
            Text("AT RECEIVING · ON DEVICE").font(.system(size: 10, weight: .heavy)).foregroundStyle(.green)
            HStack(spacing: 6) {
                node("video.fill", "Overhead camera", "label + contents frame", .green); arrow
                node("cpu.fill", "On-device model", "reads label, picks location", .green); arrow
                node("square.grid.3x3.fill", "Shelf", "receipt in Firestore", .green)
            }
            Text("AT SHIPMENT PREP · CLOUD").font(.system(size: 10, weight: .heavy)).foregroundStyle(.orange)
            HStack(spacing: 6) {
                node("photo.fill", "Saved contents photo", "no name, no address", .orange); arrow
                node("cloud.fill", "Gemini", "goods, HS code, packing", .orange); arrow
                node("doc.text.fill", "Paperwork", "declaration, pick path", .orange)
            }
            Text("The label is the only thing with a customer's name and address on it, so it is the only thing that never leaves the device.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.card()
    }
}

// MARK: - Demo driver: a whole shift with no taps (DOCK_DEMO_SHIFT_AUTO=1)

extension Station {
    /// Each parcel of the Shift plan goes under the "camera" (label frame, then the contents frame, or the box frame
    /// when the plan has no contents photo), is placed on device and stored. Then shipment prep runs in the cloud.
    func autoShift(dock: Dock, hold: Double, outbound: Bool) async {
        func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        func settle(_ done: @escaping () -> Bool, max: Double = 30) async {
            let t0 = Date()
            while !done() && Date().timeIntervalSince(t0) < max { try? await Task.sleep(for: .milliseconds(150)) }
        }
        var parcels: [(label: String, contents: String?)] = []
        for s in Shift.steps() ?? [] {
            switch s.kind {
            case .label: parcels.append((s.file, nil))
            case .box: if !parcels.isEmpty, parcels[parcels.count - 1].contents == nil { parcels[parcels.count - 1].contents = s.file }
            case .contents: if !parcels.isEmpty { parcels[parcels.count - 1].contents = s.file }
            }
        }
        self.dock = dock
        log.notice("[Dock] station auto shift start parcels=\(parcels.count) hold=\(hold)")
        dock.tab = 0
        for (i, p) in parcels.enumerated() {
            guard let labelImg = Shift.image(p.label) else { log.error("[Dock] station auto: missing \(p.label, privacy: .public)"); continue }
            reset(); await pause(1.2)
            frame(labelImg)
            await settle { self.label != nil || self.error != nil }
            await pause(hold)
            if label == nil { continue }
            if let c = p.contents, let img = Shift.image(c) { frame(img) } else { phase = .contents; place() }
            await settle { self.decision != nil }
            await pause(hold)
            store()
            await pause(hold * 0.8)
            log.notice("[Dock] station auto parcel \(i + 1) stored code=\(self.saved?.code ?? "-", privacy: .public)")
        }
        let firstSuite = ReceivedLog.shared.today.last?.suite
        reset()
        guard outbound else { return }
        await pause(1)
        // the shipment of a customer whose parcel just came in, so the prep runs on a photo saved a minute ago
        focusSuite = ProcessInfo.processInfo.environment["DOCK_DEMO_PREP_SUITE"] ?? firstSuite
        dock.tab = Dock.shipTab
        await pause(hold)
        if let x = shipment(dock) {
            await settle({ !self.prepping }, max: 240)       // the background prep that started when the parcels were stored
            await prepare(x)                                 // does nothing for parcels already prepared
            await pause(hold)
            if checklist[x.suite]?.isEmpty == false {
                dock.scrollTo = "checklist"; await pause(hold + 2)
                for i in (checklist[x.suite] ?? []).prefix(3) { tick(x, i); await pause(0.9) }
                await pause(hold)
            }
            dock.scrollTo = "paper"; await pause(hold + 1)
            if let list = docs[x.suite] {
                viewing = list.first; await pause(hold + 2)                        // the commercial invoice, on screen
                viewing = list.count > 1 ? list[1] : nil; await pause(hold + 1.5)   // the packing list
                if let e = list.first(where: { $0.id.hasSuffix("-eei") }) { viewing = e; await pause(hold + 3.5) }   // the export filing, when a line is over $2,500
                if let g = list.first(where: { $0.id.hasSuffix("-dg") }) { viewing = g; await pause(hold + 3.5) }    // the dangerous goods sheet, when a parcel has lithium batteries
                viewing = nil; await pause(1.2)
                // DOCK_DEMO_FILING=1: the practice run of the filing agent, on the practice form (never ACE)
                if ProcessInfo.processInfo.environment["DOCK_DEMO_FILING"] == "1", eei[x.suite]?.prepared == true {
                    practiceDone = false; filingAuto = true; filingFor = x.suite
                    await settle({ self.practiceDone }, max: 180)
                    await pause(hold + 2)
                    filingFor = nil; filingAuto = false; await pause(1.5)
                }
                printDocs(list, suite: x.suite); await pause(hold + 3)              // the print sheet
                UIPrintInteractionController.shared.dismiss(animated: true); await pause(1.2)
                queuePrint(x); await pause(hold)
            }
            dock.scrollTo = "pick"; await pause(hold + 2)
            if let y = shipment(dock) { ship(y, dock: dock) }
            dock.scrollTo = "top"
            await pause(hold + 2)
        }
        log.notice("[Dock] station auto shift done")
    }
}
