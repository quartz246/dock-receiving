import SwiftUI
import UIKit
import FoundationModels
import AVFoundation
import Speech
import CoreImage
import CoreImage.CIFilterBuiltins
import FirebaseAILogic

@main
struct DockApp: App {
    init() { Cloud.configure() }
    var body: some Scene { WindowGroup { ContentView().preferredColorScheme(.dark) } }
}

/// Camera capture via the system camera UI.
struct CameraPicker: UIViewControllerRepresentable {
    var onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        p.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        p.delegate = context.coordinator
        return p
    }
    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ p: CameraPicker) { parent = p }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let img = info[.originalImage] as? UIImage { parent.onImage(img) }
            parent.dismiss()
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}

extension UIImage {
    /// Upright CGImage, longest side capped (keeps OCR sharp, keeps uploads small).
    func uprightCG(maxSide: CGFloat = 1600) -> CGImage? {
        let s = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: size.width * s, height: size.height * s)
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
        return UIGraphicsImageRenderer(size: target, format: fmt).image { _ in draw(in: CGRect(origin: .zero, size: target)) }.cgImage
    }
}

// MARK: - Barcode + printing

enum Barcode {
    /// Code128 of `text`, scaled up with nearest-neighbour sampling so bars stay crisp on a thermal printer.
    static func code128(_ text: String, scale: CGFloat = 6) -> CGImage? {
        let f = CIFilter.code128BarcodeGenerator()
        f.message = Data(text.utf8)
        f.quietSpace = 0
        guard let out = f.outputImage?.samplingNearest().transformed(by: CGAffineTransform(scaleX: scale, y: scale)) else { return nil }
        return CIContext(options: [.useSoftwareRenderer: false]).createCGImage(out, from: out.extent.integral)
    }
}

enum Printer {
    /// AirPrint straight from code (used by voice commands; buttons use ShareLink).
    @MainActor static func print(_ image: UIImage, name: String) {
        let info = UIPrintInfo.printInfo()
        info.outputType = .grayscale
        info.jobName = name
        let c = UIPrintInteractionController.shared
        c.printInfo = info
        c.printingItem = image
        c.present(animated: true)
        log.notice("[Dock] print \(name, privacy: .public)")
    }
}

// MARK: - Voice out

/// Spoken announcements so a worker with full hands never has to look at the screen.
@MainActor
@Observable
final class Speaker {
    static let shared = Speaker()
    var on: Bool { didSet { UserDefaults.standard.set(on, forKey: "dock.voice.on"); if !on { synth.stopSpeaking(at: .immediate) } } }
    private(set) var last = ""
    @ObservationIgnored private let synth = AVSpeechSynthesizer()
    /// Set while a Gemini Live session talks, so two voices never overlap.
    @ObservationIgnored var muted = false

    init() { on = UserDefaults.standard.object(forKey: "dock.voice.on") as? Bool ?? true }

    func say(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        last = t
        guard on, !muted else { return }
        let s = AVAudioSession.sharedInstance()
        if s.category != .playAndRecord { try? s.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers]) }
        try? s.setActive(true)
        synth.stopSpeaking(at: .immediate)
        let u = AVSpeechUtterance(string: t)
        u.voice = AVSpeechSynthesisVoice(language: "en-US")
        u.rate = AVSpeechUtteranceDefaultSpeechRate
        synth.speak(u)
    }
    func repeatLast() { say(last.isEmpty ? "Nothing to repeat yet." : last) }

    /// "VBX-61750" -> "V B X, 6 1 7 5 0": letter by letter, a pause at each dash.
    static func spell(_ s: String) -> String {
        s.uppercased().split(separator: "-").map { $0.map(String.init).joined(separator: " ") }.joined(separator: ", ")
    }
}

// MARK: - Voice in

/// Push-to-talk: tap to listen, it stops by itself after a short silence (or tap again).
/// Speech is recognised on the phone whenever the device supports it.
@MainActor
@Observable
final class Listener {
    static let shared = Listener()
    private(set) var listening = false
    private(set) var transcript = ""
    var error: String?
    var onFinal: ((String) -> Void)?

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var silence: Task<Void, Never>?
    @ObservationIgnored private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    @ObservationIgnored private var t0 = Date()
    private(set) var onDevice = false

