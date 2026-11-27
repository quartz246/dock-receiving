import Foundation
import CoreGraphics
import Vision
import FoundationModels
import FirebaseAILogic
import os

let log = Logger(subsystem: "com.viabox.dock", category: "Dock")

@Generable
struct LabelRead {
    @Guide(description: "Shipping company: UPS, FedEx, USPS, DHL, OnTrac or as printed")
    var carrier: String
    @Guide(description: "Tracking number exactly as printed, without spaces")
    var tracking: String
    @Guide(description: "Person name under SHIP TO")
    var recipient: String
    @Guide(description: "Customer suite code line, like VBX-12345")
    var suite: String
    @Guide(description: "ZIP code of the SHIP TO address")
    var zip: String
    @Guide(description: "Company name after FROM")
    var sender: String
    @Guide(description: "Weight with unit, like 11.9 LB")
    var weight: String
    @Guide(description: "True only if the label says FRAGILE")
    var fragile: Bool
}

@Generable
struct Inspection {
    @Guide(description: "Parcel condition", .anyOf(["intact", "minor_damage", "major_damage", "no_parcel"]))
    var condition: String
    @Guide(description: "Short, concrete description of any damage")
    var damageNotes: String
    @Guide(description: "What the item most likely is, from box print, brand, visible items or label; unknown if you cannot tell")
    var contents: String
    @Guide(description: "6-digit Harmonized System code for the contents, digits only; empty if contents unknown")
    var hs6: String
    @Guide(description: "Handling flags chosen from: fragile, liquid, lithium_battery, aerosol, perfume, magnet, heavy, oversize, perishable")
    var handling: [String]
    @Guide(description: "True if commonly prohibited or restricted for international air shipping")
    var restricted: Bool
    @Guide(description: "One sentence of packing instructions for the international leg")
    var packing: String
    @Guide(description: "True if the customer should get damage photos before we ship")
    var photosNeeded: Bool
    @Guide(description: "Plain customs description of the goods for a CN23 form, specific: material and use, like 'Men's cotton T-shirts' or 'Handheld electronic multi-tool with lithium-ion battery'")
    var customsDescription: String
    @Guide(description: "Estimated number of items inside, at least 1")
    var quantity: Int
    @Guide(description: "Lithium battery status", .anyOf(["none", "in_equipment", "with_equipment", "battery_only"]))
    var lithium: String
    @Guide(description: "Can these goods be shipped by air courier to the destination country", .anyOf(["allowed", "restricted", "prohibited"]))
    var destinationVerdict: String
    @Guide(description: "One sentence: why, and what document, license or carrier rule applies at the destination; empty if plainly allowed")
    var destinationNote: String
    @Guide(description: "Box size judged against the photo: small fits in one hand, medium shoebox to carry-on, large bigger than carry-on, oversize needs two people or a pallet", .anyOf(["small", "medium", "large", "oversize"]))
    var sizeClass: String
    @Guide(description: "Outer packing for the international leg: single_wall box, double_wall box, wooden crate, or original_box_ok if the retail box can travel as is", .anyOf(["single_wall", "double_wall", "crate", "original_box_ok"]))
    var boxType: String
    @Guide(description: "True if the box needs void fill (bubble wrap, air pillows) so the goods cannot move")
    var voidFill: Bool
    @Guide(description: "True if the goods need fragile handling")
    var fragileHandling: Bool
    @Guide(description: "Battery handling instruction for the carrier, or empty if there is no battery")
    var batteryHandling: String
    @Guide(description: "Short carrier notes for this parcel, or empty")
    var carrierNotes: String
    @Guide(description: "One short sentence: how to pack it, like 'Double-wall box with bubble wrap; apply the UN3481 lithium label.'")
    var packSummary: String
}

/// One HTS line on the contents card: code, schedule text, US general duty, and the CBP rulings that support it.
struct HtsCandidate: Hashable, Sendable {
    let hts_code: String
    let description: String
    let duty_rate: String?
    let confidence: String?
    var rulings: [String] = []
    var digits: String { hts_code.filter(\.isNumber) }
}

/// The model's pick from the retrieved passages (cloud Gemini or Apple's on-device model, same schema).
@Generable
struct HtsPick {
    @Guide(description: "Number of the passage picked, like 2 for [P2]")
    var passage: Int
    @Guide(description: "HTS code of the picked passage, exactly as written in that passage")
    var htsCode: String
    @Guide(description: "CBP ruling numbers from the passages that support the pick, like N123456; empty if none fits")
    var rulings: [String]
    @Guide(description: "One short sentence: why this line fits the goods")
    var reason: String
}

