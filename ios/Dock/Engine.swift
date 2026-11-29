import Foundation
import CoreGraphics
import Vision
import FoundationModels
import FirebaseAILogic
import os
import UIKit
import CryptoKit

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
    @Guide(description: "Any damage, at most 12 words; empty if intact")
    var damageNotes: String
    @Guide(description: "What the item most likely is, from box print, brand, visible items or label; unknown if you cannot tell")
    var contents: String
    @Guide(description: "6-digit Harmonized System code for the contents, digits only; empty if contents unknown")
    var hs6: String
    @Guide(description: "Handling flags chosen from: fragile, liquid, lithium_battery, aerosol, perfume, magnet, heavy, oversize, perishable")
    var handling: [String]
    @Guide(description: "True if commonly prohibited or restricted for international air shipping")
    var restricted: Bool
    @Guide(description: "Packing instructions for the international leg, at most 12 words")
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
    @Guide(description: "Why, and what document, license or carrier rule applies at the destination, at most 20 words; empty if plainly allowed")
    var destinationNote: String
    @Guide(description: "Box size judged against the photo: small fits in one hand, medium shoebox to carry-on, large bigger than carry-on, oversize needs two people or a pallet", .anyOf(["small", "medium", "large", "oversize"]))
    var sizeClass: String
    @Guide(description: "Outer packing for the international leg: single_wall box, double_wall box, wooden crate, or original_box_ok if the retail box can travel as is", .anyOf(["single_wall", "double_wall", "crate", "original_box_ok"]))
    var boxType: String
    @Guide(description: "True if the box needs void fill (bubble wrap, air pillows) so the goods cannot move")
    var voidFill: Bool
    @Guide(description: "True if the goods need fragile handling")
    var fragileHandling: Bool
    @Guide(description: "Battery handling instruction for the carrier, at most 12 words; empty if there is no battery")
    var batteryHandling: String
    @Guide(description: "Carrier notes for this parcel, at most 12 words; usually empty")
    var carrierNotes: String
    @Guide(description: "How to pack it, at most 14 words, like 'Double-wall box with bubble wrap; apply the UN3481 lithium label.'")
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

