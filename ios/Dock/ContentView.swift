import SwiftUI
import FoundationModels

// MARK: - Receiving flow model

@MainActor
@Observable
final class Dock {
    enum Step: Int, CaseIterable, Hashable {
        case scan, inspect, putAway, done
        var title: String { ["Scan label", "Inspect", "Put away", "Done"][rawValue] }
    }
    struct Saved: Hashable { let rid: String; let code: String; let zone: Zone }

    var step: Step = .scan
    var labelPhoto: UIImage?
    var packagePhoto: UIImage?
    var busy: String?
    var error: String?

    var label: LabelResult?
    var match: Rules.Match = .unknown
    var why: [String] = []
    var inspection: InspectResult?
    var inspectFailed = false
    var hts: [HtsCandidate]?      // nil = not asked / unreachable
    var htsPick: HtsCandidate?
    var htsTried = false
    var htsAgrees = false
    var htsRag: RagTrace?         // what the HTS RAG did (retrieve on device, generate in the cloud or on device)
    var markedDamaged = false     // worker override ("damaged" by voice or button)
    var damageNote = ""
    var location: Warehouse.Decision?
    var rid = ""
    var receivingImage: UIImage?
    var saved: Saved?
    var savedCount = 0            // haptic trigger
    var queued: [CGImage] = []
    // Opened box: a sealed box whose contents could not be told from the outside, then a photo of the goods inside.
    var boxPhoto: UIImage?           // the box as received, kept once the contents photo replaces packagePhoto
    var boxCheck: InspectResult?     // its inspection: damage grade, damage notes and size come from here
    var contentsMode = false         // the next Inspect photo shows the goods out of the box
    var contentsCheck = false        // the current inspection came from a contents photo

    /// The kind of small business this phone is set up for: its own area names, wording, and whether customs applies.
    var business: Business = Business.current { didSet { Business.current = business; aiPlace = nil; placeAsked = "" } }
    var pickingBusiness = false
    /// Demo: scroll the Receive screen to a card ("customs", "paper", "labels", "claim", "top").
    var scrollTo: String?
    /// The delivery is expected here: a forwarder needs the customer's suite on file; any other business owns its deliveries.
    var known: Bool { business.usesSuites ? customer != nil : true }
    /// Damage claim Firebase AI wrote for the current delivery.
    var claim: ClaimResult?
    var claimBusy = false

    var isDamaged: Bool { ["minor_damage", "major_damage"].contains(condition) }

    /// Firebase AI writes the damage claim from the label and the inspection (Gemini online, on-device model offline).
    func draftClaim() async {
        guard let l = label?.read, let i = inspection?.inspection, !claimBusy else { return }
        claimBusy = true
        defer { claimBusy = false }
        let facts = [
            "We are: a small business (" + business.title.lowercased() + ") that received this delivery today.",
            "Carrier: " + l.carrier, "Tracking: " + l.tracking, "Sender: " + l.sender, "Weight on label: " + l.weight,
            "Condition on arrival: " + conditionText(condition).lowercased(),
            "Damage seen in the photo: " + (i.damageNotes.isEmpty ? "see photo" : i.damageNotes),
            "Contents: " + i.contents,
            "Evidence: photo of the box taken at receiving, receipt " + (rid.isEmpty ? lastSavedRid : rid),
        ].joined(separator: "\n")
        if let c = await Claims.draft(facts: facts) {
            claim = c
            log.notice("[Dock] claim source=\(c.source == .cloud ? "cloud" : "on-device", privacy: .public) to=\(c.to, privacy: .public) ask=\(c.ask, privacy: .public) chars=\(c.message.count) ms=\(c.ms)")
            if !rid.isEmpty || !lastSavedRid.isEmpty { Cloud.updateReceipt(id: rid.isEmpty ? lastSavedRid : rid, ["claim": c.text, "claim_source": c.source.stored]) }
        } else { error = "Could not write the claim right now." }
    }

    // Firebase AI's put-away choice for the current parcel facts, and its pick path per shipment
    var aiPlace: PlaceChoice?
    var aiPath: [String: PathChoice] = [:]
    @ObservationIgnored var placeTask: Task<Void, Never>?
    @ObservationIgnored var pathAsked: Set<String> = []

    // voice panel
    var voiceHeard: String?
    var voiceAnswer: String?
    var voiceSource: Source?
    var voiceMs: Int?
    var voiceBusy = false

    let inventory = Inventory.shared
    let received = ReceivedLog.shared
    let speaker = Speaker.shared

    var customer: Rules.Customer? {
        switch match { case .match(let c), .corrected(let c, _), .nameMismatch(let c): c; case .unknown: nil }
    }
    /// Where the item ships: a forwarder reads it from the customer file; any other business picks it.
    var shipTo: String = Business.shipTo { didSet { Business.shipTo = shipTo } }
    var destination: String? { business.usesSuites ? customer?.country : (business.customs ? shipTo : nil) }
    var country: String { destination ?? "unknown" }
    var countryName: String {
        guard let c = destination else { return "UNKNOWN" }
        return Self.countryFull(c).uppercased()
    }
    /// "Marco O." — first name + last initial, never the full name or street.
    var shortName: String {
        let full = customer?.name ?? label?.read.recipient ?? ""
        let parts = full.split(separator: " ").map(String.init)
        guard let first = parts.first else { return "" }
        if parts.count > 1, let i = parts.last?.first { return "\(first) \(i)." }
        return first
    }
    var condition: String { markedDamaged ? "major_damage" : preliminary ? "needs_review" : inspection?.inspection.condition ?? "pending" }
    /// The cloud failed and Apple's on-device model looked instead: its damage grade is not trusted for routing.
    var preliminary: Bool { inspection?.source == .onDevice && inspection?.inspection.condition != "no_parcel" }
    static let preliminaryReason = "preliminary on-device check; cloud re-check queued"
    var pkg: Warehouse.Pkg? {
        var p = inspection.map { Warehouse.Pkg($0.inspection) }
        if preliminary { p?.condition = "needs_review" }
        if markedDamaged { p = p ?? Warehouse.Pkg(); p?.condition = "major_damage" }
        return p
    }
    var shipLabels: [Rules.ShipLabel] {
        guard let i = inspection?.inspection else { return [] }
        return Rules.labels(weight: label?.read.weight ?? "", fragile: label?.read.fragile ?? false, inspection: i)
    }
    /// Black boxes on the receiving label.
    var marks: [String] {
        let t = shipLabels.map(\.title)
        var m: [String] = []
        if t.contains("HEAVY") { m.append("HEAVY") }
        if t.contains(where: { $0.hasPrefix("LITHIUM") }) { m.append("LITHIUM") }
        if t.contains("FRAGILE") { m.append("FRAGILE") }
        if condition == "major_damage" || condition == "minor_damage" { m.append("DAMAGED") }
        if location?.zone == .hold { m.append("HOLD") }
        return m
    }

    // live counters, kept across launches
    var nDevice = 0
    var nCloud = 0
    var nPII = 0
    var nRecv = 0
    var labelMsSum = 0
    var labelMsCount = 0
    var avgLabelRead: String { labelMsCount == 0 ? "–" : String(format: "%.1f s", Double(labelMsSum) / Double(labelMsCount) / 1000) }
    @ObservationIgnored private let ud = UserDefaults.standard

    init() {
        nDevice = ud.integer(forKey: "nDevice"); nCloud = ud.integer(forKey: "nCloud"); nPII = ud.integer(forKey: "nPII"); nRecv = ud.integer(forKey: "nRecv")
        labelMsSum = ud.integer(forKey: "labelMsSum"); labelMsCount = ud.integer(forKey: "labelMsCount")
        Listener.shared.onFinal = { [weak self] text in self?.handleVoice(text) }
    }
    private func persist() {
        ud.set(nDevice, forKey: "nDevice"); ud.set(nCloud, forKey: "nCloud"); ud.set(nPII, forKey: "nPII"); ud.set(nRecv, forKey: "nRecv")
        ud.set(labelMsSum, forKey: "labelMsSum"); ud.set(labelMsCount, forKey: "labelMsCount")
    }
    func bump(_ s: Source, label: Bool) {
        if s == .onDevice { nDevice += 1 } else { nCloud += 1 }
        if label && s == .cloud { nPII += 1 }
        persist()
    }

    /// Re-checked every few seconds: the model can finish downloading while the app is open.
    var deviceModel = Dock.modelStatus()
    var deviceReady = SystemLanguageModel.default.isAvailable
    func watchModel() async {
        while !Task.isCancelled {
            deviceModel = Dock.modelStatus(); deviceReady = SystemLanguageModel.default.isAvailable
            try? await Task.sleep(for: .seconds(3))
        }
    }
    nonisolated static func modelStatus() -> String {
        switch SystemLanguageModel.default.availability {
        case .available: "on-device model ready (Firebase AI Logic)"
        case .unavailable(.appleIntelligenceNotEnabled): "Turn on Apple Intelligence"
        case .unavailable(.modelNotReady): "On-device model downloading"
        case .unavailable(.deviceNotEligible): Cloud.enabled ? "No on-device model · cloud" : "No on-device model"
        default: "On-device model unavailable"
        }
    }

    // MARK: Step 1 · scan label

    /// The worker's own photo: its analysis starts now, and the next voice tool awaits it instead of loading a sample.
    func takeFromCamera(_ img: UIImage) {
        cameraShot = step; cameraShotContents = contentsMode
        take(img)
    }
    @ObservationIgnored var cameraShot: Step?
    @ObservationIgnored var cameraShotContents = false

    func take(_ img: UIImage) {
        guard let cg = img.uprightCG() else { return }
        switch step {
        case .scan: labelPhoto = img; readLabel(cg)
        case .inspect:
            if contentsMode {
                // Keep the box's own inspection the first time; a retaken contents photo keeps the same box.
                if !contentsCheck, boxCheck == nil, inspection != nil { boxPhoto = packagePhoto; boxCheck = inspection }
                packagePhoto = img; inspect(cg, contents: true)
            } else {
                boxPhoto = nil; boxCheck = nil; contentsCheck = false
                packagePhoto = img; inspect(cg)
            }
        default: break
        }
    }

    func readLabel(_ cg: CGImage, forceCloud: Bool = false) {
        busy = forceCloud ? "Re-reading label in the cloud…" : "Reading label on this phone…"; error = nil
        work = Task {
            defer { busy = nil }
            do {
                let t0 = Date()
                var r = try await Engine.readLabelCached(cg, forceCloud: forceCloud)
                log.notice("[Dock] step scan_label ready_in=\(Engine.ms(since: t0)) ms (\(r.ms > Engine.ms(since: t0) + 50 ? "prefetched" : "live", privacy: .public)) model_ms=\(r.ms)")
                var read = r.read
                read.tracking = Rules.fixTracking(carrier: read.carrier, read.tracking)
                match = Rules.matchCustomer(Rules.customers, suite: read.suite, name: read.recipient)
                if case let .corrected(c, _) = match { read.suite = c.suite }
                r = LabelResult(read: read, ms: r.ms, source: r.source, ocr: r.ocr, barcodes: r.barcodes)
                label = r; labelMsSum += r.ms; labelMsCount += 1; bump(r.source, label: true)
                why = Rules.escalations(label: read, match: match, barcodes: r.barcodes)
                // Only a forwarder matches a suite to its customer file; any other business owns what is addressed to it.
                if !business.usesSuites { why.removeAll { $0.contains("suite") } }
                // The suite, never the name, is spoken on the floor.
                let status: String
                switch match { case .match, .corrected: status = "on_file"; case .unknown: status = "not_on_file"; case .nameMismatch: status = "name_mismatch" }
                let extra = why.contains { $0.contains("tracking") || $0.contains("barcode") } ? ["check_label"] : []
                speaker.announce(["suite"] + Speaker.code(read.suite) + [status] + extra,
                                 text: "Suite \(Speaker.spell(read.suite)). " + (why.isEmpty ? "Customer on file." : "Check: " + why.joined(separator: ", ") + "."))
                if why.isEmpty || !Cloud.enabled || r.source == .cloud { step = .inspect }
                // Demo shift: the box photo is taken once this read has finished (busy cleared), like the next shutter press.
                if step == .inspect, Self.demoPackage == "real" {
                    Task { try? await Task.sleep(for: .milliseconds(400)); takeShiftBox() }
                }
            } catch {
                self.error = error.localizedDescription
                speaker.announce(["unreadable"], text: "Label unreadable. Try again.")
            }
        }
    }

    // MARK: Step 2 · inspect

    func inspect(_ cg: CGImage, contents: Bool = false) {
        busy = contents ? "Checking the contents in the cloud…" : "Inspecting in the cloud…"; error = nil; inspectFailed = false
        Task.detached(priority: .utility) { _ = HtsRag.shared }  // build the HTS RAG index while the cloud inspects
        let country = countryFull, t0 = Date()
        let stepName = contents ? "inspect_contents" : "inspect_box"
        work = Task {
            defer { busy = nil; cloudSince = nil }
            do {
                // One request per photo: a prefetch of this photo, if any, is the request we await here.
                let e = try Engine.inspectEntry(cg, country: country, contents: contents)
                cloudSince = e.started
                let r = try await e.value()
                let how = e.reused && e.started < t0 ? "prefetched" : "live"
                log.notice("[Dock] step \(stepName, privacy: .public) ready_in=\(Engine.ms(since: t0)) ms (\(how, privacy: .public)) model_ms=\(r.ms)")
                inspection = contents ? mergeContents(r) : r; contentsCheck = contents; bump(.cloud, label: false)
                FirebaseEvents.shared.add("Gemini \(Cloud.modelName) · Firebase AI Logic · \(contents ? "contents" : "inspect") \(String(format: "%.1f s", Double(r.ms) / 1000))", icon: "cloud.fill")
                announceInspection()
                classifyLater(r.inspection)
            } catch {
                // On the device only when the cloud failed (offline, quota, error or the 20 s budget), never as a second path.
                let cloudErr = error.localizedDescription
                queued.append(cg)
                busy = "Cloud unavailable · checking on this phone…"
                if let r = try? await Engine.inspectOnDevice(cg, country: country, contents: contents) {
                    inspection = contents ? mergeContents(r) : r; contentsCheck = contents; bump(.onDevice, label: false)
                    self.error = "Preliminary on-device check. Cloud check queued: \(cloudErr)"
                    log.notice("[Dock] step \(stepName, privacy: .public) ready_in=\(Engine.ms(since: t0)) ms (device after cloud failure)")
                    announceInspection(offline: true)
                    if preliminary, !rid.isEmpty { startRecheck(cg, rid: rid, contents: contents) }
                    classifyLater(r.inspection)
                } else {
                    inspectFailed = true
                    self.error = "Package check queued: \(cloudErr)"
                    speaker.announce(["inspect_failed"], text: "Could not inspect. Try another photo.")
                }
            }
        }
    }

    /// The HTS line fills in after the card: the RAG never holds up the inspection, the Live reply or put-away.
    func classifyLater(_ i: Inspection) {
        htsWork?.cancel()
        guard business.customs else { return }    // goods stay in the country: no customs code
        let gen = parcelGen
        htsWork = Task {
            let p = await classify(i)
            // Already put away while the HTS was still coming: update that saved receipt.
            if let p, savedGen == gen, !lastSavedRid.isEmpty {
                Cloud.updateReceipt(id: lastSavedRid, ["hts10": p.hts_code, "hts_rulings": p.rulings])
                log.notice("[Dock] receipt \(self.lastSavedRid, privacy: .public) hts10 filled in after put-away: \(p.hts_code, privacy: .public)")
            }
        }
    }
    @ObservationIgnored var htsWork: Task<Void, Never>?
    @ObservationIgnored var lastSavedRid = ""
    @ObservationIgnored var savedGen = -1
    /// When the cloud request for the photo on screen started (prefetch included): the badge clock ticks from here.
    var cloudSince: Date?

    /// condition, marks, then where it goes (same line as the web): "Intact. Heavy. Large box floor, F L, 0 7."
    func announceInspection(offline: Bool = false) {
        guard inspection != nil, label != nil else { return }
        if noParcel {
            location = nil; receivingImage = nil
            speaker.announce(["no_parcel"], text: "No parcel in the photo. Retake the box photo.")
            return
        }
        place()   // preview of the put-away location over the live inventory
        requestPlacement()
        let t = shipLabels.map(\.title)
        var marks: [String] = []
        if t.contains("HEAVY") { marks.append("heavy") }
        if t.contains(where: { $0.hasPrefix("LITHIUM") }) { marks.append("lithium") }
        if t.contains("FRAGILE") { marks.append("fragile") }
        if t.contains("THIS SIDE UP") { marks.append("this_side_up") }
        if preliminary, let l = location {
            // On-device only: no damage grade, no marks; it waits on hold for the cloud.
            announcedCode = l.code
            speaker.announce(["offline", "z_" + l.zone.rawValue] + Speaker.code(l.code),
                             text: "Offline. Checking on this device. \(l.zone.name), \(Speaker.spell(l.code)), until the cloud re-checks it.")
            return
        }
        var ids = (offline ? ["offline"] : []) + [condition] + marks
        var text = (offline ? "Offline. Checking on this device. " : "") + conditionText(condition) + ". "
            + marks.map { $0.replacingOccurrences(of: "_", with: " ") }.joined(separator: ", ")
        if let l = location {
            ids += ["z_" + l.zone.rawValue] + Speaker.code(l.code)
            text += (marks.isEmpty ? "" : ". ") + "\(l.zone.name), \(Speaker.spell(l.code))."
        }
        announcedCode = location?.code
        speaker.announce(ids, text: text)
    }
    @ObservationIgnored private var announcedCode: String?

    func conditionText(_ c: String) -> String {
        switch c {
        case "intact": "Intact"
        case "minor_damage": "Minor damage"
        case "major_damage": "Major damage"
        case "no_parcel": "No parcel in the photo"
        case "needs_review": "Needs review"
        default: "Not inspected"
        }
    }

    /// HTS-10 by RAG: passages retrieved on the phone (CBP rulings + US HTS schedule), Gemini through Firebase AI Logic
    /// (or Apple's on-device model offline) picks one and cites rulings; cross-checked against Gemini's HS-6.
    /// Returns the pick, applied to the screen only if the same parcel is still on it.
    @discardableResult
    func classify(_ i: Inspection) async -> HtsCandidate? {
        let gen = parcelGen, t0 = Date()
        htsLooking = true
        let q = i.customsDescription.isEmpty ? i.contents : i.customsDescription
        let r = await Hts.classify(q, hs6: i.hs6)
        log.notice("[Dock] step hts ready_in=\(Engine.ms(since: t0)) ms (after the card)")
        guard gen == parcelGen else { return r?.lines.first }
        htsLooking = false
        hts = r?.lines; htsAgrees = r?.agrees ?? false; htsTried = true; htsRag = r?.rag
        htsPick = r?.lines.first
        if let t = r?.rag, t.passages > 0 {
            FirebaseEvents.shared.add("RAG · retrieved \(t.passages) passages on device · \(t.retrieveMs) ms", icon: "doc.text.magnifyingglass")
            if t.source == .cloud {
                FirebaseEvents.shared.add("Gemini · Firebase AI Logic picked HTS \(t.pick)" + (t.cited.first.map { " citing \($0)" } ?? "") + " · \(String(format: "%.1f s", Double(t.generateMs) / 1000))", icon: "cloud.fill")
            }
        }
        return r?.lines.first
    }
    /// Bumped by next(): late results of the previous parcel never land on the new one.
    @ObservationIgnored var parcelGen = 0
    var htsLooking = false

    /// One line per RAG step, for the contents card.
    var ragSteps: [String] {
        guard let t = htsRag, t.passages > 0 else { return [] }
        var out = ["Retrieved \(t.passages) passages on device in \(t.retrieveMs) ms"]
        let cite = t.cited.isEmpty ? " (no CBP ruling on file for this line)" : " citing ruling " + t.cited.prefix(2).joined(separator: ", ")
        switch t.source {
        case .cloud?: out.append("Gemini · Firebase AI Logic picked HTS \(t.pick)\(cite)")
        case .onDevice?: out.append("On device · Firebase AI Logic picked HTS \(t.pick)\(cite)")
        case nil: out.append(t.rejected ? "Model's code was not in the passages: rulings classifier top pick \(t.pick)" : "No model: rulings classifier top pick \(t.pick)")
        }
        return out
    }