    /// The build must declare both usage strings, or iOS kills the app on the permission prompt.
    static var declared: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil
            && Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil
    }

    func toggle() { listening ? finish() : start() }

    func start() {
        guard !listening else { return }
        error = nil; transcript = ""
        guard Self.declared else { error = "Voice input needs the microphone and speech permissions in this build."; return }
        Task {
            guard await Self.speechAuthorized() else { error = "Speech recognition is off for Dock in Settings."; return }
            guard await AVAudioApplication.requestRecordPermission() else { error = "Microphone is off for Dock in Settings."; return }
            guard let recognizer, recognizer.isAvailable else { error = "Speech recognition is not available right now."; return }
            do { try begin(recognizer) } catch {
                self.error = "Could not start the microphone."
                log.error("[Dock] voice start failed: \(String(reflecting: error), privacy: .public)")
                teardown()
            }
        }
    }

    private func begin(_ recognizer: SFSpeechRecognizer) throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])
        try s.setActive(true, options: .notifyOthersOnDeactivation)
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        onDevice = recognizer.supportsOnDeviceRecognition
        if onDevice { req.requiresOnDeviceRecognition = true }
        req.contextualStrings = ["confirm", "put away", "next", "repeat", "print label", "print contents", "damaged", "cancel", "suite"]
        request = req
        Self.tap(engine.inputNode, req)
        engine.prepare()
        try engine.start()
        listening = true; t0 = Date()
        log.notice("[Dock] voice listen start on_device=\(self.onDevice)")
        task = Self.recognize(recognizer, req) { [weak self] text, final, failed in
            guard let self, self.listening else { return }
            if let text { self.transcript = text; self.armSilence() }
            if final || failed { self.finish() }
        }
        armSilence(seconds: 6)
    }

    /// Stop after 1.5 s without new words (6 s if nothing was said yet).
    private func armSilence(seconds: Double = 1.5) {
        silence?.cancel()
        silence = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.finish()
        }
    }

    func finish() {
        guard listening else { return }
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        log.notice("[Dock] voice heard in \(Engine.ms(since: self.t0)) ms on_device=\(self.onDevice) chars=\(text.count)")
        teardown()
        if !text.isEmpty { onFinal?(text) }
    }

    private func teardown() {
        silence?.cancel(); silence = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio(); request = nil
        task?.cancel(); task = nil
        listening = false
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
    }

    // Callbacks below run on audio / recognizer threads: keep them out of the main actor.
    nonisolated private static func tap(_ input: AVAudioInputNode, _ req: SFSpeechAudioBufferRecognitionRequest) {
        let fmt = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        nonisolated(unsafe) let r = req
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { buf, _ in r.append(buf) }
    }

    nonisolated private static func recognize(_ r: SFSpeechRecognizer, _ req: SFSpeechAudioBufferRecognitionRequest,
                                              _ update: @escaping @Sendable @MainActor (String?, Bool, Bool) -> Void) -> SFSpeechRecognitionTask {
        r.recognitionTask(with: req) { result, err in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal ?? false
            let failed = err != nil
            Task { @MainActor in update(text, final, failed) }
        }
    }

    nonisolated private static func speechAuthorized() async -> Bool {
        let s: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        return s == .authorized
    }
}

// MARK: - Talk to Dock (Gemini Live through Firebase AI Logic)

/// One line of the live transcript.
struct LiveLine: Identifiable, Hashable {
    enum Role: Hashable { case worker, dock, action, failed }
    let id = UUID()
    let role: Role
    var text: String
}

/// Result of a tool run against the receiving state.
struct ToolResult {
    let response: [String: Any]
    let chip: String
    var ok = true
}

/// Hands-free conversation: mic audio streams to Gemini Live, Dock's voice streams back,
/// and every action or lookup goes through a function call executed on this phone.
@MainActor
@Observable
final class Live {
    static let shared = Live()
    static let modelName = "gemini-3.1-flash-live-preview"   // measured: setup 680 ms, first audio 1.38 s
    static let silenceLimit: TimeInterval = 60

    private(set) var active = false
    private(set) var connecting = false
    private(set) var speaking = false
    private(set) var lines: [LiveLine] = []
    var error: String?

    @ObservationIgnored weak var dock: Dock?
    @ObservationIgnored private var session: LiveSession?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var player: AVAudioPlayerNode?
    @ObservationIgnored private var playFormat: AVAudioFormat?
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var lastActivity = Date()
    @ObservationIgnored private var t0 = Date()
    @ObservationIgnored private var firstAudio = true
    @ObservationIgnored private var pendingBuffers = 0
    @ObservationIgnored private var mic: AsyncStream<Data>.Continuation?

    static var micDeclared: Bool { Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil }

    func clear() { lines = []; error = nil }

    func toggle(_ dock: Dock) { active || connecting ? stop(reason: nil) : start(dock) }