/// What the RAG did, for the card, the Firebase feed and the logs.
struct RagTrace: Sendable, Hashable {
    let passages: Int
    let retrieveMs: Int
    var source: Source?           // nil: no model answered (or its code was not retrieved): retrieval top-1 is shown
    var generateMs = 0
    var pick = ""
    var cited: [String] = []
    var rejected = false
}

enum Hts {
    /// HTS RAG, all on the phone or through Firebase AI Logic; no server of ours:
    ///  1. retrieve (on device, HtsRag): HTS lines under Gemini's HS-6 + the CBP rulings classifier's candidates,
    ///  2. generate: Gemini through Firebase AI Logic picks one passage and cites rulings from it; offline (or cloud
    ///     failure) Apple's on-device model gets the same passages,
    ///  3. the pick counts only if its code is one of the passages (else retrieval top-1 is shown).
    /// `agrees`: the rulings classifier's top 3 contain Gemini's HS-6 (same rule as before).
    static func classify(_ description: String, hs6: String) async -> (lines: [HtsCandidate], agrees: Bool, rag: RagTrace)? {
        let headings = Rules.hs
        let r: HtsRag.Retrieval? = await Task.detached(priority: .userInitiated) {
            HtsRag.shared?.retrieve(description, hs6: hs6, headings: headings)
        }.value
        guard let r else { return nil }
        let nP = r.passages.count, rMs = r.ms
        log.notice("[Dock] rag retrieve n=\(nP) ms=\(rMs)")
        var trace = RagTrace(passages: r.passages.count, retrieveMs: r.ms)
        let lines = r.passages.map { p in
            HtsCandidate(hts_code: p.htsno, description: p.description, duty_rate: p.duty.isEmpty ? nil : p.duty,
                         confidence: p.from == "hs6" ? "hs6-match" : nil, rulings: p.rulings.map(\.number))
        }
        guard !r.passages.isEmpty else { return (lines, r.agrees, trace) }
        let prompt = "Goods: \(description)\n\nPassages:\n\(HtsRag.context(r.passages))"
        let t0 = Date()
        var pick: HtsPick?
        if Cloud.enabled, CloudQuota.pausedUntil == nil {
            do {
                pick = try await Engine.withTimeout(8) {
                    let session = LanguageModelSession(model: Cloud.gemini, instructions: HtsRag.instructions)
                    return try await session.respond(to: prompt, generating: HtsPick.self, options: GenerationOptions(temperature: 0)).content
                }
                trace.source = .cloud
            } catch {
                if CloudQuota.isQuota(error) { CloudQuota.trip(error) }
                log.error("[Dock] rag generate cloud failed: \(String(reflecting: error), privacy: .public)")
            }
        }
        if pick == nil, SystemLanguageModel.default.isAvailable {
            do {
                let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: HtsRag.instructions)
                pick = try await session.respond(to: prompt, generating: HtsPick.self).content
                trace.source = .onDevice
            } catch { log.error("[Dock] rag generate on-device failed: \(String(reflecting: error), privacy: .public)") }
        }
        trace.generateMs = Engine.ms(since: t0)
        var out = lines
        let valid = pick.flatMap { k in HtsRag.validate(htsCode: k.htsCode, passage: k.passage, rulings: k.rulings, in: r.passages) }
        if let valid, let k = out.firstIndex(where: { c in c.digits == valid.0.digits }) {
            let p = valid.0, cited = valid.1
            var c = out.remove(at: k)
            if !cited.isEmpty { c.rulings = cited + c.rulings.filter { !cited.contains($0) } }
            out.insert(c, at: 0)
            trace.pick = p.htsno; trace.cited = cited
        } else {
            if pick != nil { trace.rejected = true }  // the model named a code that was not retrieved
            trace.source = nil
            trace.pick = out.first?.hts_code ?? ""
        }
        let src = trace.source == .cloud ? "cloud" : trace.source == .onDevice ? "device" : "none"
        let citedList = trace.cited.joined(separator: ","), pickCode = trace.pick, genMs = trace.generateMs, rejected = trace.rejected
        log.notice("[Dock] rag generate source=\(src, privacy: .public) ms=\(genMs) cited=\(citedList, privacy: .public) pick=\(pickCode, privacy: .public) rejected=\(rejected)")
        return (Array(out.prefix(4)), r.agrees, trace)
    }
}