/// RAG picks per goods + HS-6 + passages, for the session.
enum RagPickCache {
    struct Answer: Sendable, Decodable { var passage: Int?; var hts_code: String?; var rulings: [String]?; var reason: String? }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var picks: [String: Answer] = [:]
    static func get(_ k: String) -> Answer? { lock.lock(); defer { lock.unlock() }; return picks[k] }
    static func put(_ k: String, _ a: Answer) { lock.lock(); if picks.count > 200 { picks.removeAll() }; picks[k] = a; lock.unlock() }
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
        var pick: (passage: Int, htsCode: String, rulings: [String])?
        // The same goods + HS-6 + passages get the same pick for the whole session (no flip between calls).
        let cacheKey = description.lowercased() + "|" + hs6 + "|" + r.passages.map { p in p.digits }.joined(separator: ",")
        if let c = RagPickCache.get(cacheKey) {
            pick = (c.passage ?? 0, c.hts_code ?? "", c.rulings ?? []); trace.source = .cloud
            log.notice("[Dock] rag generate cached pick=\(c.hts_code ?? "-", privacy: .public)")
        } else if Cloud.enabled, CloudQuota.pausedUntil == nil {
            do {
                // Firebase AI Logic GenerativeModel: temperature 0 and the code as an enum of the retrieved passages
                // (GeminiLanguageModel in FirebaseAILogic 13.2 sends neither temperature nor token limits).
                let codes = r.passages.map { p in p.htsno }
                let schema: Schema = .object(properties: [
                    "passage": .integer(description: "Number of the passage picked, like 2 for [P2]"),
                    "hts_code": .enumeration(values: codes, description: "HTS code of the picked passage, exactly as written in that passage"),
                    "rulings": .array(items: .string(), description: "CBP ruling numbers from the passages that support the pick; empty if none fits"),
                    "reason": .string(description: "One short sentence: why this line fits the goods"),
                ], propertyOrdering: ["passage", "hts_code", "rulings", "reason"])
                let model = Cloud.ai.generativeModel(
                    modelName: Cloud.modelName,
                    generationConfig: GenerationConfig(temperature: 0, maxOutputTokens: 200, responseMIMEType: "application/json", responseSchema: schema),
                    systemInstruction: ModelContent(role: "system", parts: HtsRag.instructions))
                let a: RagPickCache.Answer = try await Engine.cloudOnce("rag pick") {
                    let resp = try await model.generateContent(prompt)
                    guard let t = resp.text, let d = t.data(using: .utf8) else { throw DockError.emptyReply }
                    return try JSONDecoder().decode(RagPickCache.Answer.self, from: d)
                }
                pick = (a.passage ?? 0, a.hts_code ?? "", a.rulings ?? []); trace.source = .cloud
                RagPickCache.put(cacheKey, a)
            } catch {
                log.error("[Dock] rag generate cloud failed: \(String(reflecting: error), privacy: .public)")
            }
        }
        if pick == nil, SystemLanguageModel.default.isAvailable {
            do {
                let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: HtsRag.instructions)
                let k = try await session.respond(to: prompt, generating: HtsPick.self).content
                pick = (k.passage, k.htsCode, k.rulings); trace.source = .onDevice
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
    case noModel, offline, timeout(Int), quotaPaused(Date), badImage, emptyReply
    var errorDescription: String? {
        switch self {
        case .noModel: "No on-device model and no Firebase project configured."
        case .offline: "Offline: package check queued for the cloud."
        case .timeout(let s): "Cloud did not answer in \(s) s (check model name, App Check, AI Logic setup)."
        case .quotaPaused(let d): "Gemini quota exhausted: cloud checks paused until \(d.formatted(date: .omitted, time: .shortened))."
        case .badImage: "The photo could not be encoded."
        case .emptyReply: "The cloud returned an empty answer."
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

/// In-flight / finished cloud inspections by photo, so every caller awaits the same single request.
enum InspectCache {
    final class Entry: @unchecked Sendable {
        let task: Task<InspectResult, Error>
        let started: Date
        let key: String
        var reused = false
        init(task: Task<InspectResult, Error>, started: Date, key: String) { self.task = task; self.started = started; self.key = key }
        /// The result; a failed request is dropped from the cache so a later attempt can call again.
        func value() async throws -> InspectResult {
            do { return try await task.value } catch { InspectCache.drop(key); throw error }
        }
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [String: Entry] = [:]
    static func entry(_ key: String, start: @escaping @Sendable () async throws -> InspectResult) -> Entry {
        lock.lock(); defer { lock.unlock() }
        if let e = entries[key] { e.reused = true; return e }
        if entries.count > 40 { entries.removeAll() }
        let e = Entry(task: Task { try await start() }, started: Date(), key: key)
        entries[key] = e
        return e
    }
    static func drop(_ key: String) { lock.lock(); entries[key] = nil; lock.unlock() }
}

enum LabelCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [String: Task<LabelResult, Error>] = [:]
    static func entry(_ key: String, start: @escaping @Sendable () async throws -> LabelResult) -> Task<LabelResult, Error> {
        lock.lock(); defer { lock.unlock() }
        if let t = entries[key] { return t }
        if entries.count > 20 { entries.removeAll() }
        let t = Task { try await start() }
        entries[key] = t
        return t
    }
    static func drop(_ key: String) { lock.lock(); entries[key] = nil; lock.unlock() }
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

    /// Label read, cached by the photo's pixels: a prefetch and the later tool call share one read.
    static func readLabelCached(_ image: CGImage, forceCloud: Bool = false) async throws -> LabelResult {
        guard !forceCloud, let px = image.dataProvider?.data as Data? else { return try await readLabel(image, forceCloud: forceCloud) }
        let key = "label|" + SHA256.hash(data: px).map { b in String(format: "%02x", b) }.joined()
        let e = LabelCache.entry(key) { try await readLabel(image) }
        do { return try await e.value } catch { LabelCache.drop(key); throw error }
    }

    /// Package judgment in the cloud: damage grade, contents, HS code, restrictions, packing.
    /// Our bench showed on-device models under-rate damage and invent HS codes, so this never runs locally.
    /// `contents`: the photo shows the goods out of an opened box (contentsInstructions), not the parcel itself.
    /// ONE cloud call per photo: the call is cached by the photo's bytes (+ mode + country), so a prefetch, the
    /// worker's shutter and the Live tool all await the same request.
    static func inspect(_ image: CGImage, country: String, contents: Bool = false) async throws -> InspectResult {
        try await inspectEntry(image, country: country, contents: contents).value()
    }

    /// The cached (or newly started) cloud inspection for this photo. `reused` = it was already in flight or done.
    static func inspectEntry(_ image: CGImage, country: String, contents: Bool = false) throws -> InspectCache.Entry {
        guard Cloud.enabled else { throw DockError.noModel }
        try CloudQuota.gate()
        guard let jpeg = jpeg(image, maxSide: 768, quality: 0.7) else { throw DockError.badImage }
        let key = (contents ? "contents|" : "box|") + country + "|" + SHA256.hash(data: jpeg).map { b in String(format: "%02x", b) }.joined()
        return InspectCache.entry(key) { try await inspectCloud(jpeg, country: country, contents: contents) }
    }

    /// Long side at most `maxSide` px, JPEG at `quality` (768 px / 0.7: about 60-70 KB instead of ~320 KB at 1600 px).
    static func jpeg(_ image: CGImage, maxSide: CGFloat, quality: CGFloat) -> Data? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let s = min(1, maxSide / max(w, h))
        let size = CGSize(width: (w * s).rounded(), height: (h * s).rounded())
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1; fmt.opaque = true
        let small = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            UIImage(cgImage: image).draw(in: CGRect(origin: .zero, size: size))
        }
        return small.jpegData(compressionQuality: quality)
    }

    /// The inspect schema for the Firebase AI Logic GenerativeModel: same keys, enums and descriptions as `Inspection`
    /// (decoded with GeneratedContent(json:)). This path, unlike GeminiLanguageModel in FirebaseAILogic 13.2, sends
    /// temperature, maxOutputTokens and our own 768 px JPEG.
    static let inspectFields: [(String, Schema)] = {
        let body: [(String, Schema)] = [
            ("condition", .enumeration(values: ["intact", "minor_damage", "major_damage", "no_parcel"], description: "Parcel condition")),
            ("damageNotes", .string(description: "Any damage, at most 12 words; empty if intact")),
            ("contents", .string(description: "What the item most likely is, from box print, brand, visible items or label; unknown if you cannot tell")),
            ("hs6", .string(description: "6-digit Harmonized System code for the contents, digits only; empty if contents unknown")),
            ("handling", .array(items: .string(), description: "Handling flags chosen from: fragile, liquid, lithium_battery, aerosol, perfume, magnet, heavy, oversize, perishable")),
            ("restricted", .boolean(description: "True if commonly prohibited or restricted for international air shipping")),
            ("packing", .string(description: "Packing instructions for the international leg, at most 12 words")),
            ("photosNeeded", .boolean(description: "True if the customer should get damage photos before we ship")),
            ("customsDescription", .string(description: "Plain customs description of the goods for a CN23 form, specific: material and use, like 'Men's cotton T-shirts' or 'Handheld electronic multi-tool with lithium-ion battery'")),
            ("quantity", .integer(description: "Estimated number of items inside, at least 1")),
            ("lithium", .enumeration(values: ["none", "in_equipment", "with_equipment", "battery_only"], description: "Lithium battery status")),
            ("destinationVerdict", .enumeration(values: ["allowed", "restricted", "prohibited"], description: "Can these goods be shipped by air courier to the destination country")),
            ("destinationNote", .string(description: "Why, and what document, license or carrier rule applies at the destination, at most 20 words; empty if plainly allowed")),
            ("sizeClass", .enumeration(values: ["small", "medium", "large", "oversize"], description: "Box size judged against the photo: small fits in one hand, medium shoebox to carry-on, large bigger than carry-on, oversize needs two people or a pallet")),
            ("boxType", .enumeration(values: ["single_wall", "double_wall", "crate", "original_box_ok"], description: "Outer packing for the international leg: single_wall box, double_wall box, wooden crate, or original_box_ok if the retail box can travel as is")),
            ("voidFill", .boolean(description: "True if the box needs void fill (bubble wrap, air pillows) so the goods cannot move")),
            ("fragileHandling", .boolean(description: "True if the goods need fragile handling")),
            ("batteryHandling", .string(description: "Battery handling instruction for the carrier, at most 12 words; empty if there is no battery")),
            ("carrierNotes", .string(description: "Carrier notes for this parcel, at most 12 words; usually empty")),
            ("packSummary", .string(description: "How to pack it, at most 14 words, like 'Double-wall box with bubble wrap; apply the UN3481 lithium label.'")),
        ]
        return body
    }()
    static let inspectSchema: Schema = .object(properties: Dictionary(uniqueKeysWithValues: inspectFields), propertyOrdering: inspectFields.map { f in f.0 })

    private static func inspectCloud(_ jpeg: Data, country: String, contents: Bool) async throws -> InspectResult {
        let t0 = Date()
        let instructions = contents ? contentsInstructions : inspectInstructions
        let prompt = inspectPrompt(country: country, contents: contents)
        let model = Cloud.ai.generativeModel(
            modelName: Cloud.modelName,
            generationConfig: GenerationConfig(temperature: 0, maxOutputTokens: 1024, responseMIMEType: "application/json", responseSchema: inspectSchema),
            systemInstruction: ModelContent(role: "system", parts: instructions))
        let kb = jpeg.count / 1024
        log.notice("[Dock] inspect request \(contents ? "contents" : "box", privacy: .public) jpeg=\(kb) KB model=\(Cloud.modelName, privacy: .public)")
        let text: String = try await cloudOnce(contents ? "inspect contents" : "inspect") {
            let r = try await model.generateContent(prompt, InlineDataPart(data: jpeg, mimeType: "image/jpeg"))
            guard let t = r.text, !t.isEmpty else { throw DockError.emptyReply }
            return t
        }
        let i = try Inspection(GeneratedContent(json: text))
        return InspectResult(inspection: i, ms: ms(since: t0))
    }

    /// One tiny request at launch so the first inspection is not a cold call (counts 1 call against the daily quota).
    static func warmUp() async {
        guard Cloud.enabled, CloudQuota.pausedUntil == nil else { return }
        let t0 = Date()
        let m = Cloud.ai.generativeModel(modelName: Cloud.modelName, generationConfig: GenerationConfig(temperature: 0, maxOutputTokens: 32))
        do {
            _ = try await withTimeout(10) { try await m.generateContent("Reply OK.").text ?? "" }
            log.notice("[Dock] warm-up generateContent ok in \(ms(since: t0)) ms model=\(Cloud.modelName, privacy: .public)")
        } catch {
            if CloudQuota.isQuota(error) { CloudQuota.trip(error) }
            log.error("[Dock] warm-up failed: \(String(reflecting: error), privacy: .public)")
        }
    }

    /// Second identical request if the first is still out after this many seconds (free-tier tail latency: 2 of 6
    /// probe calls took 12.7 s and 26.4 s, the rest 1.9-4.6 s). Costs one extra call only for slow photos. nil = off.
    static let hedgeAfter: Double? = 5
    static let cloudBudget: Double = 20

    /// One cloud attempt (plus the hedge) inside `cloudBudget`; one retry only for a fast transient failure (503/500).
    /// No retry on a timeout: the caller falls back to the device instead of calling the cloud again.
    static func cloudOnce<T: Sendable>(_ what: String, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        let t0 = Date()
        try CloudQuota.gate()
        let run: @Sendable () async throws -> T = { try await hedged(what, op) }
        do {
            return try await withTimeout(cloudBudget, run)
        } catch {
            if CloudQuota.isQuota(error) { CloudQuota.trip(error); throw error }
            if case DockError.timeout = error { throw error }
            let left = cloudBudget - Date().timeIntervalSince(t0) - 1
            guard let reason = retryReason(error), left >= 6 else { throw error }
            log.notice("[Dock] cloud retry 1 after \(reason, privacy: .public) (\(what, privacy: .public), \(Int(left)) s left)")
            try await Task.sleep(for: .seconds(1))
            return try await withTimeout(left, run)
        }
    }

    /// First answer wins; the hedge is sent only while the first request is still out after `hedgeAfter`.
    static func hedged<T: Sendable>(_ what: String, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        guard let after = hedgeAfter else { return try await op() }
        return try await withThrowingTaskGroup(of: T?.self) { g in
            g.addTask { try await op() }
            g.addTask {
                try await Task.sleep(for: .seconds(after))
                if CloudQuota.pausedUntil != nil { return nil }
                log.notice("[Dock] cloud hedge: \(what, privacy: .public) still out after \(Int(after)) s, second request sent")
                return try await op()
            }
            defer { g.cancelAll() }
            var firstError: Error?
            while true {
                do {
                    guard let next = try await g.next() else { break }
                    if let v = next { return v }
                } catch {
                    if CloudQuota.isQuota(error) { throw error }
                    if firstError == nil { firstError = error }
                }
            }
            throw firstError ?? DockError.timeout(Int(after))
        }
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

    /// Paperwork calls that nobody is waiting on at a counter: up to `attempts` tries, `timeout` seconds each, with a
    /// growing pause (2 s, 5 s, 9 s). Stops at once on a quota error or an error that a retry cannot fix.
    static func cloudTry<T: Sendable>(_ what: String, attempts: Int = 3, timeout: Double = 30, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        var last: Error = DockError.emptyReply
        for n in 1 ... max(attempts, 1) {
            try CloudQuota.gate()
            do { return try await withTimeout(timeout, op) }
            catch {
                last = error
                if CloudQuota.isQuota(error) { CloudQuota.trip(error); throw error }
                guard let reason = retryReason(error), n < attempts else { throw error }
                let wait = [2.0, 5.0, 9.0][min(n - 1, 2)]
                log.notice("[Dock] cloud try \(n) of \(attempts) failed (\(reason, privacy: .public)), again in \(Int(wait)) s (\(what, privacy: .public))")
                try await Task.sleep(for: .seconds(wait))
            }
        }
        throw last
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


// MARK: - Firebase AI decides the put-away zone and the pick path (Gemini online, the on-device model offline)

@Generable
struct PlacePick {
    @Guide(description: "The zone for this parcel", .anyOf(["shelf", "floor", "dg", "cage", "hold"]))
    var zone: String
    @Guide(description: "One short reason, under 10 words, from the facts given")
    var reason: String
}

@Generable
struct PathPick {
    @Guide(description: "Every stop code exactly once, in walking order")
    var order: [String]
    @Guide(description: "One short reason, under 12 words")
    var reason: String
}

struct PlaceChoice: Sendable, Hashable {
    let key: String
    let zone: Zone
    let reason: String
    let source: Source
    let ms: Int
}

struct PathChoice: Sendable, Hashable {
    let order: [String]
    let reason: String
    let source: Source
    let ms: Int
}

enum Placer {
    /// From the business profile: its own areas and what each is for.
    static var instructions: String { Business.current.placerInstructions }

    private struct Answer: Decodable { let zone: String; let reason: String }

    static func decide(key: String, facts: String) async -> PlaceChoice? {
        let t0 = Date()
        if Cloud.enabled, CloudQuota.pausedUntil == nil {
            do {
                let schema: Schema = .object(properties: [
                    "zone": .enumeration(values: ["shelf", "floor", "dg", "cage", "hold"]),
                    "reason": .string(description: "One short reason, under 10 words, from the facts given"),
                ], propertyOrdering: ["zone", "reason"])
                let model = Cloud.ai.generativeModel(
                    modelName: Cloud.modelName,
                    generationConfig: GenerationConfig(temperature: 0, maxOutputTokens: 80, responseMIMEType: "application/json", responseSchema: schema),
                    systemInstruction: ModelContent(role: "system", parts: instructions))
                let a: Answer = try await Engine.cloudOnce("placement") {
                    let resp = try await model.generateContent(facts)
                    guard let t = resp.text, let d = t.data(using: .utf8) else { throw DockError.emptyReply }
                    return try JSONDecoder().decode(Answer.self, from: d)
                }
                if let z = Zone(rawValue: a.zone) { return PlaceChoice(key: key, zone: z, reason: a.reason, source: .cloud, ms: Engine.ms(since: t0)) }
            } catch {
                log.error("[Dock] placement cloud failed: \(String(reflecting: error), privacy: .public)")
            }
        }
        if SystemLanguageModel.default.isAvailable {
            do {
                let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
                let k = try await session.respond(to: facts, generating: PlacePick.self).content
                if let z = Zone(rawValue: k.zone) { return PlaceChoice(key: key, zone: z, reason: k.reason, source: .onDevice, ms: Engine.ms(since: t0)) }
            } catch { log.error("[Dock] placement on-device failed: \(String(reflecting: error), privacy: .public)") }
        }
        return nil
    }
}

enum PathPlanner {
    static let instructions = """
    You order the pick stops for one outbound shipment in a warehouse, as the shortest sensible walk.
    Shelf codes are AISLE-BAY-LEVEL like C-07-1: aisles A to F side by side, bays 01 to 12 along each aisle.
    Walk the aisles in order, bays ascending inside an aisle. FL codes are the large box floor: pick those last, they need the cart.
    Return every stop exactly once. The reason is at most 10 words.
    """

    private struct Answer: Decodable { let order: [String]; let reason: String }

    static func decide(stops: [String]) async -> PathChoice? {
        let t0 = Date()
        let prompt = "Stops to pick: " + stops.shuffled().joined(separator: ", ")
        var got: (order: [String], reason: String, source: Source)?
        if Cloud.enabled, CloudQuota.pausedUntil == nil {
            do {
                let schema: Schema = .object(properties: [
                    "order": .array(items: .enumeration(values: stops), description: "Every stop exactly once, in walking order"),
                    "reason": .string(description: "One short reason, under 12 words"),
                ], propertyOrdering: ["order", "reason"])
                let model = Cloud.ai.generativeModel(
                    modelName: Cloud.modelName,
                    generationConfig: GenerationConfig(temperature: 0, maxOutputTokens: 160, responseMIMEType: "application/json", responseSchema: schema),
                    systemInstruction: ModelContent(role: "system", parts: instructions))
                let a: Answer = try await Engine.cloudOnce("pick path") {
                    let resp = try await model.generateContent(prompt)
                    guard let t = resp.text, let d = t.data(using: .utf8) else { throw DockError.emptyReply }
                    return try JSONDecoder().decode(Answer.self, from: d)
                }
                got = (a.order, a.reason, .cloud)
            } catch {
                log.error("[Dock] pick path cloud failed: \(String(reflecting: error), privacy: .public)")
            }
        }
        if got == nil, SystemLanguageModel.default.isAvailable {
            do {
                let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
                let k = try await session.respond(to: prompt, generating: PathPick.self).content
                got = (k.order, k.reason, .onDevice)
            } catch { log.error("[Dock] pick path on-device failed: \(String(reflecting: error), privacy: .public)") }
        }
        guard let got else { return nil }
        // Counts only if it is exactly the same stops, each once.
        guard got.order.count == stops.count, Set(got.order) == Set(stops) else {
            log.error("[Dock] pick path rejected: not the same stops (\(got.order.joined(separator: ","), privacy: .public))")
            return nil
        }
        return PathChoice(order: got.order, reason: got.reason, source: got.source, ms: Engine.ms(since: t0))
    }
}


// MARK: - Damage claim: Firebase AI writes it from the inspection (Gemini online, the on-device model offline)

@Generable
struct ClaimDraft {
    @Guide(description: "Who the claim goes to: the carrier or the sender, by name")
    var to: String
    @Guide(description: "Subject line with the tracking number")
    var subject: String
    @Guide(description: "The claim, 3 to 5 short sentences: what arrived, the damage seen, what is asked for. Facts only.")
    var message: String
    @Guide(description: "What is asked for", .anyOf(["refund", "replacement", "inspection by the carrier"]))
    var ask: String
}

struct ClaimResult: Sendable, Hashable {
    let to: String, subject: String, message: String, ask: String
    let source: Source
    let ms: Int
    var text: String { "To: \(to)\nSubject: \(subject)\n\n\(message)" }
}

enum Claims {
    static let instructions = "You write short, factual damage claims for a small business that received a damaged delivery. Use only the facts given. No threats, no invented amounts, no invented dates. Plain, polite, firm."

    private struct Answer: Decodable { let to: String; let subject: String; let message: String; let ask: String }

    static func draft(facts: String) async -> ClaimResult? {
        let t0 = Date()
        if Cloud.enabled, CloudQuota.pausedUntil == nil {
            do {
                let schema: Schema = .object(properties: [
                    "to": .string(description: "Who the claim goes to: the carrier or the sender, by name"),
                    "subject": .string(description: "Subject line with the tracking number"),
                    "message": .string(description: "The claim, 3 to 5 short sentences: what arrived, the damage seen, what is asked for. Facts only."),
                    "ask": .enumeration(values: ["refund", "replacement", "inspection by the carrier"]),
                ], propertyOrdering: ["to", "subject", "message", "ask"])
                let model = Cloud.ai.generativeModel(
                    modelName: Cloud.modelName,
                    generationConfig: GenerationConfig(temperature: 0, maxOutputTokens: 300, responseMIMEType: "application/json", responseSchema: schema),
                    systemInstruction: ModelContent(role: "system", parts: instructions))
                let a: Answer = try await Engine.cloudOnce("claim") {
                    let resp = try await model.generateContent(facts)
                    guard let t = resp.text, let d = t.data(using: .utf8) else { throw DockError.emptyReply }
                    return try JSONDecoder().decode(Answer.self, from: d)
                }
                return ClaimResult(to: a.to, subject: a.subject, message: a.message, ask: a.ask, source: .cloud, ms: Engine.ms(since: t0))
            } catch {
                log.error("[Dock] claim cloud failed: \(String(reflecting: error), privacy: .public)")
            }
        }
        if SystemLanguageModel.default.isAvailable {
            do {
                let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
                let k = try await session.respond(to: facts, generating: ClaimDraft.self).content
                return ClaimResult(to: k.to, subject: k.subject, message: k.message, ask: k.ask, source: .onDevice, ms: Engine.ms(since: t0))
            } catch { log.error("[Dock] claim on-device failed: \(String(reflecting: error), privacy: .public)") }
        }
        return nil
    }
}