    func start(_ dock: Dock) {
        guard !active, !connecting else { return }
        self.dock = dock
        error = nil
        guard Self.micDeclared else {
            error = "Talk to Dock needs microphone permission in this build."
            return
        }
        guard Cloud.enabled else { fallback("Talk to Dock needs the cloud (no Firebase project in this build)."); return }
        lines = []
        connecting = true
        t0 = Date()
        Task {
            guard await AVAudioApplication.requestRecordPermission() else {
                connecting = false; error = "Microphone is off for Dock in Settings."; return
            }
            do {
                let model = Cloud.ai.liveModel(
                    modelName: Self.modelName,
                    generationConfig: LiveGenerationConfig(responseModalities: [.audio],
                                                           inputAudioTranscription: AudioTranscriptionConfig(),
                                                           outputAudioTranscription: AudioTranscriptionConfig()),
                    tools: [.functionDeclarations(Self.declarations)],
                    systemInstruction: ModelContent(role: "system", parts: Self.instructions)
                )
                let s = try await model.connect()
                guard connecting else { await s.close(); return }   // worker tapped stop while connecting
                session = s
                log.notice("[Dock] live connect ok in \(Engine.ms(since: self.t0)) ms model=\(Self.modelName, privacy: .public)")
                try startAudio(s)
                connecting = false; active = true; firstAudio = true; lastActivity = Date()
                Speaker.shared.muted = true
                tasks.append(Task { await self.receive(s) })
                tasks.append(Task { await self.watchSilence() })
            } catch {
                log.error("[Dock] live connect failed after \(Engine.ms(since: self.t0)) ms: \(String(reflecting: error), privacy: .public)")
                teardown()
                fallback("Live voice unavailable (\(Self.describe(error))). Using on-device push-to-talk.")
            }
        }
    }

    func stop(reason: String?) {
        guard active || connecting else { return }
        log.notice("[Dock] live stop after \(Engine.ms(since: self.t0)) ms reason=\(reason ?? "worker", privacy: .public)")
        if let reason { lines.append(LiveLine(role: .action, text: reason)) }
        let s = session
        teardown()
        Task { await s?.close() }
    }