enum Source: String {
    case onDevice = "ON DEVICE", cloud = "CLOUD"
    /// Same values as Firebase hybrid inference on the web (inferenceSource).
    var stored: String { self == .onDevice ? "on_device" : "in_cloud" }
}

enum DockError: LocalizedError {
    case noModel, offline, timeout(Int), quotaPaused(Date)
    var errorDescription: String? {
        switch self {
        case .noModel: "No on-device model and no Firebase project configured."
        case .offline: "Offline: package check queued for the cloud."
        case .timeout(let s): "Cloud did not answer in \(s) s (check model name, App Check, AI Logic setup)."
        case .quotaPaused(let d): "Gemini quota exhausted: cloud checks paused until \(d.formatted(date: .omitted, time: .shortened))."
        }
    }
}

/// One shared pause for every cloud call after a quota error (HTTP 429 / RESOURCE_EXHAUSTED / "exceeded your current
/// quota"). The free tier's limit for gemini-3.5-flash-lite is per day per project (500 requests), so retrying only burns it:
/// while paused, calls fail at once without touching the network, and all queued re-checks wait on the same clock.
enum CloudQuota {
    static let pause: TimeInterval = 600
    private static let lock = NSLock()
    nonisolated(unsafe) private static var until: Date?

    static var pausedUntil: Date? {
        lock.lock(); defer { lock.unlock() }
        if let u = until, u > Date() { return u }
        return nil
    }
    static func isQuota(_ e: Error) -> Bool {
        let d = String(reflecting: e)
        return d.contains("429") || d.contains("RESOURCE_EXHAUSTED") || d.localizedCaseInsensitiveContains("exceeded your current quota")
    }
    /// Seconds from the error's RetryInfo ("retryDelay": "38826s") or its message ("Please retry in 38826.2s"), capped at 24 h.
    static func retryDelay(_ e: Error) -> TimeInterval? {
        let d = String(reflecting: e)
        for pattern in [#"retryDelay\W{0,4}([0-9]+(?:\.[0-9]+)?)s"#, #"retry in ([0-9]+(?:\.[0-9]+)?)\s?s"#] {
            if let r = d.range(of: pattern, options: [.regularExpression, .caseInsensitive]) {
                let digits = d[r].filter { c in c.isNumber || c == "." }
                if let v = Double(digits.hasSuffix(".") ? String(digits.dropLast()) : String(digits)), v > 0 { return min(v, 86_400) }
            }
        }
        return nil
    }
    /// Starts (or keeps) the shared pause: the server's retry delay when the error carries one, else 10 min. Logs once per pause.
    static func trip(_ e: Error? = nil) {
        let wait = e.flatMap { x in retryDelay(x) } ?? pause
        lock.lock()
        let now = Date(), fresh = until.map { u in u <= now } ?? true
        if fresh { until = now.addingTimeInterval(wait) }
        let u = until ?? now
        lock.unlock()
        if fresh {
            let t = u.formatted(date: .omitted, time: .standard)
            log.error("[Dock] cloud quota exhausted, re-checks paused until \(t, privacy: .public)")
        }
    }
    /// Throws at once while paused, so no request is sent.
    static func gate() throws { if let u = pausedUntil { throw DockError.quotaPaused(u) } }
}

struct LabelResult { let read: LabelRead; let ms: Int; let source: Source; let ocr: String; let barcodes: [String] }
struct InspectResult { var inspection: Inspection; let ms: Int; var source: Source = .cloud }

enum Engine {
    static let labelInstructions = """
    You read shipping labels at a package forwarding warehouse. You get the OCR text of one label, top to bottom.
    Copy each field exactly as printed. Do not invent values; use an empty string if a field is missing.
    """
    static let inspectInstructions = """
    You are the senior receiving inspector at a package forwarding warehouse that re-ships US purchases abroad.
    Be strict about damage: crushed corners, torn tape, holes, wet marks or anything spilling out are damage.
    If no parcel is visible, use condition no_parcel.
    Describe the goods inside, never the shipping box itself. If the box is sealed and nothing printed on it
    says what is inside, set contents and customsDescription to "unknown" and leave hs6 empty.
    Judge the destination by that country's customs prohibitions and air-courier dangerous-goods rules
    (lithium batteries shipped alone are cargo-aircraft only; aerosols, perfume and flammables are usually restricted).
    """
    /// The worker opened a parcel whose contents could not be told from the outside and photographed the goods.
    /// The box's own damage grade and size come from the box photo (merged in Dock.mergeContents), not from this one.
    static let contentsInstructions = """
    You are the senior receiving inspector at a package forwarding warehouse that re-ships US purchases abroad.
    The worker opened a parcel and photographed the goods that were inside it, taken out of the shipping box.
    Describe these goods: contents, customsDescription, quantity, hs6, handling, lithium and the destination verdict.
    condition is the condition of the goods themselves: intact unless they are broken, torn, wet or spilling.
    Goods shown without a shipping box are expected here: use no_parcel only if the photo shows no goods at all.
    sizeClass is the size of the goods as shown.
    Judge the destination by that country's customs prohibitions and air-courier dangerous-goods rules
    (lithium batteries shipped alone are cargo-aircraft only; aerosols, perfume and flammables are usually restricted).
    """
    static func inspectPrompt(country: String, contents: Bool) -> String {
        contents ? "These goods came out of the parcel. Destination country: \(country)." : "Inspect this incoming parcel. Destination country: \(country)."
    }