    /// Goods from the contents photo; damage grade, damage notes and size from the box photo (the box is what gets stored).
    func mergeContents(_ goods: InspectResult) -> InspectResult {
        guard let box = boxCheck?.inspection, goods.inspection.condition != "no_parcel" else { return goods }
        var m = goods.inspection
        let rank = ["intact": 0, "minor_damage": 1, "major_damage": 2]
        let goodsDamaged = m.condition != "intact"
        if (rank[box.condition] ?? 0) >= (rank[m.condition] ?? 0) { m.condition = box.condition }
        m.damageNotes = [box.damageNotes, goodsDamaged ? goods.inspection.damageNotes : ""].filter { !$0.isEmpty }.joined(separator: " · ")
        m.sizeClass = box.sizeClass
        m.photosNeeded = box.photosNeeded || m.photosNeeded
        for h in box.handling where !m.handling.contains(h) { m.handling.append(h) }
        if !box.carrierNotes.isEmpty, box.carrierNotes != m.carrierNotes {
            m.carrierNotes = [box.carrierNotes, m.carrierNotes].filter { !$0.isEmpty }.joined(separator: " ")
        }
        return InspectResult(inspection: m, ms: goods.ms, source: goods.source)
    }

    /// A sealed box with nothing on it that says what is inside: the worker opens it and photographs the goods.
    var contentsUnknown: Bool {
        guard let i = inspection?.inspection, !noParcel else { return false }
        return i.contents.lowercased() == "unknown" || i.customsDescription.lowercased() == "unknown"
    }

    /// The photo shows no box: a stop. No location, no contents, no put-away until the photo is retaken.
    var noParcel: Bool { inspection?.inspection.condition == "no_parcel" && !markedDamaged }
    var canPutAway: Bool { step == .inspect && busy == nil && ((inspection != nil && !noParcel) || (inspection == nil && inspectFailed)) }

    // MARK: Cloud re-check after an on-device fallback