    private func teardown() {
        tasks.forEach { $0.cancel() }; tasks = []
        mic?.finish(); mic = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            player?.stop()
            engine.stop()
        }
        engine = nil; player = nil; session = nil
        active = false; connecting = false; speaking = false
        Speaker.shared.muted = false
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
    }

    /// Live failed: say so, then fall back to the on-device push-to-talk path.
    private func fallback(_ why: String) {
        error = why
        Speaker.shared.say(why.hasPrefix("Live voice unavailable") ? "Live voice unavailable. Using push to talk on this phone." : why)
        Listener.shared.start()
    }

    static func describe(_ e: Error) -> String {
        if e is LiveSessionSetupError { return "setup rejected" }
        if e is LiveSessionLostConnectionError { return "connection lost" }
        if (e as NSError).domain == NSURLErrorDomain { return "offline" }
        return "error"
    }

    // MARK: audio

    private func startAudio(_ s: LiveSession) throws {
        let a = AVAudioSession.sharedInstance()
        // voiceChat turns on Apple's echo cancellation, so Dock's voice does not loop back into the mic.
        try a.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker])
        try a.setActive(true, options: .notifyOthersOnDeactivation)
        let engine = AVAudioEngine()
        let input = engine.inputNode
        try input.setVoiceProcessingEnabled(true)
        let player = AVAudioPlayerNode()
        guard let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false),
              let sendFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)
        else { throw DockError.noModel }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)
        let (stream, cont) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(64))
        try Self.tapMic(input, to: sendFormat, cont)
        engine.prepare()
        try engine.start()
        player.play()
        self.engine = engine; self.player = player; self.playFormat = playFormat; self.mic = cont
        // One sender keeps audio chunks in order.
        tasks.append(Task.detached {
            for await chunk in stream { await s.sendAudioRealtime(chunk) }
        })
        // Every 2 s: is the mic delivering audio, and how loud? (peak of 32767 = full scale; speech is usually > 2000)
        Self.micBytes = 0; Self.micPeak = 0; Self.micTaps = 0
        tasks.append(Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                let b = Self.micBytes, pk = Self.micPeak, t = Self.micTaps
                Self.micBytes = 0; Self.micPeak = 0; Self.micTaps = 0
                log.notice("[Dock] live mic 2s: taps=\(t) sent=\(b / 1024) KB peak=\(pk)")
            }
        })
    }

    /// Mic diagnostics (audio thread writes, a logger task reads; approximate counters are fine for logs).
    nonisolated(unsafe) static var micBytes = 0
    nonisolated(unsafe) static var micPeak: Int16 = 0
    nonisolated(unsafe) static var micTaps = 0

    /// Resampler phase carried across tap buffers (audio thread only).
    nonisolated(unsafe) static var micPhase = 0.0

    /// Mic -> 16 kHz mono Int16 PCM, converted by hand: channel 0 of whatever the hardware delivers (Float32 or Int16,
    /// any rate, any channel count), linear-interpolated to 16 kHz. No AVAudioConverter: it can silently emit 0 frames.
    nonisolated private static func tapMic(_ input: AVAudioInputNode, to out: AVAudioFormat, _ cont: AsyncStream<Data>.Continuation) throws {
        let inFormat = input.outputFormat(forBus: 0)
        log.notice("[Dock] live mic format \(inFormat.sampleRate, privacy: .public) Hz ch=\(inFormat.channelCount) common=\(inFormat.commonFormat.rawValue) interleaved=\(inFormat.isInterleaved)")
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else { log.error("[Dock] live mic has no input format"); throw DockError.noModel }
        let step = inFormat.sampleRate / out.sampleRate   // input samples per output sample
        micPhase = 0
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { buf, _ in
            micTaps += 1
            let n = Int(buf.frameLength); guard n > 1 else { return }
            let stride = buf.format.isInterleaved ? Int(buf.format.channelCount) : 1
            // Read channel 0 as Float in [-1, 1].
            var x = [Float](repeating: 0, count: n)
            if let f = buf.floatChannelData { for k in 0..<n { x[k] = f[0][k * stride] } }
            else if let q = buf.int16ChannelData { for k in 0..<n { x[k] = Float(q[0][k * stride]) / 32768 } }
            else { return }
            var outS = [Int16](); outS.reserveCapacity(Int(Double(n) / step) + 2)
            var pos = micPhase
            var pk: Int16 = 0
            while pos < Double(n - 1) {
                let k = Int(pos), t = Float(pos - Double(k))
                let v = max(-1, min(1, x[k] * (1 - t) + x[k + 1] * t))
                let s16 = Int16(v * 32767); outS.append(s16)
                let a = s16 == .min ? .max : abs(s16); if a > pk { pk = a }
                pos += step
            }
            micPhase = pos - Double(n - 1)
            guard !outS.isEmpty else { return }
            if pk > micPeak { micPeak = pk }
            micBytes += outS.count * 2
            cont.yield(outS.withUnsafeBufferPointer { Data(buffer: $0) })
        }
    }

    /// Model audio arrives as 24 kHz Int16 PCM; the player wants Float32.
    private func play(_ data: Data, mimeType: String) {
        guard let player, let playFormat else { return }
        let n = data.count / 2
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(n)) else { return }
        buf.frameLength = AVAudioFrameCount(n)
        let dst = buf.floatChannelData![0]
        data.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for i in 0..<n { dst[i] = Float(Int16(littleEndian: src[i])) / 32768 }
        }
        if firstAudio {
            firstAudio = false
            log.notice("[Dock] live first audio in \(Engine.ms(since: self.t0)) ms mime=\(mimeType, privacy: .public)")
        }
        pendingBuffers += 1; speaking = true
        Self.schedule(player, buf) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.pendingBuffers = max(0, self.pendingBuffers - 1)
                if self.pendingBuffers == 0 { self.speaking = false; self.lastActivity = Date() }
            }
        }
        if !player.isPlaying { player.play() }
    }

    /// The completion runs on the audio render thread: keep it off the main actor.
    nonisolated private static func schedule(_ p: AVAudioPlayerNode, _ b: AVAudioPCMBuffer, done: @escaping @Sendable () -> Void) {
        p.scheduleBuffer(b) { done() }
    }

    private func stopPlayback() {
        player?.stop(); pendingBuffers = 0; speaking = false
        player?.play()
    }

    // MARK: messages

    private func receive(_ s: LiveSession) async {
        do {
            for try await msg in s.responses {
                guard !Task.isCancelled else { return }
                switch msg.payload {
                case .content(let c):
                    if c.wasInterrupted { stopPlayback(); log.notice("[Dock] live interrupted by worker") }
                    if let t = c.inputAudioTranscription?.text, !t.isEmpty { append(.worker, t); lastActivity = Date(); log.notice("[Dock] live heard: \(t, privacy: .public)") }
                    if let t = c.outputAudioTranscription?.text, !t.isEmpty { append(.dock, t) }
                    for part in c.modelTurn?.parts ?? [] {
                        if let a = part as? InlineDataPart, a.mimeType.hasPrefix("audio") { play(a.data, mimeType: a.mimeType); lastActivity = Date() }
                    }
                case .toolCall(let call):
                    lastActivity = Date()
                    var out: [FunctionResponsePart] = []
                    for fc in call.functionCalls ?? [] {
                        let t = Date()
                        var args: [String: String] = [:]
                        for (k, v) in fc.args { if case .string(let x) = v { args[k] = x } }
                        let r = dock?.runTool(fc.name, args) ?? ToolResult(response: ["ok": false, "error": "no receiving state"], chip: "\(fc.name) unavailable", ok: false)
                        log.notice("[Dock] live tool \(fc.name, privacy: .public) ok=\(r.ok) in \(Engine.ms(since: t)) ms")
                        lines.append(LiveLine(role: r.ok ? .action : .failed, text: r.chip))
                        out.append(FunctionResponsePart(name: fc.name, response: Self.json(r.response), functionId: fc.functionId))
                    }
                    if !out.isEmpty { await s.sendFunctionResponses(out) }
                case .goingAwayNotice:
                    log.notice("[Dock] live server going away")
                default:
                    break
                }
            }
            if active { stop(reason: "Session ended") }
        } catch {
            guard !Task.isCancelled else { return }
            log.error("[Dock] live stream failed: \(String(reflecting: error), privacy: .public)")
            let hadSession = active
            teardown()
            if hadSession { fallback("Live voice unavailable (\(Self.describe(error))). Using on-device push-to-talk.") }
        }
    }

    /// Transcripts stream in pieces: extend the current line while the same voice keeps talking.
    private func append(_ role: LiveLine.Role, _ text: String) {
        if let last = lines.last, last.role == role { lines[lines.count - 1].text += text }
        else { lines.append(LiveLine(role: role, text: text.trimmingCharacters(in: .whitespaces))) }
    }

    private func watchSilence() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(5))
            if active && !speaking && Date().timeIntervalSince(lastActivity) > Self.silenceLimit {
                stop(reason: "Closed after a minute of silence")
                return
            }
        }
    }

    static func json(_ d: [String: Any]) -> JSONObject { d.mapValues(value) }
    static func value(_ v: Any) -> JSONValue {
        switch v {
        case let b as Bool: .bool(b)
        case let i as Int: .number(Double(i))
        case let x as Double: .number(x)
        case let s as String: .string(s)
        case let a as [Any]: .array(a.map(value))
        case let o as [String: Any]: .object(json(o))
        default: .null
        }
    }

    // MARK: model setup

    static let instructions = """
    You are Dock, the receiving assistant at a package forwarding warehouse that re-ships US purchases abroad.
    You talk to a dock worker who has gloves on and both hands busy. Keep every answer short and spoken: one or two sentences.
    Say suite numbers and location codes letter by letter and digit by digit, for example F L zero seven.
    Use the tools for every action and every lookup; never guess what is in the warehouse or what happened.
    After an action, confirm in a few words what you did. If a tool says it cannot do something, say why in one sentence.
    Location codes: shelf A-03-2 is aisle A, bay 3, level 2; FL large box floor, DG dangerous goods, DC damage cage, HD compliance hold.
    """

    static let declarations: [FunctionDeclaration] = [
        FunctionDeclaration(name: "confirm_put_away", description: "Confirm the current parcel is put away at its assigned location and save the receipt.", parameters: [:]),
        FunctionDeclaration(name: "mark_damaged", description: "Mark the current parcel as major damage; it then goes to the damage cage unless it is on compliance hold.",
                            parameters: ["note": .string(description: "What the damage looks like, in the worker's words")], optionalParameters: ["note"]),
        FunctionDeclaration(name: "next_parcel", description: "Finish with the current parcel and get ready to scan the next label.", parameters: [:]),
        FunctionDeclaration(name: "print_receiving_label", description: "Print the 4x6 receiving label (suite, location, barcode) for the current parcel.", parameters: [:]),
        FunctionDeclaration(name: "print_contents_label", description: "Print the 4x6 customs contents label for the current parcel.", parameters: [:]),
        FunctionDeclaration(name: "current_parcel", description: "The parcel being received now: suite, customer short name, condition, goods, assigned location and open checks.", parameters: [:]),
        FunctionDeclaration(name: "find_parcels", description: "Search parcels in stock by suite, customer name or goods.",
                            parameters: ["query": .string(description: "Suite like VBX-61750, a customer name, or goods like shoes")]),
        FunctionDeclaration(name: "warehouse_summary", description: "Parcels in stock per zone and parcels received today.", parameters: [:]),
    ]
}