    /// On-device text + barcode reading with Apple Vision. Nothing leaves the phone.
    static func ocr(_ image: CGImage) async throws -> (String, [String]) {
        var text = RecognizeTextRequest()
        text.recognitionLevel = .accurate
        text.usesLanguageCorrection = false
        let lines = try await text.perform(on: image)
            .sorted { $0.boundingBox.cgRect.midY > $1.boundingBox.cgRect.midY }
            .compactMap { $0.topCandidates(1).first?.string }
        let codes = (try? await DetectBarcodesRequest().perform(on: image).compactMap { $0.payloadString }) ?? []
        return (lines.joined(separator: "\n"), codes)
    }

    /// Hybrid label read: Apple's on-device model first; Gemini through Firebase AI Logic only if the
    /// device has no model (or the worker explicitly asks for a cloud re-read).
    static func readLabel(_ image: CGImage, forceCloud: Bool = false) async throws -> LabelResult {
        let t0 = Date()
        let (ocrText, codes) = try await ocr(image)
        let prompt = "OCR text of the label:\n\(ocrText)"
        if !forceCloud, SystemLanguageModel.default.isAvailable {
            let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: labelInstructions)
            let r = try await session.respond(to: prompt, generating: LabelRead.self)
            return LabelResult(read: r.content, ms: ms(since: t0), source: .onDevice, ocr: ocrText, barcodes: codes)
        }
        guard Cloud.enabled else { throw DockError.noModel }
        let r = try await cloudRetry("label re-read") {
            let session = LanguageModelSession(model: Cloud.gemini, instructions: labelInstructions)
            return try await session.respond(generating: LabelRead.self, options: GenerationOptions(temperature: 0)) {
                prompt
                Attachment(image)
            }
        }
        return LabelResult(read: r.content, ms: ms(since: t0), source: .cloud, ocr: ocrText, barcodes: codes)
    }

    /// Package judgment in the cloud: damage grade, contents, HS code, restrictions, packing.
    /// Our bench showed on-device models under-rate damage and invent HS codes, so this never runs locally.
    /// `contents`: the photo shows the goods out of an opened box (contentsInstructions), not the parcel itself.
    static func inspect(_ image: CGImage, country: String, contents: Bool = false) async throws -> InspectResult {
        guard Cloud.enabled else { throw DockError.noModel }
        let t0 = Date()
        let instructions = contents ? contentsInstructions : inspectInstructions
        let prompt = inspectPrompt(country: country, contents: contents)
        let r = try await cloudRetry(contents ? "inspect contents" : "inspect") {
            let session = LanguageModelSession(model: Cloud.gemini, instructions: instructions)
            // Temperature 0: the same photo gets the same verdict (web: 5/5 identical at 0).
            return try await session.respond(generating: Inspection.self, options: GenerationOptions(temperature: 0)) {
                prompt
                Attachment(image)
            }
        }
        return InspectResult(inspection: r.content, ms: ms(since: t0))
    }

    static let cloudTimeout = 15

    /// One retry for overload / transport failures, inside a total budget of about 15 s:
    /// attempt 1 gets up to 9 s, the retry (after 1 s) gets what is left (at least 4 s).
    static func cloudRetry<T: Sendable>(_ what: String, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        let t0 = Date()
        try CloudQuota.gate()
        do {
            return try await withTimeout(9, op)
        } catch {
            if CloudQuota.isQuota(error) { CloudQuota.trip(error); throw error }  // never retry a quota error
            let reason = retryReason(error)
            let left = Double(cloudTimeout) - Date().timeIntervalSince(t0) - 1
            guard let reason, left >= 4 else { throw error }
            log.notice("[Dock] cloud retry 1 after \(reason, privacy: .public) (\(what, privacy: .public), \(Int(left)) s left)")
            try await Task.sleep(for: .seconds(1))
            return try await withTimeout(left, op)
        }
    }

    /// Overloaded, rate-limited, internal error, transport failure or our own timeout: worth one retry.
    static func retryReason(_ e: Error) -> String? {
        if case DockError.timeout = e { return "timeout" }
        if (e as NSError).domain == NSURLErrorDomain { return "transport error" }
        let d = String(reflecting: e)
        for (k, name) in [("503", "HTTP 503"), ("UNAVAILABLE", "UNAVAILABLE"),
                          ("500", "HTTP 500"), ("INTERNAL", "INTERNAL"), ("high demand", "high demand"), ("overloaded", "overloaded")]
            where d.contains(k) { return name }
        return nil
    }

    /// Cloud calls must fail visibly on a dock with bad signal instead of spinning forever.
    static func withTimeout<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { g in
            g.addTask {
                let t0 = Date()
                log.notice("[Dock] cloud call start model=\(Cloud.modelName, privacy: .public)")
                let r = try await op()
                log.notice("[Dock] cloud call ok in \(Engine.ms(since: t0)) ms")
                return r
            }
            g.addTask { try await Task.sleep(for: .seconds(seconds)); throw DockError.timeout(Int(seconds.rounded())) }
            defer { g.cancelAll() }
            do {
                guard let r = try await g.next() else { throw DockError.timeout(Int(seconds.rounded())) }
                return r
            } catch {
                log.error("[Dock] cloud call failed: \(String(reflecting: error), privacy: .public)")
                throw error
            }
        }
    }

    /// Offline / cloud-failed fallback: Apple's on-device model looks at the parcel photo.
    /// Shown as preliminary; the cloud check is re-run when signal is back.
    static func inspectOnDevice(_ image: CGImage, country: String, contents: Bool = false) async throws -> InspectResult {
        guard SystemLanguageModel.default.isAvailable else { throw DockError.noModel }
        let t0 = Date()
        log.notice("[Dock] on-device inspect start")
        let instructions = contents ? contentsInstructions : inspectInstructions
        let prompt = inspectPrompt(country: country, contents: contents)
        do {
            let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
            let r = try await session.respond(generating: Inspection.self) {
                prompt
                Attachment(image)
            }
            log.notice("[Dock] on-device inspect ok in \(ms(since: t0)) ms condition=\(r.content.condition, privacy: .public)")
            return InspectResult(inspection: r.content, ms: ms(since: t0), source: .onDevice)
        } catch {
            log.error("[Dock] on-device inspect failed: \(String(reflecting: error), privacy: .public)")
            throw error
        }
    }

    static func ms(since t: Date) -> Int { Int(Date().timeIntervalSince(t) * 1000) }

    // MARK: Ask Dock (voice questions)

    static func askInstructions(_ context: String) -> String {
        """
        You are Dock, the receiving assistant at a package forwarding warehouse. A dock worker with gloves on asks you
        a question out loud; your answer is read aloud. Answer in one or two short sentences, plain words, no lists,
        no markdown. Use only the data below. If the data does not answer the question, say so.
        Location codes: shelf A-03-2 is aisle A, bay 3, level 2; FL floor, DG dangerous goods, DC damage cage, HD compliance hold.
        Never say a customer's name, even if it is in the data. Refer to customers by suite, spoken letter by letter (V B X, 7 0 3 6 1).
        The app can show things on the warehouse map: if the worker wants to see something on the map, tell them to say
        "show me" followed by a suite, a name, a location, a zone or goods. Never say the map cannot be shown.
        Data (JSON):
        \(context)
        """
    }

    /// Questions are answered on the phone by Apple's model; Gemini only if the device has no model.
    static func ask(_ question: String, context: String) async throws -> (answer: String, source: Source, ms: Int) {
        let t0 = Date()
        let instructions = askInstructions(context)
        if SystemLanguageModel.default.isAvailable {
            let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
            let r = try await session.respond(to: question)
            log.notice("[Dock] voice answer on-device in \(ms(since: t0)) ms")
            return (r.content, .onDevice, ms(since: t0))
        }
        guard Cloud.enabled else { throw DockError.noModel }
        let text = try await withTimeout(Double(cloudTimeout)) {
            let session = LanguageModelSession(model: Cloud.gemini, instructions: instructions)
            return try await session.respond(to: question).content
        }
        log.notice("[Dock] voice answer cloud in \(ms(since: t0)) ms")
        return (text, .cloud, ms(since: t0))
    }
}