    /// Keep trying the cloud for this photo (5 s, 20 s, 1 min, 2 min, 5 min). The location stays until a person moves it.
    /// After a quota error every queued re-check waits on the one shared pause (CloudQuota: the server's retry delay, else 10 min) without sending
    /// anything; at most 5 real attempts per receipt and 6 pauses, then it gives up and the receipt stays preliminary.
    func startRecheck(_ cg: CGImage, rid: String, contents: Bool = false) {
        let country = countryFull
        log.notice("[Dock] cloud re-check \(rid, privacy: .public) queued")
        Task {
            var attempts = 0, pauses = 0
            for wait in [5.0, 20, 60, 120, 300] {
                try? await Task.sleep(for: .seconds(wait))
                while let until = CloudQuota.pausedUntil {
                    pauses += 1
                    if pauses > 6 { log.error("[Dock] cloud re-check \(rid, privacy: .public) gave up: quota still exhausted"); return }
                    // Spread the queued re-checks after the pause so they do not all fire in the same second.
                    try? await Task.sleep(for: .seconds(until.timeIntervalSinceNow + Double.random(in: 5...60)))
                }
                attempts += 1
                do {
                    let r = try await Engine.inspect(cg, country: country, contents: contents)
                    await recheckDone(rid: rid, contents ? mergeContents(r) : r)
                    return
                } catch {
                    log.notice("[Dock] cloud re-check \(rid, privacy: .public) attempt \(attempts) failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            log.error("[Dock] cloud re-check \(rid, privacy: .public) gave up after \(attempts) attempts")
        }
    }

    private func recheckDone(rid: String, _ r: InspectResult) async {
        let i = r.inspection
        log.notice("[Dock] cloud re-check \(rid, privacy: .public) ok condition=\(i.condition, privacy: .public) contents=\(i.contents, privacy: .public) hs6=\(i.hs6, privacy: .public)")
        bump(.cloud, label: false)
        if self.rid == rid && (step == .inspect || step == .putAway) {
            // Still on screen: replace the preliminary result; the location already chosen stays.
            inspection = r
            if step == .inspect { error = nil }
            await classify(i)
            return
        }
        guard received.all.contains(where: { $0.id == rid }) else { return }
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        Cloud.updateReceipt(id: rid, [
            "condition": i.condition, "contents": i.contents, "customs_description": i.customsDescription, "hs6": i.hs6,
            "size_class": i.sizeClass, "lithium": i.lithium, "destination_verdict": i.destinationVerdict,
            "preliminary": false, "recheck": "cloud", "rechecked_at": iso.string(from: Date()), "package_source": Source.cloud.stored,
        ])
    }

    // MARK: Step 3 · put away

    func goPutAway() {
        guard label != nil, !noParcel else { return }
        if let t = placeTask {   // Firebase AI is still choosing: wait for it (a few seconds at most), then continue
            busy = "Firebase AI is choosing the spot…"
            Task { await t.value; placeTask = nil; busy = nil; goPutAway() }
            return
        }
        if rid.isEmpty { rid = Warehouse.receiptId() }
        place()
        step = .putAway
        if location?.code != announcedCode { announceLocation() }   // already spoken with the inspection unless it moved
    }

    /// Deterministic rules over the live inventory decide the location.
    /// The facts the placement depends on: a new key means a new decision.
    var placeKey: String {
        let p = pkg
        return [String(parcelGen), business.rawValue, known ? "known" : "unknown", p?.condition ?? "", p?.lithium ?? "", (p?.handling ?? []).joined(separator: ","),
                p?.destinationVerdict ?? "", p?.customsDescription ?? "", p?.contents ?? "", p?.sizeClass ?? "", label?.read.weight ?? "",
                markedDamaged ? "damaged" : "", preliminary ? "preliminary" : ""].joined(separator: "|")
    }
    var placeAllowed: Set<Zone> { Warehouse.allowedZones(known: known, pkg: pkg, forceHold: preliminary && !markedDamaged) }

    /// Ask Firebase AI (Gemini online, the on-device model offline) which zone this parcel goes to.
    func requestPlacement() {
        guard label != nil, pkg != nil, !noParcel else { return }
        let key = placeKey
        if aiPlace?.key == key || placeTask != nil && placeAsked == key { return }
        placeTask?.cancel()
        placeAsked = key
        let p = pkg, w = Rules.pounds(label?.read.weight ?? "")
        let desc = (p?.customsDescription.isEmpty == false ? p?.customsDescription : p?.contents) ?? "unknown"
        let verdict = (p?.destinationVerdict ?? "").isEmpty ? "allowed" : (p?.destinationVerdict ?? "")
        let cond = (p?.condition ?? "").replacingOccurrences(of: "_", with: " ") + (markedDamaged ? " (marked damaged by the worker)" : "")
        let weight = w.map { " · \(Int($0.rounded())) lb" } ?? ""
        let lith = (p?.lithium ?? "").isEmpty || p?.lithium == "none" ? "" : " · lithium: " + (p?.lithium ?? "")
        let handling = (p?.handling ?? []).joined(separator: ", ")
        let facts = [
            business.usesSuites ? "Customer on file: " + (customer != nil ? "yes" : "no") : "Delivery addressed to this business: yes · from " + (label?.read.sender ?? "unknown sender"),
            business.customs ? "Destination: " + countryFull + " (" + verdict + ")" : "Destination: stays here",
            "Condition: " + cond,
            "Contents: " + desc,
            "Size: " + (p?.sizeClass ?? "") + weight,
            "Handling: " + handling + lith,
            "Check: " + (preliminary ? "preliminary, not final" : "final"),
        ].joined(separator: "\n")
        placeToken += 1
        let token = placeToken
        placeTask = Task {
            let a = await Placer.decide(key: key, facts: facts)
            guard !Task.isCancelled else { return }
            if placeToken == token { placeTask = nil }
            guard key == placeKey, let a else { return }
            let allowed = placeAllowed
            if allowed.contains(a.zone) {
                aiPlace = a
            } else {
                let list = allowed.map(\.rawValue).sorted().joined(separator: ",")
                log.error("[Dock] placement rejected by the safety limits: zone=\(a.zone.rawValue, privacy: .public) allowed=\(list, privacy: .public)")
            }
            if step == .inspect || step == .putAway {
                let old = location?.code
                place()
                if step == .putAway, location?.code != old { announceLocation() }
            }
        }
    }
    @ObservationIgnored private var placeToken = 0
    @ObservationIgnored private var placeLogged = ""
    @ObservationIgnored private var placeAsked = ""

    private func place() {
        if rid.isEmpty { rid = Warehouse.receiptId() }
        let suite = label?.read.suite ?? ""
        if let a = aiPlace, a.key == placeKey, placeAllowed.contains(a.zone) {
            var d = Warehouse.assign(zone: a.zone, why: [a.reason], suite: suite, inStock: inventory.stock)
            d.by = a.source; d.ms = a.ms
            location = d
            let src = a.source == .cloud ? "cloud" : "on-device", reason = a.reason
            if placeLogged != placeKey + d.code { placeLogged = placeKey + d.code; log.notice("[Dock] placement source=\(src, privacy: .public) zone=\(d.zone.rawValue, privacy: .public) cell=\(d.code, privacy: .public) ms=\(a.ms) reason=\(reason, privacy: .public)") }
        } else {
        location = Warehouse.assignLocation(suite: suite, known: known,
                                            weightLb: Rules.pounds(label?.read.weight ?? ""), pkg: pkg, inStock: inventory.stock,
                                            forceHold: preliminary && !markedDamaged ? Self.preliminaryReason : nil)
        }
        receivingImage = renderReceivingLabel()
        if let l = location { log.notice("[Dock] put away \(self.rid, privacy: .public) -> \(l.code, privacy: .public) (\(l.why.joined(separator: "; "), privacy: .public))") }
    }

    func announceLocation() {
        guard let l = location else { return }
        announcedCode = l.code
        speaker.announce(["z_" + l.zone.rawValue] + Speaker.code(l.code), text: "\(l.zone.name), \(Speaker.spell(l.code)).")
    }

    func markDamaged() {
        guard step == .inspect || step == .putAway, label != nil else { speaker.announce(["show_parcel"], text: "Show me the parcel."); return }
        markedDamaged = true
        place()
        requestPlacement()
        guard let l = location else { return }
        announcedCode = l.code
        speaker.announce(["marked_damaged", "z_" + l.zone.rawValue] + Speaker.code(l.code),
                         text: "Marked damaged. \(l.zone.name), \(Speaker.spell(l.code)).")
    }

    func confirm() {
        guard step == .putAway, let loc = location, let l = label?.read else { speaker.announce(["nothing_to_put"], text: "Nothing to put away yet."); return }
        let p = inspection?.inspection
        let weightLb: Any = Rules.pounds(l.weight).map { ($0 * 10).rounded() / 10 as Any } ?? NSNull()
        var doc: [String: Any] = [
            "rid": rid, "suite": l.suite, "carrier": l.carrier, "tracking": l.tracking,
            "weight_lb": weightLb,
            "label_source": label?.source.stored ?? "", "package_source": inspection?.source.stored ?? "",
            "condition": condition, "contents": p?.contents ?? "", "customs_description": p?.customsDescription ?? "",
            "quantity": p?.quantity ?? 0, "size_class": p?.sizeClass ?? "", "lithium": p?.lithium ?? "",
            "hs6": p?.hs6 ?? "", "handling": p?.handling ?? [],
            "hts10": htsPick?.hts_code ?? "", "hts_agrees_hs6": htsAgrees, "hts_rulings": htsPick?.rulings ?? [], "destination": country,
            "destination_verdict": p?.destinationVerdict ?? "", "labels": shipLabels.map(\.title),
            "location": ["zone": loc.zone.rawValue, "code": loc.code], "status": loc.zone.status, "platform": "ios",
            "placed_by": loc.by?.stored ?? "rules", "business": business.rawValue, "declaration": declaration ?? "",
        ]
        if markedDamaged { doc["damage_marked_by_worker"] = true }
        if !damageNote.isEmpty { doc["damage_note_worker"] = damageNote }
        if let n = p?.damageNotes, !n.isEmpty { doc["damage_notes"] = n }
        if preliminary { doc["preliminary"] = true; doc["preliminary_condition"] = p?.condition ?? ""; doc["recheck"] = "queued" }
        if let plan = packPlan { doc["pack_summary"] = plan.summary; doc["box_type"] = plan.boxType; doc["battery_handling"] = plan.battery }
        // Same as the web: `at` = new Date().toISOString(), `day` = its first 10 chars (UTC); the Today list queries `day`.
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; iso.timeZone = TimeZone(identifier: "UTC")
        let at = iso.string(from: Date())
        doc["at"] = at; doc["day"] = String(at.prefix(10))
        doc["has_photo"] = packagePhoto != nil
        if contentsCheck { doc["contents_photo"] = true; if let b = boxCheck { doc["box_condition"] = b.inspection.condition } }
        Cloud.saveReceipt(id: rid, doc)
        lastSavedRid = rid; savedGen = parcelGen
        if let c = claim { doc["claim"] = c.text; doc["claim_source"] = c.source.stored }
        if let photo = packagePhoto { Photos.shared.save(rid: rid, photo: photo, at: at) }
        inventory.add(id: rid, .init(suite: l.suite, zone: loc.zone.rawValue, code: loc.code, condition: condition,
                                    goods: p.map { $0.customsDescription.isEmpty ? $0.contents : $0.customsDescription },
                                    status: loc.zone.status, destinationVerdict: p?.destinationVerdict, weightLb: weightLb as? Double,
                                    at: at, destination: country))
        received.add(.init(id: rid, suite: l.suite, carrier: l.carrier, trackingTail: String(l.tracking.suffix(6)), zone: loc.zone.rawValue,
                           code: loc.code, condition: condition, labelSource: label?.source.rawValue ?? "",
                           packageSource: inspection?.source.rawValue ?? "", labelMs: label?.ms, at: Date()))
        nRecv += 1; persist()
        saved = Saved(rid: rid, code: loc.code, zone: loc.zone)
        savedCount += 1
        // A saved receipt is final: anything inspected after this is a new parcel with a new id (never overwrite).
        rid = ""
        step = .done
        speaker.announce(["stored"] + Speaker.code(loc.code), text: "Stored. \(Speaker.spell(loc.code)).")
        let token = savedCount
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if step == .done && savedCount == token { next() }
        }
    }

    // MARK: Step 4 · done

    func next() {
        parcelGen += 1; htsLooking = false; cameraShot = nil
        step = .scan; labelPhoto = nil; packagePhoto = nil; label = nil; inspection = nil; inspectFailed = false
        hts = nil; htsPick = nil; htsTried = false; htsAgrees = false; htsRag = nil; why = []; match = .unknown; error = nil
        markedDamaged = false; damageNote = ""; location = nil; rid = ""; receivingImage = nil; announcedCode = nil
        boxPhoto = nil; boxCheck = nil; contentsMode = false; contentsCheck = false
        aiPlace = nil; placeTask?.cancel(); placeTask = nil; placeAsked = ""
        claim = nil
    }

    func cancel() {
        next(); saved = nil
        speaker.announce(["cancel"], text: "Okay.")
    }

    // MARK: Labels

    func renderReceivingLabel() -> UIImage? {
        guard let l = label?.read, let loc = location else { return nil }
        let view = ReceivingLabel(rid: rid, suite: l.suite, name: shortName, country: countryName, code: loc.code, zoneName: loc.zone.name,
                                  carrier: l.carrier, trackingTail: String(l.tracking.suffix(6)), weight: l.weight, date: Date(),
                                  marks: marks, barcode: Barcode.code128(rid, scale: 1))
        let r = ImageRenderer(content: view)
        r.scale = 3
        return r.uiImage
    }

    func contentsLabelImage() -> UIImage? {
        guard let p = inspection?.inspection else { return nil }
        let r = ImageRenderer(content: ContentsLabel(suite: label?.read.suite ?? "", country: country, goods: p.customsDescription,
                                                     qty: p.quantity, hts: htsPick?.hts_code ?? p.hs6, weight: label?.read.weight ?? "",
                                                     lithium: p.lithium, marks: shipLabels.map(\.title).filter { $0 != "CONTENTS" }))
        r.scale = 3
        return r.uiImage
    }

    // MARK: Ship (outbound)

    static let shipTab = 3
    var tab = 0
    var pickedRids: Set<String> = []
    var shippedCount = 0          // haptic trigger
    var shipments: [Shipping.Shipment] { Shipping.readyShipments(inventory.items) }

    /// Pick stops in the order Firebase AI chose (when it answered with exactly these stops), else walking order.
    func stops(_ x: Shipping.Shipment) -> [Shipping.Stop] {
        let base = x.stops
        guard let p = aiPath[Self.pathKey(base)] else { return base }
        return p.order.compactMap { c in base.first { $0.code == c } }
    }
    func pathChoice(_ x: Shipping.Shipment) -> PathChoice? { aiPath[Self.pathKey(x.stops)] }
    static func pathKey(_ stops: [Shipping.Stop]) -> String { stops.map(\.code).sorted().joined(separator: ",") }

    /// Ask Firebase AI (Gemini online, the on-device model offline) to order the next shipment's stops.
    func requestPath() {
        guard let x = shipments.first else { return }
        let base = x.stops, key = Self.pathKey(base)
        guard base.count >= 2, aiPath[key] == nil, !pathAsked.contains(key) else { return }
        pathAsked.insert(key)
        let codes = base.map(\.code)
        Task {
            guard let p = await PathPlanner.decide(stops: codes) else { pathAsked.remove(key); return }
            aiPath[key] = p
            log.notice("[Dock] pick path source=\(p.source == .cloud ? "cloud" : "on-device", privacy: .public) stops=\(p.order.joined(separator: ">"), privacy: .public) ms=\(p.ms) reason=\(p.reason, privacy: .public)")
        }
    }

    /// Ship tab, or the "next shipment" command: show it and read the pick path.
    func showNextShipment() {
        mapSheet = false; detail = nil; shipFocus += 1
        if tab != Self.shipTab { tab = Self.shipTab } else { announceShipment() }   // switching tabs announces
    }

    /// ['next_shipment','suite', …suite, c_n, 'parcels', 'pick', stop, 'then', stop …] as on the web.
    func announceShipment() {
        guard let x = shipments.first else { speaker.announce(["no_shipments"], text: "No shipments ready."); return }
        requestPath()
        let stops = self.stops(x)
        var ids = ["next_shipment", "suite"] + Speaker.code(x.suite)
        if x.parcels.count < 10 { ids += ["c_\(x.parcels.count)", "parcels"] }
        ids.append("pick")
        for (i, st) in stops.enumerated() {
            if i > 0 { ids.append("then") }
            if st.zone == Zone.floor.rawValue { ids.append("z_floor") }
            ids += Speaker.code(st.code)
        }
        speaker.announce(ids, text: "Next shipment. Suite \(Speaker.spell(x.suite)), \(x.parcels.count) parcels. Pick "
                         + stops.map { Speaker.spell($0.code) }.joined(separator: ", then ") + ".")
    }

    func togglePicked(_ st: Shipping.Stop) {
        let ids = st.parcels.map(\.rid)
        if ids.allSatisfy(pickedRids.contains) { pickedRids.subtract(ids) } else { pickedRids.formUnion(ids) }
    }

    /// Marks the next shipment's receipts shipped (Firestore batch) and returns it.
    @discardableResult func markShipmentPicked() -> Shipping.Shipment? {
        guard let x = shipments.first else { speaker.announce(["no_shipments"], text: "No shipments ready."); return nil }
        inventory.markShipped(x.parcels.map(\.rid), suite: x.suite)
        pickedRids = []
        shippedCount += 1
        requestPath()
        speaker.announce(["picked"], text: "Picked. Ready to pack.")
        return x
    }

    // MARK: Show on map

    /// What the Stock map highlights (the Ship map always shows the next shipment's stops).
    struct MapFocus: Equatable {
        let title: String
        let codes: [String]       // pick order
        var rids: [String] = []
        var cells: Set<String> { Set(codes.map(Warehouse.cell)) }
    }
    var mapFocus: MapFocus?
    /// The full-screen map for "show me …" answers (Stock): the map is the answer, not something to scroll to.
    var mapSheet = false
    /// Bumped whenever the Ship map should be brought to the top.
    var shipFocus = 0
    /// Parcel detail sheet.
    struct Detail: Identifiable, Hashable { let id: String }
    var detail: Detail?

    func openParcel(_ rid: String) { detail = Detail(id: rid) }

    /// Tap on a map cell: one parcel -> its detail; several -> the map sheet listing them.
    func openCell(_ key: String) {
        let hits = inventory.items.filter { Warehouse.cell($0.value.code) == key }
            .sorted { Shipping.pickKey($0.value.code).lexicographicallyPrecedes(Shipping.pickKey($1.value.code)) }
        log.notice("[Dock] map tap \(key, privacy: .public) parcels=\(hits.count)")
        guard !hits.isEmpty else { return }
        if hits.count == 1 { openParcel(hits[0].key); return }
        mapFocus = MapFocus(title: "\(hits.count) parcels at \(key)", codes: Array(Set(hits.map(\.value.code))).sorted(), rids: hits.map(\.key))
        mapSheet = true
    }

    struct MapShow {
        let shown: Int
        let codes: [String]
        let response: [String: Any]
        let chip: String
        let clips: [String]
        let spoken: String
    }

    /// Text after the command words, or nil if this is not a map request. "" means: the next shipment's pick stops.
    static func mapQuery(_ t: String) -> String? {
        let s = t.replacingOccurrences(of: "\u{2019}", with: "'").trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let lead = "^(can you |please |dock,? )*(show( me)?( on( the)? map)?|where (do|should|can) i pick( from)?|where to pick( from)?|where('s| is| are)|find( me)?( on( the)? map)?)\\b"
        guard let r = s.range(of: lead, options: .regularExpression) else { return nil }
        var q = String(s[r.upperBound...])
        // Drop filler so "show me where to pick from the map" -> "", "show me novak's parcels" -> "novak".
        let filler = "\\b(me|it|them|the|a|an|on|in|of|map|where|to|from|is|are|please|all|parcels?|packages?|boxes?|stuff|location(s)?|what|that|those|for|customer|suite's)\\b"
        q = q.replacingOccurrences(of: "'s\\b", with: "", options: .regularExpression)
        q = q.replacingOccurrences(of: filler, with: " ", options: .regularExpression)
        return q.split(separator: " ").joined(separator: " ")
    }

    /// Resolve a query to map cells: next shipment, a code, a suite, a customer name, a zone, or goods.
    func showOnMap(_ raw: String) -> MapShow {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let nq = Rules.norm(q)
        let items = inventory.items

        // 1. Next shipment's pick stops (Ship tab map pulses them).
        if q.isEmpty || q.range(of: "^(pick|picks|pick list|pick path|picking|next|next shipment|shipment|ship)( list| path| stops)?$", options: .regularExpression) != nil {
            guard let x = shipments.first else {
                return MapShow(shown: 0, codes: [], response: ["shown": 0, "message": "No shipments ready to pick."], chip: "Map: no shipments ready",
                               clips: ["no_shipments"], spoken: "No shipments ready.")
            }
            tab = Self.shipTab
            mapSheet = false; detail = nil; shipFocus += 1
            let stops = self.stops(x), codes = stops.map(\.code)
            var clips = ["pick"]
            for (i, st) in stops.enumerated() {
                if i > 0 { clips.append("then") }
                if st.zone == Zone.floor.rawValue { clips.append("z_floor") }
                clips += Speaker.code(st.code)
            }
            log.notice("[Dock] map shipment \(x.suite, privacy: .public): \(codes.joined(separator: ","), privacy: .public)")
            return MapShow(shown: codes.count, codes: codes,
                           response: ["shown": codes.count, "codes": codes, "suite": x.suite, "what": "next shipment pick stops, in walking order",
                                      "zones": stops.map { Zone(rawValue: $0.zone)?.name ?? $0.zone }],
                           chip: "Map: " + codes.joined(separator: " · "), clips: clips,
                           spoken: "Pick " + codes.map(Speaker.spell).joined(separator: ", then ") + ".")
        }

        var hits: [(rid: String, s: Warehouse.Stock)] = []
        var title = raw
        var spokenWhat: String?     // what the model may repeat: suites, never a customer name
        var single: String?

        // 2. A location code: "FL-07", "fl 7", "A 03", "a-03-2".
        if let c = Self.parseCode(nq) {
            single = c.code
            hits = items.filter { Warehouse.cell($0.value.code) == c.cell && (c.level == nil || $0.value.code == c.code) }.map { (rid: $0.key, s: $0.value) }
            title = c.code
        }
        // 3. A suite ("VBX26952", "26952").
        if single == nil, nq.count >= 3, nq.contains(where: \.isNumber) {
            hits = items.filter { Rules.norm($0.value.suite).contains(nq) }.map { (rid: $0.key, s: $0.value) }
            if let s = hits.first?.s.suite { title = s }
        }
        // 4. A customer name, resolved on the phone.
        if single == nil && hits.isEmpty {
            let tokens = q.split(separator: " ").map(String.init).filter { $0.count >= 3 }
            let suites = Set(Rules.customers.filter { c in
                let n = c.name.lowercased()
                return n.contains(q) || tokens.contains { t in n.split(separator: " ").contains { $0 == t } }
            }.map(\.suite))
            if !suites.isEmpty {
                hits = items.filter { suites.contains($0.value.suite) }.map { (rid: $0.key, s: $0.value) }
                title = suites.count == 1 ? suites.first! : raw
                spokenWhat = suites.sorted().joined(separator: ", ")
            }
        }
        // 5. A zone word.
        if single == nil && hits.isEmpty {
            let zone: Zone? =
                q.contains("cage") || q.contains("damage") || q.contains("gauge") ? .cage :
                q.contains("hold") || q.contains("compliance") ? .hold :
                q.contains("dangerous") || q == "dg" || q.contains("hazmat") ? .dg :
                q.contains("floor") || q.contains("large") ? .floor :
                q.contains("shelf") || q.contains("shelves") ? .shelf : nil
            if let zone {
                hits = items.filter { $0.value.zone == zone.rawValue }.map { (rid: $0.key, s: $0.value) }
                title = zone.name
            }
        }
        // 6. Goods.
        if single == nil && hits.isEmpty && !q.isEmpty {
            let tokens = q.split(separator: " ").map(String.init).filter { $0.count >= 4 }
            hits = items.filter { e in
                guard let g = e.value.goods?.lowercased() else { return false }
                return g.contains(q) || tokens.contains { g.contains($0) || g.contains(String($0.dropLast())) }
            }.map { (rid: $0.key, s: $0.value) }
            if !hits.isEmpty { title = raw }
        }

        var codes = Array(Set(hits.map(\.s.code))).sorted { Shipping.pickKey($0).lexicographicallyPrecedes(Shipping.pickKey($1)) }
        if codes.isEmpty, let single { codes = [single] }   // an empty spot can still be shown
        guard !codes.isEmpty else {
            log.notice("[Dock] map nothing for q=\(raw, privacy: .public)")
            return MapShow(shown: 0, codes: [], response: ["shown": 0, "message": "Nothing in stock matches \(raw)."],
                           chip: "Map: nothing for “\(raw)”", clips: [], spoken: "Nothing in stock matches that.")
        }
        mapFocus = MapFocus(title: "Showing \(codes.count) location\(codes.count == 1 ? "" : "s") for \(title)", codes: codes,
                            rids: hits.sorted { Shipping.pickKey($0.s.code).lexicographicallyPrecedes(Shipping.pickKey($1.s.code)) }.map(\.rid))
        tab = 1
        detail = nil
        mapSheet = true
        var clips: [String] = []
        for (i, c) in codes.prefix(12).enumerated() {
            if i > 0 { clips += ["_pause", "_pause"] }
            clips += Speaker.code(c)
        }
        let zones = Array(Set(hits.map { Zone(rawValue: $0.s.zone)?.name ?? $0.s.zone }))
        log.notice("[Dock] map \(codes.count) for q=\(raw, privacy: .public): \(codes.joined(separator: ","), privacy: .public)")
        return MapShow(shown: codes.count, codes: codes,
                       response: ["shown": codes.count, "codes": codes, "parcels": hits.count, "zones": zones, "what": spokenWhat ?? title],
                       chip: "Map: " + codes.prefix(6).joined(separator: " · ") + (codes.count > 6 ? " +\(codes.count - 6)" : ""),
                       clips: clips, spoken: codes.prefix(12).map(Speaker.spell).joined(separator: ", ") + ".")
    }

    /// "fl07" -> FL-07; "a03" -> cell A-03; "a032" -> A-03-2.
    static func parseCode(_ nq: String) -> (code: String, cell: String, level: Int?)? {
        let letters = String(nq.prefix { $0.isLetter }), digits = String(nq.dropFirst(letters.count))
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber) else { return nil }
        if ["FL", "DG", "DC", "HD"].contains(letters), let n = Int(digits), n > 0, n < 100 {
            let c = "\(letters)-\(Warehouse.pad(n))"; return (c, c, nil)
        }
        guard letters.count == 1, Warehouse.layout.aisles.contains(letters) else { return nil }
        let bayDigits = digits.count >= 3 ? String(digits.prefix(2)) : digits
        guard let bay = Int(bayDigits), (1...Warehouse.layout.bays).contains(bay) else { return nil }
        let cell = "\(letters)-\(Warehouse.pad(bay))"
        if digits.count >= 3, let lv = Int(String(digits.dropFirst(2))), (1...Warehouse.layout.levels).contains(lv) {
            return ("\(cell)-\(lv)", cell, lv)
        }
        return (cell, cell, nil)
    }

    // MARK: Contents, HS and packing

    var packPlan: Packing.Plan? {
        guard let i = inspection?.inspection, !noParcel else { return nil }
        return Packing.plan(i, condition: condition, weightLb: Rules.pounds(label?.read.weight ?? ""), fragileLabel: label?.read.fragile ?? false)
    }
    var contentsLine: String {
        guard let i = inspection?.inspection else { return "" }
        let g = i.customsDescription.isEmpty ? i.contents : i.customsDescription
        return i.quantity > 1 ? "\(g) × \(i.quantity)" : g
    }
    /// HS-6 as "8517.62", from the HTS pick when the classifier answered, else Gemini's code.
    var hs6Dotted: String? {
        let d = String((htsPick?.digits ?? inspection?.inspection.hs6 ?? "").filter(\.isNumber).prefix(6))
        guard d.count == 6 else { return nil }
        return String(d.prefix(4)) + "." + String(d.suffix(2))
    }
    /// HTS-10 when picked, else HS-6.
    var hsCode: String? { htsPick?.hts_code ?? hs6Dotted }
    /// "8517.62.00.90" -> "8 5 1 7 point 6 2 point 0 0 point 9 0" (read digit by digit).
    /// Only the 6-digit HS, as chapter + heading, subheading: 6911.10 -> "H S sixty-nine eleven, ten"; 6912.00 -> "H S sixty-nine twelve, zero zero".
    static func spokenHS(_ code: String) -> String {
        let d = Array(code.filter(\.isNumber).prefix(6))
        guard d.count == 6 else { return "H S " + code }
        let f = NumberFormatter(); f.numberStyle = .spellOut; f.locale = Locale(identifier: "en_US")
        func pair(_ a: Character, _ b: Character) -> String {
            if a == "0" { return [a, b].map { f.string(from: NSNumber(value: Int(String($0)) ?? 0)) ?? String($0) }.joined(separator: " ") }
            return f.string(from: NSNumber(value: Int(String([a, b])) ?? 0)) ?? String([a, b])
        }
        return "H S \(pair(d[0], d[1])) \(pair(d[2], d[3])), \(pair(d[4], d[5]))"
    }

    /// Launch self-check of the HS pair builder (chapter + heading, subheading).
    static func hsSelfTest() {
        let cases = ["6911.10": "sixty-nine eleven, ten", "6912.00": "sixty-nine twelve, zero zero", "8517.62": "eighty-five seventeen, sixty-two",
                     "0901.21": "zero nine zero one, twenty-one", "3304.99": "thirty-three zero four, ninety-nine"]
        var bad: [String] = []
        for (code, want) in cases.sorted(by: { $0.key < $1.key }) {
            let got = spokenHS(code)
            if got != "H S " + want { bad.append("\(code) -> \(got)") }
        }
        if bad.isEmpty { log.notice("[Dock] hs_spoken selftest ok (\(cases.count) codes)") }
        else { log.error("[Dock] hs_spoken selftest FAIL: \(bad.joined(separator: "; "), privacy: .public)") }
    }

    /// Full English country name for speech and cards ("IN" -> "India", "GB" -> "United Kingdom").
    static func countryFull(_ iso: String?) -> String {
        guard let iso, !iso.isEmpty else { return "unknown" }
        return Locale(identifier: "en_US").localizedString(forRegionCode: iso) ?? iso
    }
    var countryFull: String { Self.countryFull(destination) }

    /// The customs paperwork for this item as text, built from what Firebase AI found (code, rulings, verdict, packing, labels).
    var declaration: String? {
        guard business.customs, let i = inspection?.inspection, let l = label?.read else { return nil }
        // An export declaration carries the 6-digit HS code, which is the same in every country. The US 10-digit
        // line and the CBP rulings are the evidence for that classification, not the code the destination applies.
        let hs = Self.hs6Text(htsPick?.hts_code ?? i.hs6)
        var lines = [
            "CUSTOMS DECLARATION (draft)",
            "Ship to: " + countryFull,
            "Goods: " + (i.customsDescription.isEmpty ? i.contents : i.customsDescription),
            "Quantity: \(max(i.quantity, 1))",
            "HS code: " + (hs.isEmpty ? "to be confirmed" : hs),
        ]
        if let h = htsPick { lines.append("Classified from US tariff line " + h.hts_code + (h.rulings.isEmpty ? "" : " and CBP rulings " + h.rulings.prefix(3).joined(separator: ", "))) }
        lines.append("Weight as received: " + (l.weight.isEmpty ? "to be weighed" : l.weight))
        lines.append("Destination check: " + (i.destinationVerdict.isEmpty ? "not checked" : i.destinationVerdict) + (i.destinationNote.isEmpty ? "" : " · " + i.destinationNote))
        if let p = packPlan { lines.append("Packaging: " + p.summary) }
        let marks = shipLabels.map(\.title)
        if !marks.isEmpty { lines.append("Labels on the box: " + marks.joined(separator: ", ")) }
        lines.append("Value and country of origin: to be filled in by the shipper")
        return lines.joined(separator: "\n")
    }
    /// "6106.20.10.10" or "610620" -> "6106.20" (the international 6 digits).
    static func hs6Text(_ code: String) -> String {
        let d = String(code.filter(\.isNumber).prefix(6))
        return d.count == 6 ? String(d.prefix(4)) + "." + String(d.suffix(2)) : ""
    }

    /// HS-6 to be read by the app (clips) right after Live's inspect reply.
    @ObservationIgnored var pendingHS: String?

    // MARK: Samples (Sample button, voice, Live tools)

    /// The label read or inspection in flight, so a voice tool can wait for its result.
    @ObservationIgnored var work: Task<Void, Never>?
    @ObservationIgnored private var sampleLabel = 0
    @ObservationIgnored private var samplePackage = 0

    /// Same as tapping Sample: the bundled label photo in Scan, the bundled parcel photo in Inspect.
    /// DOCK_DEMO_PACKAGE=file|pkg4|pkg1|pkg2: the first package photo. Without the flag the cycle starts at
    /// Documents/demo/package.jpg if present, else pkg4 (ceramic plates).
    /// DOCK_DEMO_PACKAGE=real: a recorded shift from photos copied to Documents/demo/ (never in the repo), see Shift.
    static var demoPackage: String?

    func useSample() {
        if Self.demoPackage == "real", let steps = Shift.steps(), !steps.isEmpty { useShiftSample(steps); return }
        let label = step == .scan
        // A local photo copied onto the phone (devicectl, app data container) comes first; it is never in the repo.
        let file = Self.demoPackageFile()
        let packages = (file != nil ? ["file"] : []) + ["pkg4", "pkg1", "pkg2"]
        var n = label ? ["L03", "L05"][sampleLabel % 2] : packages[samplePackage % packages.count]
        if !label, samplePackage == 0, let d = Self.demoPackage {
            if d == "file" {
                if file != nil { n = "file" } else { log.notice("[Dock] demo package Documents/demo/package.jpg missing, using pkg4"); n = "pkg4" }
            } else if packages.contains(d) { n = d }
        }
        if label { sampleLabel += 1 } else { samplePackage += 1 }
        let img: UIImage?
        switch n {
        case "file": img = file
        case "pkg4": img = UIImage(data: DemoPhotos.pkg4)
        default: img = Bundle.main.url(forResource: n, withExtension: "jpg").flatMap { UIImage(contentsOfFile: $0.path) }
        }
        guard let img else { return }
        log.notice("[Dock] sample \(n, privacy: .public)")
        take(img)
    }

    /// The shift, one step per Sample: in Scan the next label; in Inspect the next box or contents photo of the same
    /// parcel (when the parcel has no more photos, the last one is retaken).
    @ObservationIgnored private var shiftCursor = 0
    private func useShiftSample(_ steps: [Shift.Step]) {
        var pick: Shift.Step?
        if step == .scan {
            for k in 0..<steps.count {
                let i = (shiftCursor + k) % steps.count
                if steps[i].kind == .label { pick = steps[i]; shiftCursor = i + 1; break }
            }
        } else if step == .inspect {
            if shiftCursor < steps.count, steps[shiftCursor].kind != .label {
                pick = steps[shiftCursor]; shiftCursor += 1
            } else {
                pick = steps[..<min(shiftCursor, steps.count)].last { $0.kind != .label }
            }
        }
        guard let pick else { return }
        guard let img = Shift.image(pick.file) else {
            log.error("[Dock] shift photo \(pick.file, privacy: .public) missing (copy it to Documents/demo/)")
            error = "Demo photo \(pick.file) is not on this phone."
            return
        }
        if step == .inspect { contentsMode = pick.kind == .contents }
        log.notice("[Dock] shift \(pick.kind.rawValue, privacy: .public) \(pick.file, privacy: .public) (step \(self.shiftCursor) of \(steps.count))")
        take(img)
    }

    /// Demo shift: after the label read, the parcel's box photo is taken right away, exactly like a shutter press:
    /// it is shown on screen and its one cloud request starts (badge clock ticking); the inspect_box tool then awaits
    /// that request. Nothing is analysed before its photo is on screen. Contents photos (the box must be opened
    /// first) and the next label (the done card stays until "next") are taken when the worker asks.
    func takeShiftBox() {
        guard Self.demoPackage == "real", step == .inspect, !contentsMode, inspection == nil, busy == nil,
              let steps = Shift.steps(), shiftCursor < steps.count, steps[shiftCursor].kind == .box else { return }
        log.notice("[Dock] shift: box photo taken after the label read (\(steps[self.shiftCursor].file, privacy: .public))")
        useSample()
        cameraShot = .inspect; cameraShotContents = false
    }

    /// Documents/demo/package.jpg, downscaled to at most 1600 px; nil if it is not there.
    static func demoPackageFile() -> UIImage? {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("demo", isDirectory: true).appendingPathComponent("package.jpg")
        guard let raw = UIImage(contentsOfFile: url.path), let cg = raw.uprightCG(maxSide: 1600) else { return nil }
        log.notice("[Dock] demo package from Documents/demo/package.jpg (\(cg.width) x \(cg.height))")
        return UIImage(cgImage: cg)
    }

    /// Wait for the label read / inspection in flight (at most `seconds`).
    func waitForWork(_ seconds: Double) async {
        let t0 = Date()
        while busy != nil && Date().timeIntervalSince(t0) < seconds { try? await Task.sleep(for: .milliseconds(200)) }
    }

    func sampleLabelTool() async -> ToolResult {
        tab = 0
        await waitForWork(20)
        let already = label != nil && (step == .inspect || step == .putAway)
        if already {
            // Never re-run a step that is done for this parcel (a misheard command): answer with the read we have.
            log.notice("[Dock] scan_label: label already read for this parcel, answer reused")
        } else if cameraShot == .scan {
            await work?.value   // the worker's own label photo, already being read
            cameraShot = nil
        } else {
            if step != .scan { next() }   // a sample label always starts a new parcel
            useSample()
            await work?.value
        }
        guard let l = label?.read else {
            return ToolResult(response: ["ok": false, "error": error ?? "Label unreadable."], chip: "Label: unreadable", ok: false)
        }
        let status: String
        switch match { case .match: status = "customer on file"; case .corrected: status = "suite corrected, customer on file"; case .nameMismatch: status = "name does not match suite"; case .unknown: status = "suite not on file" }
        var r: [String: Any] = ["ok": true, "suite": l.suite, "destination": countryFull, "status": status, "checks": why,
                                "read_on": label?.source == .onDevice ? "this phone (on-device model)" : "cloud", "seconds": Double(label?.ms ?? 0) / 1000,
                                "next": step == .inspect ? "inspect the parcel" : "the label needs checking"]
        if already { r["already_done"] = true }
        if step == .scan { r["note"] = "Escalations need a decision on screen before inspection." }
        return ToolResult(response: r, chip: "Label \(l.suite) · \(status)")
    }

    /// `contents`: the worker opened the box (inspect_contents). In the real shift the plan's next step decides.
    func samplePackageTool(contents: Bool = false) async -> ToolResult {
        tab = 0
        await waitForWork(20)
        if step == .scan && label != nil { step = .inspect }   // escalations: keep the read and continue, as "Keep, continue"
        guard step == .inspect else {
            return ToolResult(response: ["ok": false, "error": notReady], chip: "Inspect: \(notReady)", ok: false)
        }
        // Never re-run a step that is done for this parcel (a misheard "put it away" must not re-inspect).
        let shot = cameraShot == .inspect && cameraShotContents == contents
        let already = !shot && inspection != nil && (!contents || contentsCheck)
        if shot {
            let t0 = Date()
            await work?.value   // the photo already taken (shutter, or the shift's box photo): its request is in flight or done
            cameraShot = nil
            log.notice("[Dock] tool \(contents ? "inspect_contents" : "inspect_box", privacy: .public) awaited the photo taken earlier: card ready \(Engine.ms(since: t0)) ms after the call")
        } else if already {
            log.notice("[Dock] \(contents ? "inspect_contents" : "inspect_box", privacy: .public): already done for this parcel, answer reused")
        } else {
            contentsMode = contents
            let t0 = Date()
            useSample()
            await work?.value
            log.notice("[Dock] tool \(contents ? "inspect_contents" : "inspect_box", privacy: .public) card ready in \(Engine.ms(since: t0)) ms")
        }
        guard let i = inspection?.inspection else {
            return ToolResult(response: ["ok": false, "error": error ?? "Inspection failed.", "say": "I could not inspect the box. Please retake the photo."],
                              chip: "Inspect: failed", ok: false)
        }
        if noParcel {
            return ToolResult(response: ["ok": false, "condition": "no_parcel", "say": "I can't see a box in that photo. Please retake it."],
                              chip: "Inspect: no box in the photo", ok: false)
        }
        var r: [String: Any] = ["ok": true, "condition": condition, "goods": i.customsDescription.isEmpty ? i.contents : i.customsDescription,
                                "size": i.sizeClass, "lithium": i.lithium, "destination": countryFull, "destination_verdict": i.destinationVerdict,
                                "labels_to_apply": shipLabels.map(\.title), "checked_in": inspection?.source == .cloud ? "cloud" : "this phone",
                                "seconds": Double(inspection?.ms ?? 0) / 1000]
        if already { r["already_done"] = true }
        r["contents"] = contentsLine
        // No HS digits for the model at all: the app reads the code itself from clips after the reply (Live rewords digits).
        if let p = packPlan { r["pack"] = p.summary }
        if let loc = location { r["location"] = loc.code; r["zone"] = loc.zone.name; r["why"] = loc.why; r["goes_to"] = "\(loc.zone.name), \(loc.code)" }
        if preliminary {
            let code = location.map { Speaker.spell($0.code) } ?? "hold"
            r["condition"] = "needs_review"; r["preliminary"] = true
            r["say"] = "The cloud check is busy, so this is a quick on-device look: it goes to hold \(code) until the cloud re-checks it."
            r.removeValue(forKey: "pack")
            return ToolResult(response: r, chip: "Preliminary: hold" + (location.map { " → \($0.code)" } ?? ""))
        }
        // The sentence Dock speaks, built from the same fields as the card, so voice and screen never disagree.
        let word = ["intact": "intact", "minor_damage": "minor damage", "major_damage": "major damage"][condition] ?? condition.replacingOccurrences(of: "_", with: " ")
        let box = condition == "intact" ? "The box is intact" : "The box has \(word)"
        var say: String
        if contentsUnknown {
            r["contents"] = "unknown"; r["next"] = "open the box and inspect the contents"
            say = box + ", and nothing on it says what is inside."
            if let loc = location {
                say += loc.zone == .hold ? " Open it and show me the contents; until then it goes to \(loc.zone.name), \(Speaker.spell(loc.code))."
                                         : " It goes to \(loc.zone.name), \(Speaker.spell(loc.code)), and gets opened there for the damage photos."
            }
        } else if contentsCheck {
            say = "Inside: \(contentsLine). " + box + "."
            if let loc = location { say += " It goes to \(loc.zone.name), \(Speaker.spell(loc.code))." }
        } else {
            say = box + "; it holds \(contentsLine)."
            if let loc = location { say += " It goes to \(loc.zone.name), \(Speaker.spell(loc.code))." }
        }
        r["say"] = say
        if ["intact", "minor_damage", "major_damage"].contains(condition), let hs = hs6Dotted { pendingHS = hs }
        return ToolResult(response: r, chip: "Inspected: \(conditionText(condition))" + (hsCode.map { " · HS \($0)" } ?? "") + (location.map { " → \($0.code)" } ?? ""))
    }

    /// Live tools that have to wait for real work; everything else is immediate.
    func runToolAsync(_ name: String, _ args: [String: String]) async -> ToolResult {
        switch name {
        case "scan_label", "use_sample_label": return await sampleLabelTool()
        case "inspect_box", "use_sample_package": return await samplePackageTool()
        case "inspect_contents": return await samplePackageTool(contents: true)
        case "confirm_put_away":
            if step == .inspect && busy != nil { await waitForWork(20) }   // inspection still running: wait for it
            return runTool(name, args)
        case "current_parcel", "packing_plan":
            if busy != nil { await waitForWork(20) }
            return runTool(name, args)
        default: return runTool(name, args)
        }
    }

    // MARK: Talk to Dock tools (Gemini Live function calls, executed here)

    private var notReady: String {
        switch step {
        case .scan: label == nil ? "No label scanned yet." : "The label needs checking first."
        case .inspect: busy != nil ? "Still inspecting the parcel." : "Photograph the parcel first."
        case .putAway: "Ready to put away."
        case .done: "Already put away; waiting for the next label."
        }
    }

    func runTool(_ name: String, _ args: [String: String]) -> ToolResult {
        switch name {
        case "confirm_put_away":
            if step == .inspect && (inspection == nil || noParcel) {
                return ToolResult(response: ["ok": false, "say": "There's no inspected box to put away yet."], chip: "Put away: no inspected box", ok: false)
            }
            if step == .inspect && canPutAway { goPutAway() }
            guard step == .putAway, let loc = location else {
                return ToolResult(response: ["ok": false, "error": notReady], chip: "Put away: \(notReady)", ok: false)
            }
            let id = rid
            confirm()
            return ToolResult(response: ["ok": true, "receipt": id, "location": loc.code, "zone": loc.zone.name],
                              chip: "Confirmed put away \(loc.code)")
        case "mark_damaged":
            guard step == .inspect || step == .putAway else {
                return ToolResult(response: ["ok": false, "error": notReady], chip: "Damage: \(notReady)", ok: false)
            }
            if let n = args["note"], !n.isEmpty { damageNote = n }
            markDamaged()
            var r: [String: Any] = ["ok": true, "condition": "major_damage"]
            if let loc = location { r["location"] = loc.code; r["zone"] = loc.zone.name; r["why"] = loc.why }
            return ToolResult(response: r, chip: "Marked damaged" + (location.map { " → \($0.code)" } ?? ""))
        case "next_parcel":
            if step == .putAway || (step == .inspect && label != nil) {
                return ToolResult(response: ["ok": false, "error": "The current parcel is not put away yet. Confirm put away first, or cancel on screen."],
                                  chip: "Next: current parcel not put away", ok: false)
            }
            next()
            return ToolResult(response: ["ok": true, "message": "Ready for the next label."], chip: "Next parcel")
        case "print_receiving_label":
            if step == .inspect && canPutAway { goPutAway() }
            guard let img = receivingImage else {
                return ToolResult(response: ["ok": false, "error": notReady], chip: "Print: \(notReady)", ok: false)
            }
            Printer.print(img, name: "Receiving \(rid)")
            return ToolResult(response: ["ok": true, "receipt": rid], chip: "Printing receiving label")
        case "print_contents_label":
            guard let img = contentsLabelImage() else {
                return ToolResult(response: ["ok": false, "error": "Inspect the parcel first."], chip: "Print: inspect the parcel first", ok: false)
            }
            Printer.print(img, name: "Contents \(label?.read.suite ?? "")")
            return ToolResult(response: ["ok": true], chip: "Printing contents label")
        case "current_parcel":
            var r: [String: Any] = ["step": step.title]
            guard let l = label?.read else {
                r["parcel"] = "none"; return ToolResult(response: r, chip: "Current parcel: none")
            }
            r["suite"] = l.suite; r["destination"] = countryFull; r["condition"] = condition
            r["carrier"] = l.carrier; r["weight"] = l.weight; r["checks"] = why
            if let i = inspection?.inspection {
                r["goods"] = i.customsDescription.isEmpty ? i.contents : i.customsDescription
                r["destination_verdict"] = i.destinationVerdict; r["labels_to_apply"] = shipLabels.map(\.title)
            }
            if let loc = location { r["location"] = loc.code; r["zone"] = loc.zone.name; r["why"] = loc.why }
            return ToolResult(response: r, chip: "Looked up \(l.suite)")
        case "find_parcels":
            let q = (args["query"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            guard !q.isEmpty else { return ToolResult(response: ["ok": false, "error": "Empty query."], chip: "Search: empty query", ok: false) }
            // Names never leave the phone in inventory: resolve them here from the customer list.
            let nq = Rules.norm(q)
            let nameSuites = Set(Rules.customers.filter { c in
                let n = c.name.lowercased()
                return n.contains(q) || q.split(separator: " ").contains { $0.count >= 3 && n.contains($0) }
            }.map(\.suite))
            let hits = inventory.items.filter { _, s in
                (nq.count >= 3 && nq.contains(where: \.isNumber) && Rules.norm(s.suite).contains(nq))
                    || nameSuites.contains(s.suite)
                    || (s.goods?.lowercased().contains(q) ?? false)
            }.sorted { $0.value.code < $1.value.code }
            let list: [[String: Any]] = hits.prefix(10).map { id, s in
                var d: [String: Any] = ["receipt": id, "suite": s.suite, "location": s.code, "zone": Zone(rawValue: s.zone)?.name ?? s.zone, "condition": s.condition]
                if let g = s.goods { d["goods"] = g }
                if let c = Rules.customers.first(where: { $0.suite == s.suite })?.country { d["destination"] = Self.countryFull(c) }
                return d
            }
            return ToolResult(response: ["ok": true, "total": hits.count, "parcels": list],
                              chip: "Found \(hits.count) parcel\(hits.count == 1 ? "" : "s") for “\(args["query"] ?? "")”")
        case "next_shipment":
            guard let x = shipments.first else {
                return ToolResult(response: ["ok": false, "message": "No shipments ready."], chip: "No shipments ready", ok: false)
            }
            showNextShipment()
            let stops = self.stops(x)
            return ToolResult(response: [
                "ok": true, "suite": x.suite, "suite_spoken": Speaker.spell(x.suite), "country": Self.countryFull(x.country),
                "destination_name": Self.countryFull(x.country), "parcels": x.parcels.count,
                "lb": Int(x.lb.rounded()), "held_in_cage_or_hold": x.held,
                "stops": stops.map { st -> [String: Any] in
                    ["code": st.code, "zone": Zone(rawValue: st.zone)?.name ?? st.zone, "goods": st.parcels.map { $0.stock.goods ?? $0.rid }]
                },
            ], chip: "Next shipment \(x.suite): \(stops.count) stop\(stops.count == 1 ? "" : "s")")
        case "mark_shipment_picked":
            guard let x = markShipmentPicked() else {
                return ToolResult(response: ["ok": false, "message": "No shipments ready."], chip: "No shipments ready", ok: false)
            }
            return ToolResult(response: ["ok": true, "suite": x.suite, "parcels": x.parcels.count, "status": "shipped"],
                              chip: "Picked \(x.suite) · \(x.parcels.count) parcel\(x.parcels.count == 1 ? "" : "s")")
        case "packing_plan":
            guard let p = packPlan else {
                return ToolResult(response: ["ok": false, "error": "Inspect the box first."], chip: "Packing: inspect the box first", ok: false)
            }
            return ToolResult(response: ["ok": true, "summary": p.summary, "box": p.boxName, "void_fill": p.voidFill, "fragile": p.fragile,
                                         "battery": p.battery, "carrier_notes": p.carrierNotes, "extras": p.extras, "do_not_ship": p.doNotShip],
                              chip: "Pack: " + p.boxName + (p.battery.isEmpty ? "" : " · lithium"), ok: !p.doNotShip)
        case "show_on_map":
            let r = showOnMap(args["query"] ?? "")
            return ToolResult(response: r.response, chip: r.chip, ok: r.shown > 0)
        case "warehouse_summary":
            var zones: [String: Any] = [:]
            for z in Zone.allCases { zones[z.name] = inventory.count(z) }
            return ToolResult(response: ["in_stock": inventory.items.count, "by_zone": zones, "received_today_this_phone": received.today.count,
                                         "live_inventory": inventory.live],
                              chip: "Warehouse: \(inventory.items.count) in stock")
        default:
            return ToolResult(response: ["ok": false, "error": "Unknown tool \(name)."], chip: "Unknown tool \(name)", ok: false)
        }
    }

    /// "Marco Okafor" -> "Marco O."
    static func short(_ full: String) -> String {
        let p = full.split(separator: " ").map(String.init)
        guard let f = p.first else { return "" }
        return p.count > 1 ? "\(f) \(p.last!.prefix(1))." : f
    }

    // MARK: Voice

    func handleVoice(_ text: String) {
        voiceHeard = text; voiceAnswer = nil; voiceSource = nil; voiceMs = nil
        let t = text.lowercased()
        let words = t.split(whereSeparator: { !$0.isLetter }).map(String.init)
        func has(_ w: String) -> Bool { t.range(of: "\\b\(w)\\b", options: .regularExpression) != nil }
        // Outbound (same patterns as app/src/voice.js).
        if t.range(of: "\\b(next shipment|ship(ment)? next|what('?s| is) (shipping|next to ship)|let'?s (get|do|pick) (the )?next shipment)\\b", options: .regularExpression) != nil {
            log.notice("[Dock] voice command next shipment"); voiceAnswer = "Next shipment"; showNextShipment(); return
        }
        if t.range(of: "^(picked|got (them|it all)|ready to pack)\\b|\\ball picked\\b|\\bmark (it|them|this|that|the shipment|everything)( as)? picked\\b", options: .regularExpression) != nil {
            log.notice("[Dock] voice command picked"); voiceAnswer = "Picked · ready to pack"; markShipmentPicked(); return
        }
        // Demo samples and "where does this box go" (deterministic).
        if t.range(of: "\\b(scan|read)( the| this| that)?( box| parcel| package| shipping)? label\\b|\\b(scan|read|use)( the)? sample( label)?\\b|\\bsample label\\b", options: .regularExpression) != nil {
            log.notice("[Dock] voice command scan label"); voiceAnswer = "Scan label"
            Task { _ = await sampleLabelTool() }; return
        }
        if t.range(of: "\\bopen(ed)? (it|the box)\\b|\\b(inspect|check)( the| what'?s)? (contents|inside)\\b|\\bwhat'?s inside\\b", options: .regularExpression) != nil {
            log.notice("[Dock] voice command inspect contents"); voiceAnswer = "Inspect contents"
            Task { _ = await samplePackageTool(contents: true) }; return
        }
        if t.range(of: "\\b(inspect|check)( the| this| that)? (box|parcel|package)\\b|\\binspect (it|this)\\b|\\b(inspect|check|use)( the)? sample( package| parcel| box)?\\b|\\bsample (package|parcel|box)\\b", options: .regularExpression) != nil {
            log.notice("[Dock] voice command inspect box"); voiceAnswer = "Inspect box"
            Task { _ = await samplePackageTool() }; return
        }
        if t.range(of: "\\bwhere (does|do|should) (this|the|it)( box| parcel| package| one)? go\\b|\\bwhere does it go\\b", options: .regularExpression) != nil {
            log.notice("[Dock] voice command where does it go"); voiceAnswer = "Where it goes"
            if location != nil { announceLocation() } else { speaker.announce(["show_parcel"], text: "Show me the parcel.") }
            return
        }
        if t.range(of: "\\bhow (should|do|would|can) (i|we) pack\\b|\\bpacking\\b|\\bhow to pack\\b", options: .regularExpression) != nil {
            log.notice("[Dock] voice command packing"); voiceAnswer = "Packing plan"
            if let p = packPlan { voiceAnswer = p.summary; speaker.say(p.summary) } else { speaker.announce(["show_parcel"], text: "Show me the parcel.") }
            return
        }
        // Map: "show me …", "where do I pick", "show on the map …", "where is …" (deterministic, before any model).
        if let q = Self.mapQuery(t) {
            log.notice("[Dock] voice command show on map q=\(q, privacy: .public)")
            let r = showOnMap(q)
            voiceAnswer = r.chip
            speaker.announce(r.clips, text: r.spoken)
            return
        }
        // Short utterances are commands; anything longer is a question.
        if words.count <= 4 {
            if has("cancel") { log.notice("[Dock] voice command cancel"); voiceAnswer = "Cancelled"; cancel(); return }
            // Tolerant: "it away" (a clipped "put it away"), "store it", "shelve it".
            if has("confirm") || has("put away") || has("putaway") || has("away") || has("store it") || has("shelve") {
                log.notice("[Dock] voice command confirm"); voiceAnswer = "Confirm put away"
                if step == .inspect && canPutAway { goPutAway() } else { confirm() }
                return
            }
            if has("next") {
                log.notice("[Dock] voice command next"); voiceAnswer = "Next"
                switch step {
                case .done: next(); speaker.announce(["next"], text: "Next parcel.")
                case .inspect where canPutAway: goPutAway()
                case .putAway: confirm()
                default: speaker.say(step == .scan ? "Scan the label first." : "Still inspecting.")
                }
                return
            }
            if has("repeat") || has("again") { log.notice("[Dock] voice command repeat"); voiceAnswer = "Repeat"; speaker.repeatLast(); return }
            if has("print") && (has("contents") || has("content") || has("customs")) {
                log.notice("[Dock] voice command print contents"); voiceAnswer = "Print contents label"
                if let img = contentsLabelImage() { speaker.announce(["printing"], text: "Printing."); Printer.print(img, name: "Contents \(label?.read.suite ?? "")") }
                else { speaker.announce(["show_parcel"], text: "Show me the parcel.") }
                return
            }
            if has("print") {
                log.notice("[Dock] voice command print label"); voiceAnswer = "Print receiving label"
                if step == .inspect && canPutAway { goPutAway() }
                if let img = receivingImage { speaker.announce(["printing"], text: "Printing."); Printer.print(img, name: "Receiving \(rid)") }
                else { speaker.announce(["show_parcel"], text: "Show me the parcel.") }
                return
            }
            if has("damaged") || has("damage") || has("broken") || has("crushed") {
                log.notice("[Dock] voice command damaged"); voiceAnswer = "Marked damaged"; markDamaged(); return
            }
        }
        ask(text)
    }

    func ask(_ q: String) {
        voiceBusy = true
        let context = askContext()
        Task {
            defer { voiceBusy = false }
            do {
                let r = try await Engine.ask(q, context: context)
                voiceAnswer = r.answer; voiceSource = r.source; voiceMs = r.ms
                speaker.say(r.answer)
            } catch {
                log.error("[Dock] voice ask failed: \(String(reflecting: error), privacy: .public)")
                voiceAnswer = "No model could answer: \(error.localizedDescription)"
                speaker.say("Sorry, I could not answer that.")
            }
        }
    }

    /// Compact JSON for the question model. Suites and locations only: no names, no streets.
    func askContext() -> String {
        let stock = inventory.items.values.sorted { $0.code < $1.code }
        var zones: [String: Int] = [:]
        for z in Zone.allCases { zones[z.rawValue] = inventory.count(z) }
        // The on-device model has a small context window: list at most 150 parcels and say so.
        let listed = stock.prefix(150).map { ["suite": $0.suite, "zone": $0.zone, "code": $0.code, "condition": $0.condition] }
        var cur: [String: Any] = ["step": step.title]
        if let l = label?.read { cur["suite"] = l.suite; cur["carrier"] = l.carrier; cur["weight"] = l.weight; cur["destination"] = countryFull }
        if !why.isEmpty { cur["escalations"] = why }
        if let i = inspection?.inspection {
            cur["condition"] = condition; cur["contents"] = i.contents; cur["size_class"] = i.sizeClass; cur["lithium"] = i.lithium
            cur["destination_verdict"] = i.destinationVerdict; cur["destination_note"] = i.destinationNote
        }
        if let loc = location { cur["location"] = ["zone": loc.zone.rawValue, "code": loc.code, "why": loc.why] as [String: Any] }
        cur["labels_to_apply"] = shipLabels.map(\.title)
        let ctx: [String: Any] = [
            "in_stock_total": stock.count, "in_stock_listed": listed.count, "in_stock_by_zone": zones,
            "in_stock": Array(listed), "received_today": received.today.count, "current_parcel": cur,
            "app_can_show_on_map": "Say 'show me' plus a suite, name, location code, zone or goods (or 'where do I pick') and Dock highlights it on the map.",
            "ready_to_ship_in_pick_order": shipments.prefix(10).map { x -> [String: Any] in
                var d: [String: Any] = ["suite": x.suite, "to": Self.countryFull(x.country), "parcels": x.parcels.count, "pick": x.stops.map(\.code)]
                if deviceReady { d["name"] = Self.short(x.name) }   // on-device only; never spoken (see askInstructions)
                return d
            },
        ]
        guard let d = try? JSONSerialization.data(withJSONObject: ctx, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }
}

// MARK: - Root

extension Color {
    init(hex: UInt32) { self.init(red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255) }
}
extension Zone { var color: Color { Color(hex: hex) } }

/// First launch (and Today → Business): what kind of small business is this? Sets the area names and wording.
struct BusinessPicker: View {
    let dock: Dock
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Business.allCases) { b in
                        Button { dock.business = b; log.notice("[Dock] business set to \(b.rawValue, privacy: .public)"); dismiss() } label: {
                            HStack(spacing: 14) {
                                Image(systemName: b.symbol).font(.title2).frame(width: 36).foregroundStyle(Color(hex: 0xffca28))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(b.title).font(.headline).foregroundStyle(.primary)
                                    Text(b.about).font(.caption).foregroundStyle(.secondary)
                                    Text(Zone.allCases.map { b.area($0).name }.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if Business.chosen, dock.business == b { Image(systemName: "checkmark").foregroundStyle(.green) }
                            }.padding(.vertical, 4)
                        }
                    }
                } header: { Text("What do you run?") } footer: {
                    Text("FireDock uses your own areas when Firebase AI decides where a delivery goes.")
                }
            }
            .navigationTitle("Set up FireDock")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

struct ContentView: View {
    @State private var dock = Dock()

    var body: some View {
        TabView(selection: Bindable(dock).tab) {
            Tab("Receive", systemImage: "barcode.viewfinder", value: 0) { ReceiveView(dock: dock) }
            Tab("Ship", systemImage: "shippingbox.and.arrow.backward", value: 3) { ShipView(dock: dock) }
                .badge(dock.shipments.count)
            Tab("Stock", systemImage: "square.grid.3x3", value: 1) { WarehouseView(dock: dock) }
            Tab("Today", systemImage: "chart.bar.xaxis", value: 2) { TodayView(dock: dock) }
        }
        .tint(Color(hex: 0x5aa9ff))
        .id(dock.business)     // area names and wording come from the business profile
        .sheet(isPresented: Bindable(dock).pickingBusiness) { BusinessPicker(dock: dock) }
        .task {
            let env = ProcessInfo.processInfo.environment
            // DOCK_DEMO_SETUP=1 shows the setup screen on launch (for a screenshot, without deleting the app)
            if env["DOCK_DEMO_SETUP"] == "1" || (!Business.chosen && !env.keys.contains(where: { $0.hasPrefix("DOCK_DEMO_") })) { dock.pickingBusiness = true }
        }
        .onChange(of: dock.tab) { _, t in if t == Dock.shipTab { dock.announceShipment() } }
        .onChange(of: dock.shipments.first?.suite) { _, _ in if dock.tab == Dock.shipTab { dock.requestPath() } }
        .sheet(isPresented: Bindable(dock).mapSheet) { MapSheet(dock: dock) }
        // Detail from the tabs; when the map sheet is up it presents the detail itself.
        .sheet(item: Binding(get: { dock.mapSheet ? nil : dock.detail }, set: { dock.detail = $0 })) { d in ParcelDetail(rid: d.id, dock: dock) }
        .task { await Speaker.shared.prefetch() }
        .task { await dock.watchModel() }
        .task { await Self.demoFlags(dock) }
        .task { Dock.hsSelfTest() }
    }
}

extension Dock {
    /// DOCK_DEMO_SHIFT_AUTO=1: the whole shift with no sound. Each worker line appears as text in the voice bar and runs
    /// the same tool the spoken command runs (scan_label, inspect_box, inspect_contents, put away), then waits for the
    /// result and holds it on screen. With DOCK_DEMO_PACKAGE=real the photos come from the Shift plan.
    func autoShift(hold: Double, outbound: Bool) async {
        let plan = Dock.demoPackage == "real" ? (Shift.steps() ?? []) : []
        var parcels: [Bool] = []   // per parcel: has a contents photo
        for st in plan { if st.kind == .label { parcels.append(false) } else if st.kind == .contents, !parcels.isEmpty { parcels[parcels.count - 1] = true } }
        if parcels.isEmpty { parcels = [false, false] }
        let t0 = Date()
        log.notice("[Dock] auto shift start parcels=\(parcels.count) hold=\(hold)")
        func worker(_ line: String) {
            voiceHeard = line; voiceAnswer = nil; voiceSource = nil; voiceMs = nil
            log.notice("[Dock] auto worker t=\(Engine.ms(since: t0)) ms line=\(line, privacy: .public)")
        }
        func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        for (i, opened) in parcels.enumerated() {
            worker(i == 0 ? "Scan the box label." : "Next one. Scan the label.")
            let a = await sampleLabelTool(); voiceAnswer = a.chip
            await pause(hold)
            worker("Inspect the box.")
            let b = await samplePackageTool(); voiceAnswer = b.chip
            await pause(hold + 1)
            if opened {
                worker("I opened it. What's inside?")
                let c = await samplePackageTool(contents: true); voiceAnswer = c.chip
                await pause(hold + 1)
            }
            if business.customs, inspection != nil, !noParcel, (inspection?.inspection.contents.lowercased() ?? "unknown") != "unknown" {
                // walk down the customs work so each card is readable on camera
                worker("Show me the customs paperwork.")
                try? await Task.sleep(for: .seconds(2))     // the HTS pick lands a moment after the card
                for id in ["customs", "paper", "labels"] { scrollTo = id; await pause(hold * 0.75) }
                scrollTo = "top"; await pause(1)
            }
            if isDamaged {
                worker("Write the damage claim.")
                await draftClaim(); voiceAnswer = claim.map { "Claim to \($0.to) · asks for \($0.ask)" }
                await pause(hold + 2)
            }
            worker("Put it away.")
            if step == .inspect && canPutAway { goPutAway() }
            voiceAnswer = location.map { "\($0.zone.name) · \($0.code)" }
            await pause(hold)
            worker("Confirm.")
            confirm()
            voiceAnswer = saved.map { "Stored · \($0.code)" }
            await pause(2.5)    // confirm() moves to the next label after 1.5 s
            log.notice("[Dock] auto parcel \(i + 1) done zone=\(self.saved?.zone.rawValue ?? "-", privacy: .public) code=\(self.saved?.code ?? "-", privacy: .public)")
        }
        if outbound {
            worker("Next shipment.")
            handleVoice("Next shipment.")
            await pause(hold + 2)
            worker("All picked.")
            handleVoice("All picked.")
            await pause(hold + 4)    // the next shipment appears, with the pick path Firebase AI chose
        }
        log.notice("[Dock] auto shift done in \(Engine.ms(since: t0)) ms")
    }
}

extension ContentView {
    /// Launch flags for the hands-free demo recording (inert unless set):
    /// DOCK_DEMO_TAB=receive|ship|stock|today, DOCK_DEMO_LIVE=1 (Talk to Dock ~2 s after launch), DOCK_DEMO_NOIDLE=1 (no 60 s silence close).
    static func demoFlags(_ dock: Dock) async {
        let env = ProcessInfo.processInfo.environment
        let tab = env["DOCK_DEMO_TAB"]?.lowercased(), live = env["DOCK_DEMO_LIVE"] == "1", noIdle = env["DOCK_DEMO_NOIDLE"] == "1"
        let pkg = env["DOCK_DEMO_PACKAGE"]?.lowercased()
        guard tab != nil || live || noIdle || pkg != nil || env["DOCK_DEMO_BUSINESS"] != nil else { return }
        log.notice("[Dock] demo flags tab=\(tab ?? "-", privacy: .public) live=\(live) noidle=\(noIdle) package=\(pkg ?? "-", privacy: .public)")
        Dock.demoPackage = pkg
        if let c = env["DOCK_DEMO_SHIPTO"], !c.isEmpty { dock.shipTo = c.uppercased() }
        if let b = env["DOCK_DEMO_BUSINESS"].flatMap({ Business(rawValue: $0.lowercased()) }) { dock.business = b; log.notice("[Dock] demo business=\(b.rawValue, privacy: .public)") }
        if pkg == "real" { Shift.check() }
        Live.noIdle = noIdle
        if let tab, let v = ["receive": 0, "ship": Dock.shipTab, "stock": 1, "warehouse": 1, "today": 2][tab] { dock.tab = v }
        if live && Speaker.silent { log.notice("[Dock] DOCK_DEMO_LIVE ignored: no talking agents") }
        if env["DOCK_DEMO_SHIFT_AUTO"] == "1" {
            let hold = env["DOCK_DEMO_HOLD"].flatMap(Double.init) ?? 3.5
            try? await Task.sleep(for: .seconds(env["DOCK_DEMO_START"].flatMap(Double.init) ?? 3))
            await dock.autoShift(hold: hold, outbound: env["DOCK_DEMO_OUTBOUND"] == "1")
        }
        if live && !Speaker.silent {
            try? await Task.sleep(for: .seconds(2))
            log.notice("[Dock] demo starting Talk to Dock")
            Live.shared.start(dock)
        }
    }
}

// MARK: - Shared pieces

struct BigButton: ButtonStyle {
    var color: Color = Color(hex: 0x5aa9ff)
    var prominent = true
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 58)
            .padding(.horizontal, 12)
            .foregroundStyle(prominent ? Color.black : color)
            .background(prominent ? color : color.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(prominent ? .clear : color.opacity(0.5)))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.35)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 14))
    }
}

extension View {
    func card() -> some View {
        padding(16).frame(maxWidth: .infinity, alignment: .leading).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
    }
}

struct CardHeader: View {
    let title: String
    var source: Source? = nil
    var ms: Int? = nil
    var trailing: String? = nil
    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.caption.bold()).foregroundStyle(.secondary).tracking(1)
            Spacer()
            if let trailing { Text(trailing).font(.caption.bold()) }
            if let source { SourceBadge(source: source) }
            if let ms { Text(String(format: "%.1f s", Double(ms) / 1000)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
        }
    }
}

/// "Gemini · Firebase AI Logic … 1.8 s", ticking from when the request for this photo really started; when the
/// answer lands the card header shows the real model time (CardHeader ms) and this view goes away.
struct CloudClock: View {
    let since: Date
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { ctx in
            Text("Gemini · Firebase AI Logic … " + String(format: "%.1f s", max(0, ctx.date.timeIntervalSince(since))))
                .font(.caption2.bold().monospacedDigit()).foregroundStyle(Color(hex: 0x5aa9ff))
        }
    }
}

struct SourceBadge: View {
    let source: Source
    /// Cloud work is named for what runs it, so the video can point at it.
    var text: String? = nil
    var body: some View {
        let c: Color = source == .onDevice ? .green : Color(hex: 0x5aa9ff)
        Label(text ?? (source == .onDevice ? "On device · Firebase AI Logic" : "Gemini · Firebase AI Logic"), systemImage: source == .onDevice ? "iphone" : "cloud")
            .font(.caption2.bold()).padding(.horizontal, 8).padding(.vertical, 4)
            .background(c.opacity(0.18), in: Capsule()).foregroundStyle(c)
            .accessibilityLabel(source == .onDevice ? "Read on this phone" : "Checked in the cloud")
    }
}

/// What Firebase just did (Gemini through Firebase AI Logic, Firestore writes the server acknowledged, Live voice),
/// each line on screen for 8 seconds.
struct FirebaseFeed: View {
    let events = FirebaseEvents.shared
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let shown = events.recent.filter { e in ctx.date.timeIntervalSince(e.at) < 8 }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(shown) { e in
                    Label(e.text, systemImage: e.ok ? e.icon : "exclamationmark.triangle.fill")
                        .font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.7)
                        .foregroundStyle(e.ok ? Color(hex: 0xffca28) : .orange)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.black.opacity(0.78), in: Capsule())
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(.easeOut(duration: 0.25), value: shown.map(\.id))
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

struct Chip: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text).font(.caption2.bold()).padding(.horizontal, 8).padding(.vertical, 5)
            .background(color.opacity(0.25), in: RoundedRectangle(cornerRadius: 7))
    }
}

struct Row: View {
    let key: String
    let value: String
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(key).foregroundStyle(.secondary).frame(width: 84, alignment: .leading)
            Text(value.isEmpty ? "—" : value).font(.callout.monospaced()).frame(maxWidth: .infinity, alignment: .leading)
        }.font(.callout).accessibilityElement(children: .combine)
    }
}

struct StepBar: View {
    let step: Dock.Step
    var body: some View {
        HStack(spacing: 6) {
            ForEach(Dock.Step.allCases, id: \.self) { s in
                let done = s.rawValue < step.rawValue || step == .done
                let current = s == step
                VStack(alignment: .leading, spacing: 6) {
                    Capsule().fill(done ? Color.green : current ? Color(hex: 0x5aa9ff) : .white.opacity(0.15)).frame(height: 5)
                    HStack(spacing: 4) {
                        Image(systemName: done ? "checkmark.circle.fill" : "\(s.rawValue + 1).circle\(current ? ".fill" : "")")
                        Text(s.title).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .font(.caption.weight(current ? .bold : .medium))
                    .foregroundStyle(done ? Color.green : current ? Color.primary : Color.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(step.rawValue + 1) of 4: \(step.title)")
        .animation(.snappy, value: step)
    }
}

struct VoiceToggle: View {
    let speaker = Speaker.shared
    var body: some View {
        if !Speaker.silent { Button { speaker.on.toggle() } label: {
            Image(systemName: speaker.on ? "speaker.wave.2.fill" : "speaker.slash.fill").frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(speaker.on ? "Spoken announcements on" : "Spoken announcements off") }
    }
}

/// "Talk to Dock": a live Gemini conversation; falls back to on-device push-to-talk.
struct VoiceBar: View {
    let dock: Dock
    let listener = Listener.shared
    let live = Live.shared

    @State private var expanded = false

    var liveOn: Bool { live.active || live.connecting }
    var hasPTT: Bool { dock.voiceHeard != nil || listener.listening || listener.error != nil || live.error != nil || dock.voiceBusy }

    /// Compact by design: the latest exchange in two lines next to the mic; tap for the full transcript.
    var body: some View {
        VStack(spacing: 6) {
            if expanded && !live.lines.isEmpty { livePanel }
            HStack(alignment: .center, spacing: 12) {
                Group {
                    if liveOn || !live.lines.isEmpty { liveSummary }
                    else if hasPTT { pttSummary }
                    else {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Talk to FireDock").font(.subheadline.bold())
                            Text(Speaker.silent ? "Tap, speak, tap again · answers as text" : "Hands-free: tap once and speak").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button { tap() } label: { micButton }
                    .accessibilityLabel(liveOn ? "End conversation with Dock" : listener.listening ? "Stop listening" : "Talk to Dock")
            }
        }
        .padding(.horizontal).padding(.vertical, 6)
        .background(.bar)
        .animation(.snappy, value: listener.listening)
        .animation(.snappy, value: liveOn)
        .animation(.snappy, value: expanded)
        .sensoryFeedback(.start, trigger: liveOn)
        .sensoryFeedback(.start, trigger: listener.listening)
    }

    var liveSummary: some View {
        let worker = live.lines.last { $0.role == .worker }?.text
        let reply = live.lines.last { $0.role == .dock }?.text
        let action = live.lines.last { $0.role == .action || $0.role == .failed }
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Circle().fill(live.active ? Color.red : Color.secondary).frame(width: 7, height: 7)
                Text(statusTitle).font(.caption.bold()).foregroundStyle(.secondary).lineLimit(1)
                if let action {
                    Label(action.text, systemImage: action.role == .action ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.caption2.bold()).lineLimit(1)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(action.role == .action ? Color.green : Color.orange)
                        .background((action.role == .action ? Color.green : Color.orange).opacity(0.15), in: Capsule())
                }
            }
            if let e = live.error { Text(e).font(.caption).foregroundStyle(.orange).lineLimit(2) }
            else {
                if let worker { Text("“\(worker.trimmingCharacters(in: .whitespaces))”").font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                if let reply { Text(reply.trimmingCharacters(in: .whitespaces)).font(.subheadline.weight(.semibold)).lineLimit(1) }
                if worker == nil && reply == nil && live.active { Text("Say something…").font(.caption).foregroundStyle(.secondary) }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { expanded.toggle() }
        .accessibilityElement(children: .combine)
        .accessibilityHint(expanded ? "Hides the conversation" : "Shows the whole conversation")
    }

    var pttSummary: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(listener.listening ? "Listening on this phone" : "Ask FireDock").font(.caption.bold()).foregroundStyle(.secondary)
                if let s = dock.voiceSource { SourceBadge(source: s).scaleEffect(0.85) }
                Spacer(minLength: 0)
                if !listener.listening {
                    Button { dock.voiceHeard = nil; dock.voiceAnswer = nil; listener.error = nil; live.error = nil } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 32, height: 28)
                    }.accessibilityLabel("Close")
                }
            }
            if let e = live.error ?? listener.error { Text(e).font(.caption).foregroundStyle(.orange).lineLimit(2) }
            let heard = listener.listening ? listener.transcript : (dock.voiceHeard ?? "")
            if !heard.isEmpty { Text("“\(heard)”").font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            if dock.voiceBusy { HStack(spacing: 4) { ProgressView().controlSize(.mini); Text("Thinking…").font(.caption) } }
            else if let a = dock.voiceAnswer, !listener.listening { Text(a).font(.subheadline.weight(.semibold)).lineLimit(2) }
        }
    }

    func tap() {
        // No talking agents: the mic is on-device push-to-talk (speech in, text out); Gemini Live audio replies are off.
        if listener.listening { listener.finish(); return }
        if Speaker.silent { listener.start(); return }
        live.toggle(dock)
    }

    var statusTitle: String {
        if live.connecting { return "Connecting to Dock…" }
        if live.active { return live.speaking ? "Dock is talking" : "Listening · just talk" }
        if listener.listening { return "Listening on this phone" }
        return "Talk to FireDock"
    }
    var statusDetail: String {
        if liveOn { return "Say \"put it away\", \"it's damaged\", \"where are Novak's parcels?\" Tap to end." }
        if listener.listening { return "Say confirm, next, repeat, print label, damaged, or ask a question" }
        return Speaker.silent ? "Tap, speak, tap again · answers as text" : "Hands-free: tap once and speak"
    }

    var micButton: some View {
        let on = liveOn || listener.listening
        return ZStack {
            if live.active {
                Circle().stroke(Color.red.opacity(0.5), lineWidth: 3).frame(width: 54, height: 54)
                    .phaseAnimator([false, true]) { v, up in v.scaleEffect(up ? 1.35 : 1).opacity(up ? 0 : 1) }
                        animation: { _ in .easeOut(duration: 1.1) }
            }
            if live.connecting { ProgressView().tint(.white) }
            else {
                Image(systemName: live.active ? (live.speaking ? "waveform" : "mic.fill") : listener.listening ? "waveform" : "mic.fill")
                    .font(.title2.bold())
                    .foregroundStyle(on ? Color.black : Color.white)
                    .symbolEffect(.variableColor.iterative, isActive: live.speaking || listener.listening)
            }
        }
        .frame(width: 58, height: 58)
        .background(on ? Color.red : Color.white.opacity(0.14), in: Circle())
    }

    var livePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("TALK TO DOCK").font(.caption2.bold()).foregroundStyle(.secondary).tracking(1)
                if liveOn { SourceBadge(source: .cloud, text: "Gemini Live · Firebase AI Logic") }
                Spacer()
                Button { expanded = false; if !liveOn { live.clear() } } label: {
                    Image(systemName: liveOn ? "chevron.down.circle.fill" : "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 32, height: 32)
                }.accessibilityLabel(liveOn ? "Hide transcript" : "Close transcript")
            }
            if let e = live.error { Text(e).font(.footnote).foregroundStyle(.orange) }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(live.lines) { l in line(l).id(l.id) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 150)
                .onChange(of: live.lines) { if let id = live.lines.last?.id { withAnimation { proxy.scrollTo(id, anchor: .bottom) } } }
            }
            if live.lines.isEmpty && live.active { Text("Say something…").font(.callout).foregroundStyle(.secondary) }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    @ViewBuilder func line(_ l: LiveLine) -> some View {
        switch l.role {
        case .worker:
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "person.fill").foregroundStyle(.secondary).font(.caption)
                Text(l.text).font(.callout).foregroundStyle(.secondary)
            }.accessibilityLabel("You said: \(l.text)")
        case .dock:
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "waveform").foregroundStyle(Color(hex: 0x5aa9ff)).font(.caption)
                Text(l.text).font(.callout.weight(.semibold))
            }.accessibilityLabel("Dock: \(l.text)")
        case .action, .failed:
            Label(l.text, systemImage: l.role == .action ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.caption.bold()).padding(.horizontal, 10).padding(.vertical, 6)
                .foregroundStyle(l.role == .action ? Color.green : Color.orange)
                .background((l.role == .action ? Color.green : Color.orange).opacity(0.15), in: Capsule())
        }
    }

    var pttPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(listener.listening ? "LISTENING" : "ASK DOCK").font(.caption2.bold()).foregroundStyle(.secondary).tracking(1)
                if listener.listening && listener.onDevice { Text("on this phone").font(.caption2).foregroundStyle(.green) }
                Spacer()
                if let s = dock.voiceSource { SourceBadge(source: s) }
                if let ms = dock.voiceMs { Text(String(format: "%.1f s", Double(ms) / 1000)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
                if !listener.listening {
                    Button { dock.voiceHeard = nil; dock.voiceAnswer = nil; listener.error = nil; live.error = nil } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 32, height: 32)
                    }.accessibilityLabel("Close")
                }
            }
            if let e = live.error { Text(e).font(.footnote).foregroundStyle(.orange) }
            if let e = listener.error { Text(e).font(.footnote).foregroundStyle(.orange) }
            let heard = listener.listening ? listener.transcript : (dock.voiceHeard ?? "")
            if !heard.isEmpty { Text("“\(heard)”").font(.callout.italic()) }
            if dock.voiceBusy { HStack { ProgressView(); Text("Thinking…").font(.footnote).foregroundStyle(.secondary) } }
            if let a = dock.voiceAnswer, !listener.listening { Text(a).font(.callout.weight(.semibold)) }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

// MARK: - Receive tab

struct ReceiveView: View {
    let dock: Dock
    @State private var showCamera = false
    @State private var sample = 0
    @State private var zoom: UIImage?

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 16) {
                        StepBar(step: dock.step).id("top")
                        switch dock.step {
                        case .scan: scanStep
                        case .inspect: inspectStep
                        case .putAway: putAwayStep
                        case .done: doneStep
                        }
                    }.padding()
                }
                .onChange(of: dock.step) { withAnimation { proxy.scrollTo("top", anchor: .top) } }
                .onChange(of: dock.scrollTo) { _, id in if let id { withAnimation(.easeInOut(duration: 0.6)) { proxy.scrollTo(id, anchor: .top) }; dock.scrollTo = nil } }
            }
            .safeAreaInset(edge: .bottom) { VoiceBar(dock: dock) }
            .navigationTitle("Receive")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Label(dock.deviceModel, systemImage: dock.deviceReady ? "cpu.fill" : "cpu")
                        .labelStyle(.titleAndIcon).font(.caption2).foregroundStyle(dock.deviceReady ? .green : .orange)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { dock.pickingBusiness = true } label: { Label(dock.business.title, systemImage: dock.business.symbol).labelStyle(.iconOnly) }
                        .accessibilityLabel("Business: \(dock.business.title). Change")
                    VoiceToggle()
                    if dock.step != .scan && dock.step != .done {
                        Button { dock.cancel() } label: { Image(systemName: "arrow.counterclockwise").frame(minWidth: 44, minHeight: 44) }
                            .accessibilityLabel("Start over")
                    }
                }
            }
            .sheet(isPresented: $showCamera) { CameraPicker { img in dock.takeFromCamera(img) }.ignoresSafeArea() }
            .fullScreenCover(isPresented: Binding(get: { zoom != nil }, set: { if !$0 { zoom = nil } })) {
                ZStack(alignment: .topTrailing) {
                    Color.black.ignoresSafeArea()
                    if let z = zoom { Image(uiImage: z).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity) }
                    Button { zoom = nil } label: {
                        Image(systemName: "xmark.circle.fill").font(.largeTitle).foregroundStyle(.white.opacity(0.85)).frame(width: 64, height: 64)
                    }.accessibilityLabel("Close")
                }
                .onTapGesture { zoom = nil }
            }
            .sensoryFeedback(.success, trigger: dock.savedCount)
            .sensoryFeedback(.warning, trigger: dock.why)
            .sensoryFeedback(.selection, trigger: dock.step)
        }
    }

    // Step 1
    @ViewBuilder var scanStep: some View {
        if let photo = dock.labelPhoto {
            // The label is what was read: show it big (about 40% of the screen), tap for full screen.
            Image(uiImage: photo).resizable().scaledToFit()
                .frame(maxWidth: .infinity)
                .containerRelativeFrame(.vertical) { h, _ in h * 0.4 }
                .background(.black, in: RoundedRectangle(cornerRadius: 16))
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(alignment: .bottom) {
                    if let b = dock.busy {
                        HStack(spacing: 8) {
                            ProgressView().tint(.white); Text(b).foregroundStyle(.white)
                            if let t = dock.cloudSince { CloudClock(since: t) }
                        }
                            .font(.callout.weight(.medium)).padding(10).frame(maxWidth: .infinity).background(.black.opacity(0.6))
                            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 16, bottomTrailingRadius: 16))
                    }
                }
                .onTapGesture { zoom = photo }
                .accessibilityLabel("Scanned label")
                .accessibilityHint("Shows the label full screen")
                .accessibilityAddTraits(.isButton)
            HStack(spacing: 8) {
                Button { showCamera = true } label: { Label("Rescan", systemImage: "camera.viewfinder").frame(maxWidth: .infinity, minHeight: 44) }
                    .buttonStyle(.bordered).tint(Color(hex: 0x5aa9ff))
                Button { loadSample() } label: { Label("Sample", systemImage: "photo.on.rectangle").frame(maxWidth: .infinity, minHeight: 44) }
                    .buttonStyle(.bordered).tint(.secondary)
            }
            .font(.subheadline.weight(.semibold))
            .disabled(dock.busy != nil)
        } else {
            viewer(nil, hint: "Point at the shipping label", icon: "barcode.viewfinder")
            captureButtons(title: "Scan label", icon: "camera.viewfinder")
        }
        errorText
        if let l = dock.label { customerCard(l) }
    }

    // Step 2
    @ViewBuilder var inspectStep: some View {
        if let l = dock.label { customerSummary(l) }
        if let photo = dock.packagePhoto {
            if let box = dock.boxPhoto { openedBoxStrip(box) }
            photoStrip(photo, retake: dock.contentsMode ? "Retake contents" : "Retake", icon: "camera")
        } else {
            viewer(nil, hint: "Show the whole parcel", icon: "shippingbox")
            captureButtons(title: "Photograph parcel", icon: "camera")
        }
        errorText
        // Lead with the result: condition, where it goes, then the next action; customs and labels below.
        if let p = dock.inspection {
            packageCard(p)
            if dock.noParcel {
                VStack(alignment: .leading, spacing: 10) {
                    Label("No box in that photo. Retake the box photo.", systemImage: "camera.badge.ellipsis")
                        .font(.headline).foregroundStyle(.orange)
                    Button { showCamera = true } label: { Label("Retake the box photo", systemImage: "camera") }
                        .buttonStyle(BigButton(color: .orange))
                }.card()
            } else {
                if dock.contentsUnknown && !dock.contentsCheck { openBoxCard }
                contentsCard(p.inspection)
                if let plan = dock.packPlan { packCard(plan) }
                if let loc = dock.location { goesTo(loc) }
            }
        }
        if dock.inspection != nil || dock.inspectFailed {
            Button { dock.goPutAway() } label: {
                Label(dock.inspection == nil ? "Put away without inspection" : "Continue to put away", systemImage: "arrow.right.circle.fill")
            }
            .buttonStyle(BigButton())
            .disabled(!dock.canPutAway)
        }
        if let p = dock.inspection, !dock.noParcel {
            if dock.isDamaged { claimCard.id("claim") }
            if dock.business.customs { customsCard(p.inspection).id("customs") }
            if let d = dock.declaration { declarationCard(d).id("paper") }
            labelsCard.id("labels")
        }
    }

    // Step 3
    @ViewBuilder var putAwayStep: some View {
        if let loc = dock.location {
            LocationTile(location: loc, suite: dock.label?.read.suite ?? "")
            VStack(alignment: .leading, spacing: 10) {
                CardHeader(title: "WAREHOUSE", trailing: dock.inventory.live ? "LIVE" : "ON THIS PHONE")
                WarehouseMap(occupancy: dock.inventory.perCell, target: Warehouse.cell(loc.code), targetZone: loc.zone)
                MapLegend(inventory: dock.inventory)
            }.card()
            HStack(spacing: 10) {
                if let img = dock.receivingImage {
                    ShareLink(item: Image(uiImage: img), preview: SharePreview("Receiving label \(dock.rid)", image: Image(uiImage: img))) {
                        Label("Print receiving label", systemImage: "printer.fill").multilineTextAlignment(.center)
                    }.buttonStyle(BigButton(prominent: false))
                }
                if let img = dock.contentsLabelImage() {
                    ShareLink(item: Image(uiImage: img), preview: SharePreview("Contents label", image: Image(uiImage: img))) {
                        Label("Print contents label", systemImage: "doc.text").multilineTextAlignment(.center)
                    }.buttonStyle(BigButton(prominent: false))
                }
            }
            if dock.condition != "major_damage" {
                Button { dock.markDamaged() } label: { Label("Mark damaged", systemImage: "exclamationmark.triangle") }
                    .buttonStyle(BigButton(color: Zone.cage.color, prominent: false))
            }
            Button { dock.confirm() } label: { Label("Confirm put away", systemImage: "checkmark.circle.fill") }
                .buttonStyle(BigButton(color: .green))
                .accessibilityHint("Saves the receipt with location \(loc.code)")
        }
    }

    // Step 4
    @ViewBuilder var doneStep: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 96)).foregroundStyle(.green)
                .symbolEffect(.bounce, value: dock.savedCount)
            if let s = dock.saved {
                Text("\(s.rid) → \(s.code)").font(.title2.monospaced().bold()).minimumScaleFactor(0.6).lineLimit(1)
                Text(s.zone.name).font(.headline).foregroundStyle(s.zone.color)
            }
            Text(Cloud.enabled ? "Saved to Firestore · next scan in a moment" : "Saved on this phone · next scan in a moment")
                .font(.footnote).foregroundStyle(.secondary)
            Button { dock.next() } label: { Label("Next parcel", systemImage: "arrow.right") }.buttonStyle(BigButton())
        }
        .padding(.vertical, 24)
        .accessibilityElement(children: .combine)
    }

    // MARK: pieces

    func viewer(_ photo: UIImage?, hint: String, icon: String) -> some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 16).fill(.black).aspectRatio(4 / 3, contentMode: .fit)
                .overlay {
                    if photo == nil {
                        Image(systemName: icon).font(.system(size: 56, weight: .light)).foregroundStyle(.white.opacity(0.25))
                    }
                }
            if let p = photo {
                Image(uiImage: p).resizable().scaledToFill().frame(maxWidth: .infinity).aspectRatio(4 / 3, contentMode: .fit).clipped()
            }
            HStack(spacing: 8) {
                if dock.busy != nil { ProgressView().tint(.white) }
                Text(dock.busy ?? hint).font(.callout.weight(.medium)).foregroundStyle(.white)
                if dock.busy != nil, let t = dock.cloudSince { CloudClock(since: t) }
            }.padding(12).frame(maxWidth: .infinity).background(.black.opacity(0.6))
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.08)))
        .accessibilityElement(children: .combine)
    }

    /// Sealed box, contents unknown: open it and photograph the goods (the box's damage grade and size are kept).
    var openBoxCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Contents unknown. Open the box and photograph what is inside.", systemImage: "shippingbox")
                .font(.headline).foregroundStyle(.orange)
            Button { dock.contentsMode = true; showCamera = true } label: { Label("Photograph contents", systemImage: "camera") }
                .buttonStyle(BigButton(color: .orange))
                .disabled(dock.busy != nil)
        }.card()
    }

    /// The box as received, above the contents photo, once the box was opened.
    func openedBoxStrip(_ box: UIImage) -> some View {
        HStack(spacing: 12) {
            Image(uiImage: box).resizable().scaledToFill()
                .frame(width: 128, height: 96).clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.1)))
                .accessibilityLabel("Box photo")
            VStack(alignment: .leading, spacing: 2) {
                Text("BOX AS RECEIVED").font(.caption2.bold()).foregroundStyle(.secondary).tracking(1)
                Text(dock.boxCheck.map { dock.conditionText($0.inspection.condition) } ?? "").font(.subheadline.weight(.semibold))
                Text("Opened · contents below").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    /// What is inside and its tariff code, at a glance.
    func contentsCard(_ i: Inspection) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            CardHeader(title: dock.preliminary ? "CONTENTS · PRELIMINARY" : "CONTENTS")
            Text(i.customsDescription.isEmpty ? i.contents : i.customsDescription).font(.title3.weight(.semibold))
            if i.quantity > 0 { Text("Qty \(i.quantity)").font(.subheadline).foregroundStyle(.secondary) }
            let hs = dock.hs6Dotted.map { "HS \($0)" } ?? "HS —"
            Text(hs + (dock.htsPick.map { " · HTS \($0.hts_code)" } ?? "")).font(.title3.monospaced().bold()).minimumScaleFactor(0.6).lineLimit(1)
            if dock.htsPick != nil {
                Label(dock.htsAgrees ? "CBP rulings classifier agrees with Gemini" : "Classifier and Gemini disagree: check the code",
                      systemImage: dock.htsAgrees ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.caption.bold()).foregroundStyle(dock.htsAgrees ? .green : .orange)
            } else if dock.htsTried {
                Label("No HTS line found: Gemini HS-6", systemImage: "exclamationmark.triangle.fill").font(.caption.bold()).foregroundStyle(.orange)
            } else if dock.htsLooking {
                HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Looking up HTS…").font(.caption) }
            }
            ForEach(dock.ragSteps, id: \.self) { step in
                Label(step, systemImage: step.hasPrefix("Retrieved") ? "doc.text.magnifyingglass" : "sparkles").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .card()
        .accessibilityElement(children: .combine)
    }

    /// How to pack it for the international leg (Gemini's proposal after the deterministic rules).
    func packCard(_ p: Packing.Plan) -> some View {
        var chips: [(String, Color)] = [(p.boxName.uppercased(), Color(hex: 0x5aa9ff))]
        if p.voidFill { chips.append(("VOID FILL", .gray)) }
        if p.fragile { chips.append(("FRAGILE", .yellow)) }
        chips += p.extras.map { ($0.uppercased(), Color.yellow) }
        return VStack(alignment: .leading, spacing: 8) {
            CardHeader(title: "PACK AS")
            if p.doNotShip {
                Label(p.summary, systemImage: "xmark.octagon.fill").font(.headline).foregroundStyle(.red)
            } else {
                FlowChips(items: chips)
                Text(p.summary).font(.subheadline.weight(.semibold))
                if !p.battery.isEmpty { Label(p.battery, systemImage: "bolt.trianglebadge.exclamationmark.fill").font(.subheadline.bold()).foregroundStyle(.red) }
            }
            if !p.carrierNotes.isEmpty { Text(p.carrierNotes).font(.footnote).foregroundStyle(.secondary) }
        }
        .card()
        .accessibilityElement(children: .combine)
    }

    /// Taken photo as a small thumbnail with the busy state and retake / sample next to it.
    func photoStrip(_ photo: UIImage, retake: String, icon: String) -> some View {
        HStack(spacing: 12) {
            Image(uiImage: photo).resizable().scaledToFill()
                .frame(width: 128, height: 96).clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.1)))
                .accessibilityLabel("Photo taken")
            VStack(alignment: .leading, spacing: 8) {
                if let b = dock.busy {
                    HStack(spacing: 6) {
                        ProgressView(); Text(b).font(.subheadline.weight(.medium)).lineLimit(2)
                        if let t = dock.cloudSince { CloudClock(since: t) }
                    }
                }
                HStack(spacing: 8) {
                    Button { showCamera = true } label: { Label(retake, systemImage: icon).frame(minHeight: 44) }
                        .buttonStyle(.bordered).tint(Color(hex: 0x5aa9ff))
                    Button { loadSample() } label: { Label("Sample", systemImage: "photo.on.rectangle").frame(minHeight: 44) }
                        .buttonStyle(.bordered).tint(.secondary)
                }
                .font(.subheadline.weight(.semibold))
                .disabled(dock.busy != nil)
            }
            Spacer(minLength: 0)
        }
    }

    /// Where the parcel will go, right under the inspection result.
    func goesTo(_ loc: Warehouse.Decision) -> some View {
        Button { dock.goPutAway() } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("GOES TO").font(.caption2.bold()).tracking(1)
                    Text(loc.code).font(.system(size: 40, weight: .heavy, design: .monospaced)).minimumScaleFactor(0.5).lineLimit(1)
                    Text(loc.zone.name).font(.subheadline.weight(.semibold))
                }
                Spacer()
                Image(systemName: loc.zone.symbol).font(.title)
            }
            .foregroundStyle(.black)
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(loc.zone.color, in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .disabled(!dock.canPutAway)
        .accessibilityLabel("Goes to \(loc.code.map(String.init).joined(separator: " ")), \(loc.zone.name)")
    }

    func captureButtons(title: String, icon: String) -> some View {
        HStack(spacing: 10) {
            Button { showCamera = true } label: { Label(title, systemImage: icon) }.buttonStyle(BigButton())
            Button { loadSample() } label: { Label("Sample", systemImage: "photo.on.rectangle") }
                .buttonStyle(BigButton(prominent: false)).frame(width: 130)
        }.disabled(dock.busy != nil)
    }

    @ViewBuilder var errorText: some View {
        if let e = dock.error {
            Label(e, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    func customerCard(_ l: LabelResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CardHeader(title: dock.business.usesSuites ? "CUSTOMER" : "DELIVERY", source: l.source, ms: l.ms)
            if dock.business.usesSuites {
                Text(customerName(l)).font(.largeTitle.bold()).minimumScaleFactor(0.6).lineLimit(1)
                Text(l.read.suite).font(.title2.monospaced().bold()).foregroundStyle(.green)
                Label(matchText, systemImage: matchIcon).font(.subheadline.weight(.semibold)).foregroundStyle(matchColor)
            } else {
                Text(l.read.sender.isEmpty ? "Sender not printed" : l.read.sender).font(.largeTitle.bold()).minimumScaleFactor(0.6).lineLimit(1)
                Label("Delivery for this " + dock.business.title.lowercased(), systemImage: "checkmark.seal.fill").font(.subheadline.weight(.semibold)).foregroundStyle(.green)
            }
            Divider().padding(.vertical, 2)
            Row(key: "Carrier", value: l.read.carrier)
            Row(key: "Tracking", value: l.read.tracking)
            if l.barcodes.contains(where: { Rules.norm($0).contains(Rules.norm(l.read.tracking)) }) {
                Label("Barcode matches tracking", systemImage: "barcode").font(.caption).foregroundStyle(.green)
            }
            Row(key: "From", value: l.read.sender)
            Row(key: "Weight", value: l.read.weight)
            Row(key: "Fragile", value: l.read.fragile ? "YES" : "no")
            if !dock.why.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(dock.why, id: \.self) { w in Label(w, systemImage: "exclamationmark.triangle.fill") }
                }.font(.subheadline.weight(.semibold)).foregroundStyle(.orange).padding(.top, 4)
                if Cloud.enabled && l.source == .onDevice && dock.step == .scan {
                    Text("Send the label photo to the cloud to re-read it? It contains the customer's name and address.").font(.footnote)
                    HStack(spacing: 10) {
                        Button { if let cg = dock.labelPhoto?.uprightCG() { dock.readLabel(cg, forceCloud: true) } } label: {
                            Label("Re-read in cloud", systemImage: "cloud")
                        }.buttonStyle(BigButton())
                        Button { dock.step = .inspect } label: { Text("Keep, continue") }.buttonStyle(BigButton(prominent: false))
                    }.disabled(dock.busy != nil)
                }
            }
        }.card()
    }

    func customerSummary(_ l: LabelResult) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if let p = dock.labelPhoto {
                // At least half the width through Inspect, so viewers see what was read; tap for full screen.
                Image(uiImage: p).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 170)
                    .background(.black, in: RoundedRectangle(cornerRadius: 10))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.12)))
                    .onTapGesture { zoom = p }
                    .accessibilityLabel("Scanned label")
                    .accessibilityHint("Shows the label full screen")
                    .accessibilityAddTraits(.isButton)
            }
            VStack(alignment: .leading, spacing: 4) {
                if dock.business.usesSuites {
                    Text(dock.shortName.isEmpty ? "Unknown customer" : dock.shortName).font(.headline)
                    Text(l.read.suite).font(.title3.monospaced().bold()).foregroundStyle(.green).minimumScaleFactor(0.7).lineLimit(1)
                    Text("→ \(dock.countryName)").font(.subheadline.bold()).lineLimit(2).minimumScaleFactor(0.7)
                } else {
                    Text(l.read.sender.isEmpty ? "Delivery" : l.read.sender).font(.headline).lineLimit(2).minimumScaleFactor(0.7)
                    Text(l.read.carrier + " · " + l.read.weight).font(.subheadline.bold()).foregroundStyle(.green).lineLimit(1)
                    if dock.business.customs {
                        Menu {
                            ForEach(Business.destinations, id: \.self) { c in Button(Dock.countryFull(c)) { dock.shipTo = c } }
                        } label: {
                            Label("Ship to " + dock.countryFull, systemImage: "globe").font(.subheadline.bold())
                                .padding(.horizontal, 10).padding(.vertical, 6).background(Color(hex: 0x5aa9ff).opacity(0.2), in: Capsule())
                        }.disabled(dock.inspection != nil || dock.busy != nil)
                    }
                }
                if !dock.why.isEmpty { Label("\(dock.why.count) to check", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange) }
                else { Label(dock.business.usesSuites ? "on file" : "label read", systemImage: "checkmark.seal.fill").font(.caption).foregroundStyle(.green) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }.card()
    }

    func packageCard(_ r: InspectResult) -> some View {
        let p = r.inspection
        let hs = Rules.hsLookup(p.hs6)
        let c = dock.condition
        let color: Color = c == "intact" ? .green : (c == "minor_damage" || c == "needs_review") ? .orange : .red
        let flags = Array(Set(p.handling + ((dock.label?.read.fragile ?? false) ? ["fragile"] : []))).sorted()
        var chips: [(String, Color)] = p.restricted ? [("RESTRICTED FOR AIR", .red)] : []
        chips += flags.map { ($0.replacingOccurrences(of: "_", with: " ").uppercased(), Color.gray) }
        if p.photosNeeded { chips.append(("PHOTOS TO CUSTOMER", .gray)) }
        return VStack(alignment: .leading, spacing: 8) {
            CardHeader(title: dock.contentsCheck ? "OPENED BOX" : "PACKAGE", source: r.source, ms: r.ms, trailing: dock.preliminary ? "PRELIMINARY" : nil)
            if dock.preliminary {
                Label("Cloud busy: quick on-device look. It waits on hold until the cloud re-checks it.", systemImage: "clock.badge.exclamationmark")
                    .font(.footnote.weight(.semibold)).foregroundStyle(.orange)
                Row(key: "Preliminary", value: p.condition.replacingOccurrences(of: "_", with: " "))
            }
            HStack(spacing: 10) {
                Image(systemName: c == "intact" ? "checkmark.seal.fill" : "exclamationmark.triangle.fill").font(.title)
                VStack(alignment: .leading, spacing: 0) {
                    Text(dock.conditionText(c).uppercased()).font(.title.bold()).minimumScaleFactor(0.6).lineLimit(1)
                    if dock.markedDamaged { Text("marked by worker").font(.caption) }
                }
                Spacer()
                if !p.sizeClass.isEmpty { Chip(text: p.sizeClass.uppercased(), color: .gray) }
            }
            .foregroundStyle(color)
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
            .accessibilityElement(children: .combine)
            Row(key: "Contents", value: p.contents)
            if dock.business.customs { Row(key: "HS code", value: hs.map { "\($0.0) — \($0.1)" } ?? (p.hs6.isEmpty ? "—" : "\(p.hs6) (not a valid HS-6 code)")) }
            else if p.quantity > 0 { Row(key: "Count", value: "\(p.quantity)") }
            if !p.damageNotes.isEmpty { Row(key: "Damage", value: p.damageNotes) }
            if !chips.isEmpty { FlowChips(items: chips) }
            if !p.packing.isEmpty { Label(p.packing, systemImage: "shippingbox").font(.footnote) }
        }.card()
    }

    /// The paperwork, ready to send or paste into the carrier's form.
    func declarationCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CardHeader(title: "CUSTOMS PAPERWORK", trailing: "→ \(dock.countryName)")
            Text(text).font(.footnote.monospaced()).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            ShareLink(item: text) { Label("Send the declaration", systemImage: "square.and.arrow.up").font(.subheadline.bold()) }
        }.card()
    }

    /// Damaged delivery: Firebase AI writes the claim to the carrier, ready to send with the photo.
    @ViewBuilder var claimCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let c = dock.claim {
                CardHeader(title: "DAMAGE CLAIM", source: c.source, ms: c.ms)
                Text("To: \(c.to)").font(.subheadline.bold())
                Text(c.subject).font(.subheadline.weight(.semibold))
                Text(c.message).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                HStack(spacing: 10) {
                    Chip(text: "ASKS FOR: " + c.ask.uppercased(), color: .orange)
                    Spacer()
                    ShareLink(item: c.text) { Label("Send", systemImage: "square.and.arrow.up").font(.subheadline.bold()) }
                }
            } else {
                CardHeader(title: "DAMAGE CLAIM")
                Text("Damaged on arrival. Have the claim written from this photo and the label.").font(.footnote).foregroundStyle(.secondary)
                Button { Task { await dock.draftClaim() } } label: {
                    if dock.claimBusy { HStack(spacing: 8) { ProgressView(); Text("Firebase AI is writing the claim…") } }
                    else { Label("Write the damage claim", systemImage: "doc.text.fill") }
                }
                .buttonStyle(BigButton(color: .orange)).disabled(dock.claimBusy)
            }
        }.card()
    }

    func customsCard(_ p: Inspection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CardHeader(title: "CUSTOMS", trailing: "→ \(dock.countryName)")
            Row(key: "Goods", value: p.customsDescription)
            Row(key: "Qty", value: "\(p.quantity)")
            if let h = dock.htsPick, !Dock.hs6Text(h.hts_code).isEmpty {
                Row(key: "HS code", value: Dock.hs6Text(h.hts_code) + " · the international 6 digits, used on the declaration")
                Text("US tariff lines and CBP rulings the classification rests on:").font(.caption).foregroundStyle(.secondary)
            }
            if p.customsDescription.lowercased() == "unknown" || p.contents.lowercased() == "unknown" {
                Label("Contents unknown: open and inspect, or ask the customer for the invoice before customs.", systemImage: "questionmark.diamond.fill")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if let c = dock.hts, !c.isEmpty {
                ForEach(c, id: \.self) { h in
                    Button { dock.htsPick = h } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: dock.htsPick == h ? "checkmark.circle.fill" : "circle").font(.title3)
                                .foregroundStyle(dock.htsPick == h ? Color(hex: 0x5aa9ff) : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(h.hts_code).font(.callout.monospaced().bold())
                                Text(h.description).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                                if !h.rulings.isEmpty {
                                    Text("CBP " + h.rulings.prefix(3).joined(separator: ", ")).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 0)
                        }.padding(.vertical, 6).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                // Two independent reads of the goods: Gemini's HS-6 from the photo, and the CBP rulings search.
                Label(dock.htsAgrees ? "Photo read and rulings search agree on the heading" : "Picked from the retrieved rulings; tap another line to change it",
                      systemImage: dock.htsAgrees ? "checkmark.circle" : "doc.text.magnifyingglass")
                    .font(.caption).foregroundStyle(dock.htsAgrees ? .green : .secondary)
            } else if dock.htsTried {
                Text("No HTS line found: using Gemini HS-6 \(p.hs6)").font(.caption).foregroundStyle(.orange)
            }
            let v = p.destinationVerdict
            Chip(text: v.uppercased() + " TO \(dock.countryName)", color: v == "allowed" ? .green : v == "restricted" ? .orange : .red)
            if !p.destinationNote.isEmpty { Text(p.destinationNote).font(.footnote) }
        }.card()
    }

    var labelsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            CardHeader(title: "LABELS TO APPLY")
            ForEach(dock.shipLabels, id: \.self) { l in
                HStack(spacing: 10) {
                    Text(l.title).font(.caption.bold()).padding(8).frame(minWidth: 130, alignment: .leading)
                        .background(labelColor(l.color).opacity(0.4), in: RoundedRectangle(cornerRadius: 7))
                    Text(l.detail).font(.caption)
                }
            }
        }.card()
    }
    func labelColor(_ c: String) -> Color { switch c { case "red": .red; case "orange": .orange; case "yellow": .yellow; default: .gray } }

    func customerName(_ l: LabelResult) -> String {
        switch dock.match { case .match(let c), .corrected(let c, _), .nameMismatch(let c): c.name; case .unknown: l.read.recipient }
    }
    var matchText: String {
        switch dock.match {
        case .match: "Customer on file"
        case .corrected(_, let from): "Corrected from \(from)"
        case .nameMismatch: "Name does not match suite"
        case .unknown: "Suite not on file"
        }
    }
    var matchIcon: String { switch dock.match { case .match: "checkmark.seal.fill"; case .corrected: "wand.and.stars"; default: "xmark.octagon.fill" } }
    var matchColor: Color { switch dock.match { case .match: .green; case .corrected: .orange; default: .red } }

    func loadSample() { dock.useSample() }
}

/// Wrapping row of chips.
struct FlowChips: View {
    let items: [(String, Color)]
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { ForEach(items.indices, id: \.self) { Chip(text: items[$0].0, color: items[$0].1) } }
            VStack(alignment: .leading, spacing: 6) { ForEach(items.indices, id: \.self) { Chip(text: items[$0].0, color: items[$0].1) } }
        }
    }
}

struct LocationTile: View {
    let location: Warehouse.Decision
    let suite: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(location.zone.name.uppercased(), systemImage: location.zone.symbol).font(.headline).tracking(1)
                Spacer()
                Text(suite).font(.subheadline.monospaced().bold())
            }
            Text(location.code)
                .font(.system(size: 88, weight: .heavy, design: .monospaced))
                .minimumScaleFactor(0.4).lineLimit(1)
                .contentTransition(.numericText())
            ForEach(location.why, id: \.self) { w in Label(w, systemImage: "arrow.turn.down.right").font(.subheadline.weight(.medium)) }
            if let by = location.by {
                Label((by == .cloud ? "Gemini · Firebase AI Logic" : "On device · Firebase AI Logic") + " chose this" + (location.ms.map { String(format: " · %.1f s", Double($0) / 1000) } ?? ""),
                      systemImage: by == .cloud ? "cloud" : "iphone")
                    .font(.caption.bold()).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5).background(.black.opacity(0.75), in: Capsule())
            }
        }
        .foregroundStyle(.black)
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background(location.zone.color, in: RoundedRectangle(cornerRadius: 20))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Put away at \(location.code.map(String.init).joined(separator: " ")), \(location.zone.name). \(location.why.joined(separator: ", "))")
        .animation(.snappy, value: location)
    }
}

// MARK: - Warehouse map

/// Shelf aisles A–F × 12 bays, floor spots, and the DG / damage cage / hold blocks.
/// Everything is laid out in units of one cell so the drawing keeps its shape at any width.
struct WarehouseMap: View {
    let occupancy: [String: Int]
    var target: String? = nil
    var targetZone: Zone? = nil
    /// Several pulsing cells at once (the pick path, a "show me" answer).
    var targets: Set<String> = []
    /// Tap on a cell ("A-03", "FL-07").
    var onTapCell: ((String) -> Void)? = nil
    var L = Warehouse.layout
    private var pulsing: Bool { target != nil || !targets.isEmpty }

    static let unitsWide: CGFloat = 13
    static let unitsHigh: CGFloat = 11.8

    var body: some View {
        TimelineView(.animation(paused: !pulsing)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            let pulse = !pulsing ? 0 : (sin(t * 2 * .pi / 1.1) + 1) / 2
            Canvas { ctx, size in draw(ctx, size: size, pulse: pulse) }
        }
        .aspectRatio(Self.unitsWide / Self.unitsHigh, contentMode: .fit)
        .overlay {
            if let onTapCell {
                GeometryReader { geo in
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture(coordinateSpace: .local) { p in
                            if let key = Self.hit(p, size: geo.size, L) { onTapCell(key) }
                        }
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel(pulsing ? "Warehouse map, highlighted: " + ([target].compactMap { $0 } + targets.sorted()).joined(separator: ", ") : "Warehouse map")
    }

    /// One walk over the layout, used for drawing and for hit-testing taps.
    struct Cell { let key: String; let zone: Zone; let capacity: Int; let rect: CGRect }
    struct Caption { let text: String; let at: CGPoint; let size: CGFloat; let color: Color; let leading: Bool; let mono: Bool }

    static func layout(_ size: CGSize, _ L: Warehouse.Layout) -> (cells: [Cell], captions: [Caption]) {
        let u = size.width / unitsWide
        let gap = u * 0.12
        var y: CGFloat = 0
        var cells: [Cell] = [], caps: [Caption] = []
        func header(_ s: String, x: CGFloat, color: Color) {
            caps.append(Caption(text: s, at: CGPoint(x: x, y: y + u * 0.35), size: max(8, u * 0.42), color: color, leading: true, mono: false))
        }
        // Shelf
        header(Zone.shelf.name.uppercased(), x: u, color: Zone.shelf.color)
        y += u * 0.8
        let rowH = u * 0.68
        for a in L.aisles {
            caps.append(Caption(text: a, at: CGPoint(x: u * 0.45, y: y + rowH / 2), size: max(8, u * 0.45), color: .secondary, leading: false, mono: true))
            for b in 1...L.bays {
                cells.append(Cell(key: "\(a)-\(Warehouse.pad(b))", zone: .shelf, capacity: L.levels * L.perBin,
                                  rect: CGRect(x: u * CGFloat(b), y: y, width: u - gap, height: rowH)))
            }
            y += rowH + gap
        }
        y += u * 0.3
        // Floor
        header(Zone.floor.name.uppercased(), x: u, color: Zone.floor.color)
        y += u * 0.8
        let perRow = 12
        let floorRows = Int((Double(L.floorSpots) / Double(perRow)).rounded(.up))
        for row in 0..<floorRows {
            if row == 0 {
                caps.append(Caption(text: "FL", at: CGPoint(x: u * 0.45, y: y + (u - gap) / 2), size: max(7, u * 0.36), color: .secondary, leading: false, mono: true))
            }
            for i in 0..<perRow {
                let n = row * perRow + i + 1
                guard n <= L.floorSpots else { break }
                cells.append(Cell(key: "FL-\(Warehouse.pad(n))", zone: .floor, capacity: 1,
                                  rect: CGRect(x: u * CGFloat(i + 1), y: y, width: u - gap, height: u - gap)))
            }
            y += u
        }
        y += u * 0.3
        // DG · cage · hold
        let blocks: [(Zone, String, Int, String)] = [(.dg, "DG", L.dgSpots, Zone.dg.name.uppercased()), (.cage, "DC", L.cageSpots, Zone.cage.name.uppercased()), (.hold, "HD", L.holdSpots, "HOLD")]
        let blockW = u * 4
        let top = y
        for (k, b) in blocks.enumerated() {
            let x0 = u + blockW * CGFloat(k)
            y = top
            header(b.3, x: x0, color: b.0.color)
            let cols = 4
            let pitch = (blockW - u * 0.4) / CGFloat(cols)
            for n in 1...b.2 {
                let col = (n - 1) % cols, row = (n - 1) / cols
                cells.append(Cell(key: "\(b.1)-\(Warehouse.pad(n))", zone: b.0, capacity: 1,
                                  rect: CGRect(x: x0 + pitch * CGFloat(col), y: top + u * 0.8 + u * CGFloat(row), width: pitch - gap, height: u - gap)))
            }
        }
        return (cells, caps)
    }

    static func hit(_ p: CGPoint, size: CGSize, _ L: Warehouse.Layout) -> String? {
        let cells = layout(size, L).cells
        let slop = size.width / unitsWide * 0.1
        return cells.first { $0.rect.insetBy(dx: -slop, dy: -slop).contains(p) }?.key
    }

    private func draw(_ ctx: GraphicsContext, size: CGSize, pulse: Double) {
        let u = size.width / Self.unitsWide
        let (cells, caps) = Self.layout(size, L)
        for c in caps {
            let t = Text(c.text).font(.system(size: c.size, weight: .bold, design: c.mono ? .monospaced : .default)).foregroundStyle(c.color)
            ctx.draw(t, at: c.at, anchor: c.leading ? .leading : .center)
        }
        for c in cells {
            let n = occupancy[c.key] ?? 0
            let path = Path(roundedRect: c.rect, cornerRadius: u * 0.14)
            if n > 0 {
                let f = min(1, Double(n) / Double(c.capacity))
                ctx.fill(path, with: .color(c.zone.color.opacity(0.35 + 0.6 * f)))
            } else {
                ctx.fill(path, with: .color(.white.opacity(0.07)))
            }
            if c.key == target || targets.contains(c.key) {
                let grow = u * 0.12 * pulse
                let rr = Path(roundedRect: c.rect.insetBy(dx: -grow, dy: -grow), cornerRadius: u * 0.18)
                ctx.fill(rr, with: .color((targetZone ?? c.zone).color.opacity(0.55 + 0.45 * pulse)))
                ctx.stroke(rr, with: .color(.white), lineWidth: max(1.5, u * 0.1))
            }
        }
    }
}

/// "Show me …": the map is the answer. Full sheet with the banner, the pulsing cells and the parcels behind them.
struct MapSheet: View {
    let dock: Dock
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        let f = dock.mapFocus
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let f {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "scope").foregroundStyle(Color(hex: 0x5aa9ff)).font(.title3)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.title).font(.headline)
                                Text(f.codes.joined(separator: " · ")).font(.subheadline.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                    WarehouseMap(occupancy: dock.inventory.perCell, targets: f?.cells ?? [], onTapCell: { dock.openCell($0) })
                    MapLegend(inventory: dock.inventory)
                    ForEach(f?.rids ?? [], id: \.self) { rid in
                        if let s = dock.inventory.items[rid] {
                            let z = Zone(rawValue: s.zone) ?? .shelf
                            Button { dock.openParcel(rid) } label: {
                                HStack(spacing: 12) {
                                    Text(s.code).font(.headline.monospaced()).padding(.horizontal, 10).padding(.vertical, 6)
                                        .foregroundStyle(.black).background(z.color, in: RoundedRectangle(cornerRadius: 8))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(s.suite).font(.subheadline.monospaced().bold())
                                        Text(s.goods ?? rid).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    ParcelThumb(rid: rid, width: 56, height: 42, placeholder: false)
                                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                                }.frame(minHeight: 52).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }.padding()
            }
            .safeAreaInset(edge: .bottom) { VoiceBar(dock: dock) }
            .navigationTitle("Map")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() }.font(.headline) } }
            .sheet(item: Bindable(dock).detail) { d in ParcelDetail(rid: d.id, dock: dock) }
        }
        .presentationDetents([.large])
    }
}

/// Everything about one received parcel. Never the customer's name.
struct ParcelDetail: View {
    let rid: String
    let dock: Dock
    @State private var info: ReceiptInfo?
    @State private var loading = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let s = dock.inventory.items[rid]
        let i = info
        let zone = Zone(rawValue: i?.zone ?? s?.zone ?? "")
        let code = i?.code ?? s?.code ?? ""
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ParcelThumb(rid: rid, width: nil, height: nil, placeholder: true)
                    if !code.isEmpty {
                        HStack {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(code).font(.system(size: 44, weight: .heavy, design: .monospaced)).minimumScaleFactor(0.5).lineLimit(1)
                                Text(zone?.name ?? "").font(.subheadline.weight(.semibold))
                            }
                            Spacer()
                            if let zone { Image(systemName: zone.symbol).font(.title) }
                        }
                        .foregroundStyle(.black).padding(16)
                        .background(zone?.color ?? .gray, in: RoundedRectangle(cornerRadius: 16))
                        .accessibilityElement(children: .combine)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        if let d = Self.date(i?.at ?? s?.at) {
                            HStack(alignment: .firstTextBaseline) {
                                Text("Received").foregroundStyle(.secondary).frame(width: 84, alignment: .leading)
                                VStack(alignment: .leading) {
                                    Text(d.formatted(date: .abbreviated, time: .shortened)).font(.callout.monospaced())
                                    Text(d, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                                }
                            }.font(.callout)
                        }
                        Row(key: "Suite", value: i?.suite ?? s?.suite ?? "")
                        Row(key: "Weight", value: (i?.weightLb ?? s?.weightLb).map { String(format: "%.1f lb", $0) } ?? "")
                        Row(key: "Carrier", value: i?.carrier ?? "")
                        Row(key: "Tracking", value: i?.tracking ?? "")
                        Row(key: "Condition", value: (i?.condition ?? s?.condition ?? "").replacingOccurrences(of: "_", with: " "))
                        if let n = i?.damageNotes, !n.isEmpty { Row(key: "Damage", value: n) }
                        Row(key: "Goods", value: i?.customs ?? s?.goods ?? "")
                        if let c = i?.contents, !c.isEmpty, c != i?.customs { Row(key: "Contents", value: c) }
                        if let q = i?.quantity, q > 0 { Row(key: "Qty", value: "\(q)") }
                        if let z = i?.sizeClass, !z.isEmpty { Row(key: "Size", value: z) }
                        Row(key: "HS-6", value: i?.hs6 ?? "")
                        Row(key: "HTS-10", value: i?.hts10 ?? "")
                        Row(key: "To", value: [i?.destination ?? s?.destination, i?.verdict ?? s?.destinationVerdict].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                        if let l = i?.lithium, !l.isEmpty, l != "none" { Row(key: "Lithium", value: l.replacingOccurrences(of: "_", with: " ")) }
                        Row(key: "Status", value: i?.status ?? s?.status ?? "")
                        Row(key: "Receipt", value: rid)
                    }.card()
                    if let labels = i?.labels, !labels.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            CardHeader(title: "LABELS / MARKS")
                            FlowChips(items: labels.map { ($0, $0 == "CONTENTS" ? Color.gray : Color.orange) })
                        }.card()
                    }
                    if loading && Cloud.enabled { HStack { ProgressView(); Text("Loading receipt…").font(.footnote).foregroundStyle(.secondary) } }
                }.padding()
            }
            .navigationTitle(rid)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() }.font(.headline) } }
        }
        .task(id: rid) {
            loading = true
            info = await ReceiptInfo.fetch(rid) ?? ReceiptInfo.local(rid, dock: dock)
            loading = false
        }
    }

    static func date(_ iso: String?) -> Date? {
        guard let iso else { return nil }
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
    }
}

extension ReceiptInfo {
    /// Without Firebase: what this phone knows from its own log and inventory.
    @MainActor static func local(_ rid: String, dock: Dock) -> ReceiptInfo? {
        let s = dock.inventory.items[rid]
        let r = dock.received.all.first { $0.id == rid }
        guard s != nil || r != nil else { return nil }
        return ReceiptInfo(rid: rid, suite: s?.suite ?? r?.suite ?? "", carrier: r?.carrier ?? "", tracking: r.map { "…" + $0.trackingTail } ?? "",
                           weightLb: s?.weightLb, condition: s?.condition ?? r?.condition ?? "", damageNotes: "", contents: "", customs: s?.goods ?? "",
                           quantity: 0, sizeClass: "", lithium: "", hs6: "", hts10: "", destination: s?.destination ?? "",
                           verdict: s?.destinationVerdict ?? "", labels: [], zone: s?.zone ?? r?.zone ?? "", code: s?.code ?? r?.code ?? "",
                           status: s?.status ?? "", at: s?.at ?? r.map { ISO8601DateFormatter().string(from: $0.at) })
    }
}

struct MapLegend: View {
    let inventory: Inventory
    var body: some View {
        HStack(spacing: 10) {
            ForEach(Zone.allCases, id: \.self) { z in
                HStack(spacing: 4) {
                    Circle().fill(z.color).frame(width: 8, height: 8)
                    Text("\(inventory.count(z))").font(.caption.monospacedDigit().bold())
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(z.name): \(inventory.count(z))")
            }
            Spacer()
            Text("\(inventory.items.count) in stock").font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Ship tab

struct ShipView: View {
    let dock: Dock
    var body: some View {
        let all = dock.shipments
        NavigationStack {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 12) {
                    if let x = all.first {
                        let stops = dock.stops(x)
                        // The map is the answer: compact header, then the pulsing pick path, then the list.
                        header(x, ready: all.count).id("shipTop")
                        WarehouseMap(occupancy: dock.inventory.perCell, targets: Set(stops.map { Warehouse.cell($0.code) }), onTapCell: { dock.openCell($0) })
                            .padding(10)
                            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
                        if x.held > 0 {
                            Label("\(x.held) more parcel\(x.held > 1 ? "s" : "") for \(x.suite) wait in the cage or on hold: not in this shipment.",
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.subheadline.weight(.semibold)).foregroundStyle(.orange).card()
                        }
                        if let p = dock.pathChoice(x) {
                            VStack(alignment: .leading, spacing: 4) {
                                SourceBadge(source: p.source, text: (p.source == .cloud ? "Gemini · Firebase AI Logic" : "On device · Firebase AI Logic") + " chose the pick path · " + String(format: "%.1f s", Double(p.ms) / 1000))
                                Text(p.reason).font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 4)
                        }
                        pickList(stops)
                        if all.count > 1 { queue(Array(all.dropFirst().prefix(7))) }
                        Button { dock.markShipmentPicked() } label: { Label("Picked · ready to pack", systemImage: "checkmark.circle.fill") }
                            .buttonStyle(BigButton(color: .green))
                    } else {
                        ContentUnavailableView("No shipments ready", systemImage: "shippingbox",
                                               description: Text("Parcels on the shelf or the large box floor appear here, oldest customer first."))
                            .padding(.top, 40)
                    }
                }.padding()
            }
            .onChange(of: dock.shipFocus) { withAnimation { proxy.scrollTo("shipTop", anchor: .top) } }
            }
            .safeAreaInset(edge: .bottom) { VoiceBar(dock: dock) }
            .navigationTitle("Ship")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { VoiceToggle() } }
            .sensoryFeedback(.success, trigger: dock.shippedCount)
            .sensoryFeedback(.selection, trigger: dock.pickedRids)
        }
    }

    /// Compact: suite · → country · n parcels; the map sits right under it.
    func header(_ x: Shipping.Shipment, ready: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(x.suite).font(.title2.monospaced().bold()).foregroundStyle(.green)
                Text("→ \(Dock.countryFull(x.country).uppercased())").font(.headline).lineLimit(1).minimumScaleFactor(0.7)
                Spacer()
                Text("\(x.parcels.count) parcel\(x.parcels.count == 1 ? "" : "s")").font(.headline.monospacedDigit())
            }
            Text("NEXT SHIPMENT · \(Int(x.lb.rounded())) lb · oldest waiting \(Self.days(x.oldest)) day\(Self.days(x.oldest) == 1 ? "" : "s") · \(ready) customer\(ready == 1 ? "" : "s") ready")
                .font(.caption.bold()).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
    }

    func pickList(_ stops: [Shipping.Stop]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CardHeader(title: "PICK LIST", trailing: "\(stops.count) stop\(stops.count == 1 ? "" : "s")")
            ForEach(Array(stops.enumerated()), id: \.element.id) { i, st in
                let done = st.parcels.allSatisfy { dock.pickedRids.contains($0.rid) }
                let z = Zone(rawValue: st.zone) ?? .shelf
                Button { dock.togglePicked(st) } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: done ? "checkmark.circle.fill" : "\(min(i + 1, 50)).circle")
                            .font(.title2).foregroundStyle(done ? Color.green : Color.secondary)
                        Text(st.code).font(.headline.monospaced()).padding(.horizontal, 10).padding(.vertical, 6)
                            .foregroundStyle(.black).background(z.color, in: RoundedRectangle(cornerRadius: 8))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(st.parcels.count) ×").font(.subheadline.bold())
                            ForEach(st.parcels) { p in
                                Text(p.stock.goods ?? p.rid).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 8).frame(minHeight: 56).contentShape(Rectangle())
                    .opacity(done ? 0.55 : 1)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop \(i + 1), \(st.code.map(String.init).joined(separator: " ")), \(st.parcels.count) parcels\(done ? ", picked" : "")")
                .accessibilityHint("Double tap to mark picked")
                // What the boxes look like, so the picker grabs the right ones.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(st.parcels) { p in
                            Button { dock.openParcel(p.rid) } label: { ParcelThumb(rid: p.rid, width: 96, height: 72, alwaysTile: true) }
                                .buttonStyle(.plain)
                                .accessibilityHint("Shows the parcel details")
                        }
                    }.padding(.leading, 44)
                }
                .opacity(done ? 0.55 : 1)
            }
        }.card()
    }

    func queue(_ rest: [Shipping.Shipment]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            CardHeader(title: "NEXT UP")
            ForEach(rest) { x in
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack { Text(x.suite).font(.body.monospaced().bold()); Text(x.name).font(.subheadline).foregroundStyle(.secondary) }
                        Text("→ \(Dock.countryFull(x.country)) · " + x.stops.map(\.code).joined(separator: " · ")).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(x.parcels.count)").font(.callout.monospacedDigit().bold()).padding(.horizontal, 10).padding(.vertical, 5)
                        .foregroundStyle(.black).background(Zone.shelf.color, in: Capsule())
                }.accessibilityElement(children: .combine)
            }
        }.card()
    }

    static func days(_ iso: String) -> Int {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let g = ISO8601DateFormatter()
        guard let d = f.date(from: iso) ?? g.date(from: iso) else { return 0 }
        return max(0, Int((Date().timeIntervalSince(d) / 86_400).rounded()))
    }
}

/// Parcel photo from Firestore photos/{rid}. Demo photos get a dashed border and their credit as the accessibility label.
struct ParcelThumb: View {
    let rid: String
    let width: CGFloat?       // nil = full width (enlarged)
    let height: CGFloat?
    var placeholder = true
    /// Keep a tappable tile (info icon) even when there is no photo.
    var alwaysTile = false
    let photos = Photos.shared

    var body: some View {
        let e = photos.cache[rid]
        Group {
            if let e {
                Image(uiImage: e.image).resizable().aspectRatio(4 / 3, contentMode: .fill)
                    .frame(width: width, height: height)
                    .frame(maxWidth: width == nil ? .infinity : nil)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay {
                        if e.demo {
                            RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
                        }
                    }
                    .accessibilityElement()
                    .accessibilityLabel(e.demo ? (e.credit ?? "Demo photo") : "Photo of parcel \(rid)")
                    .accessibilityAddTraits(.isButton)
            } else if alwaysTile && (!Cloud.enabled || photos.missing.contains(rid)) {
                RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.06))
                    .frame(width: width ?? 96, height: height ?? 72)
                    .overlay(Image(systemName: "info.circle").font(.title3).foregroundStyle(.secondary))
                    .accessibilityLabel("Parcel \(rid)")
            } else if placeholder && Cloud.enabled && !photos.missing.contains(rid) {
                RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.06))
                    .frame(width: width ?? 96, height: height ?? 72)
                    .overlay(Image(systemName: "photo").foregroundStyle(.white.opacity(0.2)))
                    .accessibilityHidden(true)
            }
        }
        .task(id: rid) { photos.load(rid) }
    }
}

// MARK: - Warehouse tab

struct WarehouseView: View {
    let dock: Dock
    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let f = dock.mapFocus {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "scope").foregroundStyle(Color(hex: 0x5aa9ff))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.title).font(.subheadline.bold())
                                Text(f.codes.joined(separator: " · ")).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { dock.mapFocus = nil } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 44, height: 44)
                            }.buttonStyle(.plain).accessibilityLabel("Clear highlight")
                        }
                        .accessibilityElement(children: .combine)
                    }
                    WarehouseMap(occupancy: dock.inventory.perCell, targets: dock.mapFocus?.cells ?? [], onTapCell: { dock.openCell($0) })
                        .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 8, trailing: 12))
                    MapLegend(inventory: dock.inventory)
                } header: {
                    HStack {
                        Circle().fill(dock.inventory.live ? Color.green : Color.orange).frame(width: 8, height: 8)
                        Text(dock.inventory.live ? "Live · Firestore" : (Cloud.enabled ? "Connecting… showing this phone's receipts" : "This phone only (no Firebase)"))
                    }
                } footer: {
                    if let e = dock.inventory.lastError { Text(e).foregroundStyle(.orange) }
                }
                ForEach(Zone.allCases, id: \.self) { z in
                    let rows = dock.inventory.items.filter { $0.value.zone == z.rawValue }.sorted { $0.value.code < $1.value.code }
                    if !rows.isEmpty {
                        Section {
                            ForEach(rows, id: \.key) { e in
                                let id = e.key, s = e.value
                                Button { dock.openParcel(id) } label: { HStack(spacing: 12) {
                                    Text(s.code).font(.body.monospaced().bold()).foregroundStyle(z.color).frame(width: 92, alignment: .leading)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(s.suite).font(.body.monospaced())
                                        Text(id).font(.caption.monospaced()).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if s.condition == "major_damage" || s.condition == "minor_damage" {
                                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Damaged")
                                    }
                                    ParcelThumb(rid: id, width: 56, height: 42, placeholder: false)
                                }.frame(minHeight: 44).contentShape(Rectangle()) }
                                .buttonStyle(.plain)
                                .accessibilityHint("Shows the parcel details")
                            }
                        } header: {
                            Label("\(z.name) · \(rows.count)", systemImage: z.symbol).foregroundStyle(z.color)
                        }
                    }
                }
                if dock.inventory.items.isEmpty {
                    ContentUnavailableView("Nothing in stock", systemImage: "shippingbox", description: Text("Parcels appear here as soon as they are put away."))
                }
            }
            .safeAreaInset(edge: .bottom) { VoiceBar(dock: dock) }
            .navigationTitle("Stock")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { VoiceToggle() } }
        }
    }
}

// MARK: - Today tab

struct TodayView: View {
    let dock: Dock
    var body: some View {
        NavigationStack {
            List {
                Section {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        meter("\(dock.received.today.count)", "received today", "shippingbox.fill", .primary)
                        meter(dock.avgLabelRead, "avg label read", "timer", .primary)
                        meter("\(dock.nDevice)", "on device", "iphone", .green)
                        meter("\(dock.nCloud)", "cloud", "cloud.fill", Color(hex: 0x5aa9ff))
                        meter("\(dock.nPII)", "labels sent to cloud", "person.badge.shield.checkmark", dock.nPII == 0 ? .green : .orange)
                        meter(dock.queued.isEmpty ? "0" : "\(dock.queued.count)", "cloud checks queued", "tray.full", .primary)
                    }
                    .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
                    Label(dock.deviceModel, systemImage: dock.deviceReady ? "cpu.fill" : "cpu").font(.footnote).foregroundStyle(dock.deviceReady ? .green : .orange)
                } header: { Text("Hybrid AI · since install") } footer: {
                    Text("Labels carry names and addresses: they are read on this phone and only go to the cloud when you agree.")
                }
                Section("Received today · this phone") {
                    if dock.received.today.isEmpty {
                        Text("No parcels yet today.").foregroundStyle(.secondary)
                    }
                    ForEach(dock.received.today) { r in
                        let z = Zone(rawValue: r.zone) ?? .shelf
                        Button { dock.openParcel(r.id) } label: { HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(r.id).font(.body.monospaced().bold())
                                Text("\(r.suite) · \(r.carrier) …\(r.trackingTail)").font(.caption.monospaced()).foregroundStyle(.secondary)
                                HStack(spacing: 6) {
                                    Text(r.at.formatted(date: .omitted, time: .shortened))
                                    if !r.labelSource.isEmpty { Text("label \(r.labelSource.lowercased())") }
                                    if !r.packageSource.isEmpty { Text("inspect \(r.packageSource.lowercased())") }
                                }.font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(r.code).font(.callout.monospaced().bold()).padding(.horizontal, 10).padding(.vertical, 6)
                                .foregroundStyle(.black).background(z.color, in: RoundedRectangle(cornerRadius: 8))
                        }.frame(minHeight: 52).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityElement(children: .combine)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { VoiceBar(dock: dock) }
            .navigationTitle("Today")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { VoiceToggle() } }
        }
    }

    func meter(_ v: String, _ k: String, _ icon: String, _ c: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: icon).foregroundStyle(c).font(.subheadline)
            Text(v).font(.title.bold().monospacedDigit()).foregroundStyle(c).minimumScaleFactor(0.6).lineLimit(1)
            Text(k.uppercased()).font(.caption2.bold()).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(12).frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Printed labels (4x6 at 100 pt/in, rendered at 3x = 300 dpi)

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

/// 4x6 receiving label: where the box lives and whose it is, readable from across the aisle.
struct ReceivingLabel: View {
    let rid: String, suite: String, name: String, country: String, code: String, zoneName: String
    let carrier: String, trackingTail: String, weight: String, date: Date, marks: [String]
    let barcode: CGImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("VIABOX · RECEIVED").font(.system(size: 12, weight: .heavy))
                Spacer()
                Text(date.formatted(date: .abbreviated, time: .shortened)).font(.system(size: 12, weight: .medium))
            }
            Rectangle().frame(height: 3)
            Text(suite).font(.system(size: 56, weight: .black, design: .monospaced)).minimumScaleFactor(0.5).lineLimit(1)
            HStack(alignment: .firstTextBaseline) {
                Text(name).font(.system(size: 22, weight: .bold)).lineLimit(1)
                Spacer()
                Text("→ \(country)").font(.system(size: 22, weight: .black)).lineLimit(1).minimumScaleFactor(0.6)
            }
            Rectangle().frame(height: 3)
            Text("LOCATION").font(.system(size: 11, weight: .heavy))
            Text(code).font(.system(size: 92, weight: .black, design: .monospaced)).minimumScaleFactor(0.4).lineLimit(1)
            Text(zoneName.uppercased()).font(.system(size: 18, weight: .heavy))
            Rectangle().frame(height: 3)
            if let barcode {
                // Integer pixels per module at 3x so every bar has the same width.
                let modules = max(1, barcode.width)
                let px = max(1, 1104 / modules)
                Image(decorative: barcode, scale: 1).interpolation(.none).resizable()
                    .frame(width: CGFloat(modules * px) / 3, height: 78)
                    .frame(maxWidth: .infinity)
            }
            Text(rid).font(.system(size: 22, weight: .bold, design: .monospaced)).frame(maxWidth: .infinity)
            HStack {
                Text("\(carrier.uppercased()) …\(trackingTail)")
                Spacer()
                Text(weight.uppercased())
            }.font(.system(size: 14, weight: .semibold, design: .monospaced))
            Spacer(minLength: 0)
            if !marks.isEmpty {
                HStack(spacing: 6) {
                    ForEach(marks, id: \.self) { m in
                        Text(m).font(.system(size: 15, weight: .black)).foregroundStyle(.white)
                            .padding(.horizontal, 8).padding(.vertical, 6).background(.black)
                            .lineLimit(1).minimumScaleFactor(0.6)
                    }
                }
            }
        }
        .padding(16).frame(width: 400, height: 600, alignment: .topLeading)
        .foregroundStyle(.black).background(.white)
    }
}
