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

/// Dock's voice is Gemini (voice Charon), never the stock iOS voice unless everything else fails:
///  - fixed announcements play from a phrase bank of pre-rendered Gemini clips, cached on the phone (instant, offline);
///  - codes ("FL-07", "VBX-86008") are spoken by chaining letter / digit clips;
///  - free text (Ask Dock answers, errors) is spoken by a short Gemini Live session in the same voice;
///  - AVSpeechSynthesizer only when the clips are missing, or Live is offline / slower than 4 s.
/// Customer names are never spoken: the suite identifies the customer on a loud, public dock.
@MainActor
@Observable
final class Speaker {
    static let shared = Speaker()
    nonisolated static let bankURL = "https://firebase.viaboxwarehouse.com/voice/"
    static let voiceName = "Charon"
    static let rate = 24_000.0

    var on: Bool { didSet { UserDefaults.standard.set(on, forKey: "dock.voice.on"); if !on { stop() } } }
    private(set) var last = ""
    private(set) var clipCount = 0
    /// Set while a Gemini Live conversation runs: Dock talks through that session, and this engine lets go of the audio hardware.
    @ObservationIgnored var muted = false { didSet { if muted { stop(); releaseEngine() } } }

    @ObservationIgnored private var lastIds: [String]?
    @ObservationIgnored private let synth = AVSpeechSynthesizer()
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var player: AVAudioPlayerNode?
    @ObservationIgnored private var stream: PCMStream?
    @ObservationIgnored private var cache: [String: AVAudioPCMBuffer] = [:]
    @ObservationIgnored private var gen = 0
    @ObservationIgnored private var ttsSession: LiveSession?
    @ObservationIgnored private var ttsGotAudio = false
    @ObservationIgnored private var ttsDone = false
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!

    init() { on = UserDefaults.standard.object(forKey: "dock.voice.on") as? Bool ?? true }

    nonisolated static var dir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("voice", isDirectory: true)
    }

    /// "FL-07" -> c_F c_L _pause c_0 c_7 (same as codeClips in app/src/voice.js).
    static func code(_ s: String) -> [String] {
        s.uppercased().flatMap { ch -> [String] in
            if ch.isASCII && (ch.isLetter || ch.isNumber) { return ["c_\(ch)"] }
            return ch == "-" ? ["_pause"] : []
        }
    }

    /// "VBX-61750" -> "V B X, 6 1 7 5 0": the text fallback spells codes too.
    static func spell(_ s: String) -> String {
        s.uppercased().split(separator: "-").map { $0.map(String.init).joined(separator: " ") }.joined(separator: ", ")
    }

    // MARK: phrase bank

    /// Once per launch: download the clips this phone does not have yet. They then play offline.
    func prefetch() async {
        let t0 = Date()
        let r = await Self.download()
        clipCount = r.have
        log.notice("[Dock] voice bank \(r.have)/\(r.total) clips, downloaded \(r.new) in \(Engine.ms(since: t0)) ms\(r.error.map { " error=" + $0 } ?? "", privacy: .public)")
    }

    nonisolated private static func download() async -> (have: Int, total: Int, new: Int, error: String?) {
        let fm = FileManager.default
        let dir = Self.dir
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let indexFile = dir.appendingPathComponent("index.json")
        var ids: [String] = []
        var err: String?
        if let url = URL(string: bankURL + "index.json") {
            do {
                let (d, resp) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 10))
                if (resp as? HTTPURLResponse)?.statusCode == 200, let j = try JSONSerialization.jsonObject(with: d) as? [String: Any] {
                    ids = Array(j.keys); try? d.write(to: indexFile)
                } else { err = "index http \((resp as? HTTPURLResponse)?.statusCode ?? 0)" }
            } catch { err = "index \(error.localizedDescription)" }
        }
        if ids.isEmpty, let d = try? Data(contentsOf: indexFile), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { ids = Array(j.keys) }
        let missing = ids.filter { !fm.fileExists(atPath: dir.appendingPathComponent("\($0).wav").path) }
        let fetched = await withTaskGroup(of: Bool.self) { g in
            for id in missing {
                g.addTask {
                    guard let url = URL(string: bankURL + "\(id).wav"),
                          let (d, resp) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 15)),
                          (resp as? HTTPURLResponse)?.statusCode == 200, d.count > 44, d.prefix(4) == Data("RIFF".utf8) else { return false }
                    return (try? d.write(to: dir.appendingPathComponent("\(id).wav"), options: .atomic)) != nil
                }
            }
            var n = 0
            for await ok in g where ok { n += 1 }
            return n
        }
        let have = ids.filter { fm.fileExists(atPath: dir.appendingPathComponent("\($0).wav").path) }.count
        if fetched < missing.count && err == nil { err = "\(missing.count - fetched) clips failed" }
        return (have, ids.count, fetched, err)
    }

    private func clip(_ id: String) -> AVAudioPCMBuffer? {
        if let b = cache[id] { return b }
        guard let d = try? Data(contentsOf: Self.dir.appendingPathComponent("\(id).wav")), let b = Self.wav(d) else { return nil }
        cache[id] = b
        return b
    }

    /// 16-bit mono WAV at 24 kHz -> Float32 buffer. Walks the RIFF chunks to find "data".
    static func wav(_ d: Data) -> AVAudioPCMBuffer? {
        let b = [UInt8](d)
        guard b.count > 44, b[0] == 0x52, b[1] == 0x49 else { return nil }
        func u32(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24 }
        func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        var i = 12, rate = 0, ch = 0, bits = 0
        while i + 8 <= b.count {
            let tag = String(bytes: b[i..<i + 4], encoding: .ascii) ?? "", size = u32(i + 4)
            if tag == "fmt " { ch = u16(i + 10); rate = u32(i + 12); bits = u16(i + 22) }
            if tag == "data" {
                guard ch == 1, bits == 16, Double(rate) == Self.rate else { return nil }
                return pcm(Data(b[(i + 8)..<min(b.count, i + 8 + size)]))
            }
            i += 8 + size + (size & 1)
        }
        return nil
    }

    /// Little-endian Int16 PCM at 24 kHz -> Float32 buffer for the player.
    static func pcm(_ data: Data) -> AVAudioPCMBuffer? {
        let n = data.count / 2
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return nil }
        buf.frameLength = AVAudioFrameCount(n)
        let dst = buf.floatChannelData![0]
        data.withUnsafeBytes { raw in
            for k in 0..<n { dst[k] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: k * 2, as: Int16.self))) / 32768 }
        }
        return buf
    }

    static func silence(_ seconds: Double) -> AVAudioPCMBuffer? {
        let n = AVAudioFrameCount(rate * seconds)
        guard let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n) else { return nil }
        b.frameLength = n   // zero-filled
        return b
    }

    // MARK: playback

    /// True while Talk to Dock or push-to-talk owns the microphone and the session.
    private var recordingPathActive: Bool { Live.shared.active || Live.shared.connecting || Listener.shared.listening }

    private func ensurePlayer() -> AVAudioPlayerNode? {
        guard !recordingPathActive else { return nil }
        let s = AVAudioSession.sharedInstance()
        // Never switch the category while a recording path owns the session.
        if s.category != .playAndRecord { try? s.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers]) }
        try? s.setActive(true)
        if let engine, let player, engine.isRunning { return player }
        releaseEngine()
        let e = AVAudioEngine(), p = AVAudioPlayerNode()
        e.attach(p)
        e.connect(p, to: e.mainMixerNode, format: Self.format)
        do { try e.start() } catch {
            log.error("[Dock] voice engine start failed: \(String(reflecting: error), privacy: .public)")
            return nil
        }
        engine = e; player = p
        stream = PCMStream(player: p, format: Self.format, label: "voice tts")
        return p
    }

    private func releaseEngine() {
        stream?.reset()
        player?.stop(); engine?.stop()
        player = nil; engine = nil; stream = nil
    }

    func stop() {
        gen += 1
        stream?.reset()
        player?.stop()
        synth.stopSpeaking(at: .immediate)
        if let s = ttsSession { ttsSession = nil; Task { await s.close() } }
    }

    /// Phrase-bank line: clips back to back, 60 ms apart, 120 ms for "_pause". Free-text voice if any clip is missing.
    func announce(_ ids: [String], text: String) {
        last = text; lastIds = ids
        guard on, !muted else { return }
        var seq: [AVAudioPCMBuffer] = []
        for (k, id) in ids.enumerated() {
            if id == "_pause" { if let p = Self.silence(0.12) { seq.append(p) }; continue }
            guard let b = clip(id) else {
                log.notice("[Dock] voice clip \(id, privacy: .public) missing, speaking text")
                speak(text)
                return
            }
            seq.append(b)
            if k < ids.count - 1, ids[k + 1] != "_pause", let g = Self.silence(0.06) { seq.append(g) }
        }
        stop()
        guard let p = ensurePlayer() else { synthSay(text); return }
        for b in seq { p.scheduleBuffer(b, completionHandler: nil) }
        p.play()
    }

    /// Free text in Dock's Gemini voice.
    func say(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        last = t; lastIds = nil
        guard on, !muted else { return }
        speak(t)
    }

    func repeatLast() {
        if let ids = lastIds { announce(ids, text: last) } else if !last.isEmpty { say(last) } else { announce(["ready"], text: "Dock is ready.") }
    }

    private func speak(_ text: String) {
        stop()
        guard Cloud.enabled else { synthSay(text); return }
        let g = gen
        Task { await liveSay(text, gen: g) }
    }

    /// A short Gemini Live session that reads the line aloud; audio is played as it streams in.
    private func liveSay(_ text: String, gen g: Int) async {
        let t0 = Date()
        ttsGotAudio = false; ttsDone = false
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, g == gen, !ttsGotAudio, !ttsDone else { return }
            log.error("[Dock] voice tts no audio in 4 s, system voice")
            ttsDone = true
            if let s = ttsSession { ttsSession = nil; Task { await s.close() } }
            synthSay(text)
        }
        defer { watchdog.cancel() }
        do {
            let model = Cloud.ai.liveModel(
                modelName: Live.modelName,
                generationConfig: LiveGenerationConfig(responseModalities: [.audio], speech: SpeechConfig(voiceName: Self.voiceName)),
                systemInstruction: ModelContent(role: "system", parts: "Say exactly the user's line, nothing else.")
            )
            let s = try await model.connect()
            guard g == gen, !ttsDone else { await s.close(); return }
            ttsSession = s
            log.notice("[Dock] voice tts setup \(Engine.ms(since: t0)) ms")
            await s.sendContent(text, turnComplete: true)
            for try await msg in s.responses {
                guard g == gen, !ttsDone || ttsGotAudio else { break }
                guard case .content(let c) = msg.payload else { continue }
                for part in c.modelTurn?.parts ?? [] {
                    guard let a = part as? InlineDataPart, a.mimeType.hasPrefix("audio"), !a.data.isEmpty else { continue }
                    if !ttsGotAudio {
                        if ttsDone { break }   // the system voice already took over
                        ttsGotAudio = true
                        log.notice("[Dock] voice tts first audio \(Engine.ms(since: t0)) ms")
                    }
                    guard ensurePlayer() != nil, let stream else { continue }
                    stream.append(a.data)   // jitter-buffered, scheduled off the main actor
                }
                if c.isTurnComplete { stream?.endTurn(); break }
            }
            ttsDone = true
            if ttsSession === s { ttsSession = nil }
            await s.close()
        } catch {
            log.error("[Dock] voice tts failed after \(Engine.ms(since: t0)) ms: \(String(reflecting: error), privacy: .public)")
            if g == gen && !ttsGotAudio && !ttsDone { ttsDone = true; synthSay(text) }
        }
    }

    /// Last resort: the system voice.
    private func synthSay(_ text: String) {
        guard !recordingPathActive else { return }
        let s = AVAudioSession.sharedInstance()
        if s.category != .playAndRecord { try? s.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers]) }
        try? s.setActive(true)
        synth.stopSpeaking(at: .immediate)
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "en-US")
        u.rate = AVSpeechUtteranceDefaultSpeechRate
        synth.speak(u)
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
    @ObservationIgnored private var configObserver: NSObjectProtocol?
    @ObservationIgnored private var sessionObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var restarts = 0
    private(set) var onDevice = false

    /// The build must declare both usage strings, or iOS kills the app on the permission prompt.
    static var declared: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil
            && Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil
    }

    func toggle() { listening ? finish() : start() }

    /// Stop without acting on what was heard (Talk to Dock is taking over the mic).
    func cancel() { guard listening else { return }; teardown() }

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
        Speaker.shared.muted = true   // release Dock's clip player while the mic is open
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
        restarts = 0
        if configObserver == nil {
            configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.engineConfigChanged() }
            }
        }
        if sessionObservers.isEmpty {
            let nc = NotificationCenter.default, a = AVAudioSession.sharedInstance()
            sessionObservers = [
                nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: a, queue: .main) { [weak self] note in
                    let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
                    MainActor.assumeIsolated {
                        let r = AVAudioSession.sharedInstance().currentRoute
                        log.notice("[Dock] voice route change reason=\(raw) input=\(r.inputs.first?.portName ?? "none", privacy: .public) output=\(r.outputs.first?.portName ?? "none", privacy: .public)")
                        let reason = AVAudioSession.RouteChangeReason(rawValue: raw)
                        if [.newDeviceAvailable, .oldDeviceUnavailable, .override, .routeConfigurationChange].contains(reason) { self?.engineConfigChanged() }
                    }
                },
                nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: a, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.engineConfigChanged() }
                },
                nc.addObserver(forName: AVAudioSession.interruptionNotification, object: a, queue: .main) { [weak self] note in
                    let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
                    MainActor.assumeIsolated { if AVAudioSession.InterruptionType(rawValue: raw) == .ended { self?.engineConfigChanged() } }
                },
            ]
        }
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

    /// The IO unit reconfigured and AVAudioEngine stopped itself: re-tap with the new format and start again.
    private func engineConfigChanged() {
        guard listening, let req = request else { return }
        guard restarts < Live.maxRestarts else { log.error("[Dock] voice engine keeps reconfiguring: stop"); finish(); return }
        restarts += 1
        engine.inputNode.removeTap(onBus: 0)
        Self.tap(engine.inputNode, req)
        if engine.isRunning { engine.stop() }
        engine.prepare()
        do { try engine.start(); log.notice("[Dock] voice engine restarted after config change (\(self.restarts))") }
        catch { log.error("[Dock] voice engine restart failed: \(String(reflecting: error), privacy: .public)"); finish() }
    }

    private func teardown() {
        if let o = configObserver { NotificationCenter.default.removeObserver(o); configObserver = nil }
        sessionObservers.forEach { NotificationCenter.default.removeObserver($0) }; sessionObservers = []
        silence?.cancel(); silence = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio(); request = nil
        task?.cancel(); task = nil
        listening = false
        guard !Live.shared.active && !Live.shared.connecting else { return }   // never take the session from a live conversation
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        Speaker.shared.muted = false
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
    /// DOCK_DEMO_NOIDLE=1: keep the session open through long silences (demo recording).
    static var noIdle = false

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
    @ObservationIgnored private var firstMessage = true
    @ObservationIgnored private var pendingBuffers = 0
    @ObservationIgnored private var stream: PCMStream?
    @ObservationIgnored private var turnText = ""
    @ObservationIgnored private var mic: AsyncStream<Data>.Continuation?
    @ObservationIgnored private var sendFormat: AVAudioFormat?
    @ObservationIgnored private var configObserver: NSObjectProtocol?
    @ObservationIgnored private var restarts = 0
    @ObservationIgnored private var deadTicks = 0
    @ObservationIgnored private var watchdogTried = false
    @ObservationIgnored private var configuring = false
    @ObservationIgnored private var quietUntil = Date.distantPast
    @ObservationIgnored private var startedAt = Date.distantPast
    @ObservationIgnored private var inputUID: String?
    @ObservationIgnored private var sessionActive = false
    @ObservationIgnored private var routePending = false
    @ObservationIgnored private var checkPending: Task<Void, Never>?
    @ObservationIgnored private var sessionObservers: [NSObjectProtocol] = []
    static let maxRestarts = 5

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
        // Only one audio path at a time: Dock's clip player and push-to-talk let go of the hardware first.
        if Listener.shared.listening { Listener.shared.cancel() }
        Speaker.shared.muted = true
        Task {
            guard await AVAudioApplication.requestRecordPermission() else {
                connecting = false; Speaker.shared.muted = false; error = "Microphone is off for Dock in Settings."; return
            }
            log.notice("[Dock] live mic permission ok, connecting")
            do {
                let model = Cloud.ai.liveModel(
                    modelName: Self.modelName,
                    generationConfig: LiveGenerationConfig(responseModalities: [.audio],
                                                           speech: SpeechConfig(voiceName: "Charon"),   // same voice as the phrase bank
                                                           inputAudioTranscription: AudioTranscriptionConfig(),
                                                           outputAudioTranscription: AudioTranscriptionConfig(),
                                                           // Loudspeaker echo kept triggering barge-in (device log: Dock's own "V B X" heard as the worker).
                                                           realtimeInputConfig: RealtimeInputConfig(
                                                               automaticActivityDetection: ActivityDetectionConfig(startSensitivity: .low, endSensitivity: .high,
                                                                                                                   prefixPadding: 0.2, silenceDuration: 0.7))),
                    tools: [.functionDeclarations(Self.declarations)],
                    systemInstruction: ModelContent(role: "system", parts: Self.instructions)
                )
                let s = try await model.connect()
                guard connecting else { await s.close(); return }   // worker tapped stop while connecting
                session = s
                log.notice("[Dock] live connect ok in \(Engine.ms(since: self.t0)) ms model=\(Self.modelName, privacy: .public)")
                connecting = false; active = true; firstAudio = true; firstMessage = true; lastActivity = Date()
                // Listen before sending, so nothing the server says is missed.
                if DemoRecorder.enabled { DemoRecorder.current?.close(); DemoRecorder.current = DemoRecorder() }
                tasks.append(Task { await self.receive(s) })
                try startAudio(s)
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
        checkPending?.cancel(); checkPending = nil; routePending = false; sessionActive = false
        sessionObservers.forEach { NotificationCenter.default.removeObserver($0) }; sessionObservers = []
        mic?.finish(); mic = nil
        DemoRecorder.current?.close(); DemoRecorder.current = nil
        dropEngine()
        session = nil
        active = false; connecting = false; speaking = false
        Speaker.shared.muted = false
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
    }

    /// Live failed: say so, then fall back to the on-device push-to-talk path.
    private func fallback(_ why: String) {
        error = why
        Speaker.shared.announce(["offline"], text: "Offline. Checking on this device.")
        // Let the line finish before push-to-talk takes the microphone.
        Task {
            try? await Task.sleep(for: .seconds(2.2))
            if !active && !connecting { Listener.shared.start() }
        }
    }

    static func kind(_ p: LiveServerMessage.Payload) -> String {
        switch p {
        case .content(let c):
            "content audio=\(c.modelTurn?.parts.contains { $0 is InlineDataPart } ?? false) in=\(c.inputAudioTranscription?.text != nil) out=\(c.outputAudioTranscription?.text != nil)"
        case .toolCall: "toolCall"
        case .toolCallCancellation: "toolCallCancellation"
        case .goingAwayNotice: "goingAway"
        default: "other"
        }
    }

    static func describe(_ e: Error) -> String {
        if e is LiveSessionSetupError { return "setup rejected" }
        if e is LiveSessionLostConnectionError { return "connection lost" }
        if (e as NSError).domain == NSURLErrorDomain { return "offline" }
        return "error"
    }

    // MARK: audio

    private func startAudio(_ s: LiveSession) throws {
        guard let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false),
              let sendFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)
        else { throw DockError.noModel }
        let (stream, cont) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(64))
        self.playFormat = playFormat; self.sendFormat = sendFormat; self.mic = cont
        restarts = 0; deadTicks = 0; watchdogTried = false
        try buildEngine()
        observeSession()
        // One sender keeps audio chunks in order (it survives engine rebuilds: the continuation stays the same).
        tasks.append(Task.detached {
            var first = true
            for await chunk in stream {
                await s.sendAudioRealtime(chunk)
                if first { first = false; log.notice("[Dock] live first mic chunk sent (\(chunk.count) bytes)") }
            }
            log.notice("[Dock] live mic stream ended")
        })
        // Every 2 s: is the engine running, is the mic delivering audio, how loud? (peak 32767 = full scale; speech is usually > 2000)
        // Also the watchdog: a stopped engine or 2 ticks without a single tap gets one rebuild; if that does not help, end the session.
        Self.micBytes = 0; Self.micPeak = 0; Self.micTaps = 0
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                let b = Self.micBytes, pk = Self.micPeak, t = Self.micTaps, gated = Self.gatedChunks; Self.gatedChunks = 0
                Self.micBytes = 0; Self.micPeak = 0; Self.micTaps = 0
                guard let self else { return }
                let running = self.engine?.isRunning ?? false
                log.notice("[Dock] live mic 2s: running=\(running) taps=\(t) sent=\(b / 1024) KB peak=\(pk) gated=\(gated)")
                self.watchdog(running: running, taps: t)
            }
        })
    }

    /// Voice-processing engine: player for Dock's voice, tap for the mic. Used at start and for a full rebuild.
    private func buildEngine() throws {
        guard let playFormat, let sendFormat, let mic else { throw DockError.noModel }
        configuring = true
        defer { configuring = false; quietUntil = Date().addingTimeInterval(1.0) }
        let a = AVAudioSession.sharedInstance()
        // voiceChat + voice processing = Apple's echo cancellation, so Dock's voice does not loop back into the mic.
        // Only touch the session when it differs: every setCategory / setActive posts route notifications.
        if !(a.category == .playAndRecord && a.mode == .voiceChat && a.categoryOptions.contains(.defaultToSpeaker)) {
            try a.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker])
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        // Voice processing reconfigures the IO unit: switch it on before the session goes active and before reading formats.
        try input.setVoiceProcessingEnabled(true)
        if !sessionActive { try a.setActive(true, options: .notifyOthersOnDeactivation); sessionActive = true }
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)
        try Self.tapMic(input, to: sendFormat, mic)   // resets the resampler phase
        self.engine = engine; self.player = player
        let st = PCMStream(player: player, format: playFormat, label: "live")
        st.record = DemoRecorder.enabled
        st.onSpeakingUntil = { Live.speakingUntil = $0 }
        st.onDrained = { [weak self] in Task { @MainActor in self?.speaking = false; self?.lastActivity = Date() } }
        self.stream = st
        // The IO unit reconfigures right after start (iPhone 16 Pro Max: output went to 2 ch 44.1 kHz) and AVAudioEngine
        // stops itself; this notification then brings it back (see check()).
        if let o = configObserver { NotificationCenter.default.removeObserver(o) }
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleCheck("engine config change", route: false) }
        }
        engine.prepare()
        try engine.start()
        player.play()
        startedAt = Date()
        inputUID = a.currentRoute.inputs.first?.uid
        log.notice("[Dock] live audio engine running=\(engine.isRunning) vp=\(input.isVoiceProcessingEnabled) session=\(a.category.rawValue, privacy: .public)/\(a.mode.rawValue, privacy: .public) inputAvailable=\(a.isInputAvailable) input=\(a.currentRoute.inputs.first?.portName ?? "none", privacy: .public) output=\(a.currentRoute.outputs.first?.portName ?? "none", privacy: .public)")
    }

    private func dropEngine() {
        if let o = configObserver { NotificationCenter.default.removeObserver(o); configObserver = nil }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            player?.stop()
            engine.stop()
        }
        stream?.reset()
        engine = nil; player = nil; stream = nil; speaking = false; pendingBuffers = 0
    }

    /// While a start / restart / rebuild is in flight and 1 s after it, our own notifications are noise.
    private var quiet: Bool { configuring || Date() < quietUntil }

    /// Debounced (400 ms, and past the quiet window); check() then acts only on a real problem.
    private func scheduleCheck(_ why: String, route: Bool) {
        guard active else { return }
        if route { routePending = true }
        guard checkPending == nil else { return }
        checkPending = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(400))
            while self.quiet && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled else { return }
            self.checkPending = nil
            let route = self.routePending; self.routePending = false
            self.check(why, route: route)
        }
    }

    /// Never act because a notification arrived: only a stopped engine or a different input device gets fixed.
    private func check(_ why: String, route: Bool) {
        guard active else { return }
        let uid = AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid
        let inputChanged = route && uid != inputUID
        let running = engine?.isRunning ?? false
        if running && !inputChanged {
            log.notice("[Dock] live check after \(why, privacy: .public): engine running, input unchanged: nothing to do")
            return
        }
        if inputChanged { rebuild("input changed after \(why)") }
        else if !restartInPlace(why) { rebuild("restart failed after \(why)") }
    }

    /// Same engine, new tap + player connection with the formats the IO unit has now (the e9ca905 path).
    private func restartInPlace(_ why: String) -> Bool {
        guard active, let engine, let player, let playFormat, let sendFormat, let mic else { return false }
        guard restarts < Self.maxRestarts else {
            log.error("[Dock] live mic restart budget used (\(self.restarts)) after \(why, privacy: .public)")
            micDied()
            return true
        }
        restarts += 1
        configuring = true
        defer { configuring = false; quietUntil = Date().addingTimeInterval(1.0) }
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        do {
            try Self.tapMic(input, to: sendFormat, mic)
            engine.disconnectNodeOutput(player)
            engine.connect(player, to: engine.mainMixerNode, format: playFormat)
            engine.prepare()
            try engine.start()
            player.play()
            log.notice("[Dock] live engine restarted (\(self.restarts)) after \(why, privacy: .public) running=\(engine.isRunning) out=\(engine.outputNode.outputFormat(forBus: 0).sampleRate, privacy: .public) Hz")
            return engine.isRunning
        } catch {
            log.error("[Dock] live engine restart failed after \(why, privacy: .public): \(String(reflecting: error), privacy: .public)")
            return false
        }
    }

    /// Fresh engine on the current route. The budget resets whenever the mic is seen delivering audio again.
    private func rebuild(_ why: String) {
        guard active else { return }
        guard restarts < Self.maxRestarts else {
            log.error("[Dock] live mic rebuild budget used (\(self.restarts)) after \(why, privacy: .public)")
            micDied()
            return
        }
        restarts += 1
        dropEngine()
        do {
            try buildEngine()
            log.notice("[Dock] live engine rebuilt (\(self.restarts)) after \(why, privacy: .public) running=\(self.engine?.isRunning ?? false)")
        } catch {
            log.error("[Dock] live engine rebuild failed after \(why, privacy: .public): \(String(reflecting: error), privacy: .public)")
            micDied()
        }
    }

    /// The main dead-mic detector: 2 ticks (4 s) not running or without a tap -> fix once; still dead -> end the session.
    private func watchdog(running: Bool, taps: Int) {
        guard active else { return }
        if running && taps > 0 { deadTicks = 0; watchdogTried = false; restarts = 0; return }
        guard Date().timeIntervalSince(startedAt) > 1.5, !quiet else { return }   // VPIO reconfigures right after start
        deadTicks += 1
        guard deadTicks >= 2 else { return }
        if watchdogTried {
            log.error("[Dock] live mic still dead after a fix (running=\(running) taps=\(taps))")
            micDied()
        } else {
            watchdogTried = true; deadTicks = 0
            let why = running ? "no mic taps for 4 s" : "engine stopped for 4 s"
            if running || !restartInPlace(why) { rebuild(why) }
        }
    }

    /// Never show "Listening" over a dead mic: end the session, visibly and out loud.
    private func micDied() {
        let msg = "Microphone stopped. Tap to talk again."
        stop(reason: msg)
        error = msg
        Speaker.shared.say(msg)
    }

    /// Route changes (USB capture, headphones, Bluetooth), media-services resets and interruptions all rebuild the engine.
    private func observeSession() {
        let nc = NotificationCenter.default
        let a = AVAudioSession.sharedInstance()
        sessionObservers.forEach { nc.removeObserver($0) }
        sessionObservers = [
            nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: a, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
                MainActor.assumeIsolated { self?.routeChanged(raw) }
            },
            nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: a, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    log.error("[Dock] live media services were reset")
                    self?.restarts = 0
                    self?.sessionActive = false
                    self?.scheduleCheck("media services reset", route: true)
                }
            },
            nc.addObserver(forName: AVAudioSession.interruptionNotification, object: a, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
                MainActor.assumeIsolated {
                    let ended = AVAudioSession.InterruptionType(rawValue: raw) == .ended
                    log.notice("[Dock] live audio interruption \(ended ? "ended" : "began", privacy: .public)")
                    if ended { self?.scheduleCheck("interruption ended", route: false) }
                }
            },
        ]
    }

    private func routeChanged(_ raw: UInt) {
        let a = AVAudioSession.sharedInstance()
        let reason = AVAudioSession.RouteChangeReason(rawValue: raw) ?? .unknown
        let name: String
        switch reason {
        case .newDeviceAvailable: name = "newDeviceAvailable"
        case .oldDeviceUnavailable: name = "oldDeviceUnavailable"
        case .override: name = "override"
        case .routeConfigurationChange: name = "routeConfigurationChange"
        case .categoryChange: name = "categoryChange"
        case .wakeFromSleep: name = "wakeFromSleep"
        case .noSuitableRouteForCategory: name = "noSuitableRouteForCategory"
        default: name = "other(\(raw))"
        }
        log.notice("[Dock] live route change reason=\(name, privacy: .public) input=\(a.currentRoute.inputs.first?.portName ?? "none", privacy: .public) output=\(a.currentRoute.outputs.first?.portName ?? "none", privacy: .public) running=\(self.engine?.isRunning ?? false)")
        guard active else { return }
        // categoryChange / routeConfigurationChange come from our own setCategory, setActive and voice processing: ignore.
        let relevant: [AVAudioSession.RouteChangeReason] = [.oldDeviceUnavailable, .newDeviceAvailable, .override, .wakeFromSleep, .noSuitableRouteForCategory]
        guard relevant.contains(reason), !quiet else { return }
        scheduleCheck("route \(name)", route: true)
    }

    /// Mic diagnostics (audio thread writes, a logger task reads; approximate counters are fine for logs).
    nonisolated(unsafe) static var micBytes = 0
    nonisolated(unsafe) static var micPeak: Int16 = 0
    nonisolated(unsafe) static var micTaps = 0

    /// Half-duplex echo gate: until this time (CFAbsoluteTime) Dock is speaking through the loudspeaker, so the mic sends
    /// silence instead of Dock's own voice. Set by play(), cleared when playback stops or the server reports an interruption.
    nonisolated(unsafe) static var speakingUntil: CFAbsoluteTime = 0
    nonisolated(unsafe) static var gatedChunks = 0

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
            if CFAbsoluteTimeGetCurrent() < speakingUntil + 0.4 {   // Dock is talking (+ room tail): send silence, keep timing
                for k in outS.indices { outS[k] = 0 }
                pk = 0; gatedChunks += 1
            }
            if pk > micPeak { micPeak = pk }
            micBytes += outS.count * 2
            let chunk = outS.withUnsafeBufferPointer { Data(buffer: $0) }
            DemoRecorder.current?.mic(chunk)
            cont.yield(chunk)
        }
    }

    /// Model audio arrives as 24 kHz Int16 PCM; the player wants Float32.
    /// Model audio (24 kHz Int16 PCM) goes to the jitter buffer; conversion and scheduling happen on its own queue.
    private func play(_ data: Data, mimeType: String) {
        guard let stream else { log.error("[Dock] live play skipped: no player"); return }
        if !(engine?.isRunning ?? false) { log.error("[Dock] live play while engine stopped") }
        if firstAudio {
            firstAudio = false
            log.notice("[Dock] live first audio in \(Engine.ms(since: self.t0)) ms mime=\(mimeType, privacy: .public)")
        }
        speaking = true
        stream.append(data)
    }

    private func stopPlayback() {
        stream?.reset()
        speaking = false
        Self.speakingUntil = 0
    }

    // MARK: messages

    private func receive(_ s: LiveSession) async {
        do {
            log.notice("[Dock] live receive loop started")
            for try await msg in s.responses {
                guard !Task.isCancelled else { return }
                if firstMessage {
                    firstMessage = false
                    log.notice("[Dock] live first server message in \(Engine.ms(since: self.t0)) ms: \(Self.kind(msg.payload), privacy: .public)")
                }
                switch msg.payload {
                case .content(let c):
                    let audioBytes = (c.modelTurn?.parts ?? []).compactMap { ($0 as? InlineDataPart)?.data.count }.reduce(0, +)
                    if audioBytes > 0 || c.isTurnComplete || c.wasInterrupted || c.outputAudioTranscription?.text != nil {
                        log.notice("[Dock] live msg audio=\(audioBytes)B said=\(c.outputAudioTranscription?.text ?? "", privacy: .public) turnComplete=\(c.isTurnComplete) interrupted=\(c.wasInterrupted)")
                    }
                    if c.wasInterrupted { stopPlayback(); log.notice("[Dock] live interrupted by worker") }
                    defer { if c.isTurnComplete { stream?.endTurn(text: turnText); turnText = "" } }
                    if let t = c.inputAudioTranscription?.text, !t.isEmpty { append(.worker, t); lastActivity = Date(); log.notice("[Dock] live heard: \(t, privacy: .public)") }
                    if let t = c.outputAudioTranscription?.text, !t.isEmpty { append(.dock, t); turnText += t }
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
                        let r = await dock?.runToolAsync(fc.name, args) ?? ToolResult(response: ["ok": false, "error": "no receiving state"], chip: "\(fc.name) unavailable", ok: false)
                        log.notice("[Dock] live tool \(fc.name, privacy: .public) ok=\(r.ok) in \(Engine.ms(since: t)) ms")
                        lines.append(LiveLine(role: r.ok ? .action : .failed, text: r.chip))
                        out.append(FunctionResponsePart(name: fc.name, response: Self.json(r.response), functionId: fc.functionId))
                    }
                    if !out.isEmpty { await s.sendFunctionResponses(out); log.notice("[Dock] live tool responses sent n=\(out.count)") }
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
            if !Self.noIdle && active && !speaking && Date().timeIntervalSince(lastActivity) > Self.silenceLimit {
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
    Never say a customer's name. Refer to customers by suite, spoken letter by letter (V B X, 7 0 3 6 1).
    Use the tools for every action and every lookup; never guess what is in the warehouse or what happened.
    After an action, confirm in a few words what you did. If a tool says it cannot do something, say why in one sentence.
    Location codes: shelf A-03-2 is aisle A, bay 3, level 2; FL large box floor, DG dangerous goods, DC damage cage, HD compliance hold.
    When asked for the next shipment, call next_shipment and say the suite letter by letter, where it is going (destination_name), the number of parcels, then every pick stop in order, for example: "Next shipment is for suite V B X 7 0 1 1 4, going to the United Kingdom, two parcels. Pick A 0 3 2, then F L 0 7."
    When the worker says the shipment is picked or ready to pack, call mark_shipment_picked.
    When the worker asks to scan or read the label (the box label, the parcel label), call scan_label, then say what it found.
    When the worker asks to inspect or check the box, parcel or package, call inspect_box and speak its `say` field as given.
    Never contradict the condition it reports: if ok is false (for example no box in the photo), say only the `say` sentence and do not put anything away.
    Tool results that carry a `say` field: speak that sentence.
    Do not offer to print labels; print only when the worker asks.
    Never read out the 10-digit HTS code; it stays on the screen. Say countries by their full name ("India", "United Kingdom"), never as a code.
    When the worker asks how to pack it, call packing_plan and say the summary in one sentence.
    Never say the word "sample"; it is just the label and the box in front of the worker.
    When the worker asks where this box or parcel goes, call current_parcel and say the zone and the location code.
    When the worker says to put it away, call confirm_put_away.
    You can show things on the warehouse map with show_on_map. When the worker asks to see, show or find something on the map, or where to pick, call it, then say the locations in order. Never say you cannot show the map.
    """

    static let declarations: [FunctionDeclaration] = [
        FunctionDeclaration(name: "scan_label", description: "Scan the shipping label on the box in front of the worker: reads it on the phone and matches the customer suite.", parameters: [:]),
        FunctionDeclaration(name: "inspect_box", description: "Inspect the box in front of the worker from its photo: condition, goods, customs and where it goes.", parameters: [:]),
        FunctionDeclaration(name: "confirm_put_away", description: "Confirm the current parcel is put away at its assigned location and save the receipt.", parameters: [:]),
        FunctionDeclaration(name: "mark_damaged", description: "Mark the current parcel as major damage; it then goes to the damage cage unless it is on compliance hold.",
                            parameters: ["note": .string(description: "What the damage looks like, in the worker's words")], optionalParameters: ["note"]),
        FunctionDeclaration(name: "next_parcel", description: "Finish with the current parcel and get ready to scan the next label.", parameters: [:]),
        FunctionDeclaration(name: "print_receiving_label", description: "Print the 4x6 receiving label (suite, location, barcode) for the current parcel.", parameters: [:]),
        FunctionDeclaration(name: "print_contents_label", description: "Print the 4x6 customs contents label for the current parcel.", parameters: [:]),
        FunctionDeclaration(name: "current_parcel", description: "The parcel being received now: suite, customer short name, condition, goods, assigned location and open checks.", parameters: [:]),
        FunctionDeclaration(name: "find_parcels", description: "Search parcels in stock by suite, customer name or goods.",
                            parameters: ["query": .string(description: "Suite like VBX-61750, a customer name, or goods like shoes")]),
        FunctionDeclaration(name: "next_shipment", description: "The next customer to ship (oldest waiting first) with the pick stops in walking order; also opens the Ship screen.", parameters: [:]),
        FunctionDeclaration(name: "mark_shipment_picked", description: "Mark every parcel of the next shipment as picked and shipped, ready to pack.", parameters: [:]),
        FunctionDeclaration(name: "packing_plan", description: "How to pack the current box for the international leg: box type, void fill, fragile handling, battery marks, carrier notes and a one-sentence summary.", parameters: [:]),
        FunctionDeclaration(name: "show_on_map", description: "Highlight locations on the warehouse map on the worker's screen. Empty query or 'pick' shows the next shipment's pick stops; otherwise a suite, customer name, location code, zone (shelf, floor, dangerous goods, cage, hold) or goods.",
                            parameters: ["query": .string(description: "What to show: empty or 'pick' for the next shipment, or a suite like VBX-26952, a name, a code like FL-07, a zone, or goods")],
                            optionalParameters: ["query"]),
        FunctionDeclaration(name: "warehouse_summary", description: "Parcels in stock per zone and parcels received today.", parameters: [:]),
    ]
}

// MARK: - Embedded demo parcel photo
// pkg4: ceramic dinnerware being packed. "Packing Kitchenware" by forrest.wheatey, CC BY-SA 2.0
// (same file as the web demo, app/public/data/pkg4.jpg, 1024x683). Embedded in source because new bundle
// resources would need a project-file change.

enum DemoPhotos {
    static let pkg4Credit = "Packing Kitchenware by forrest.wheatey, CC BY-SA 2.0"
    static let pkg4: Data = Data(base64Encoded: """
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
xgDLANAA1QDbAOAA5QDrAPAA9gD7AQEBBwENARMBGQEfASUBKwEyATgBPgFFAUwBUgFZAWABZwFuAXUBfAGDAYsBkgGaAaEBqQGxAbkBwQHJAdEB2QHhAekB
8gH6AgMCDAIUAh0CJgIvAjgCQQJLAlQCXQJnAnECegKEAo4CmAKiAqwCtgLBAssC1QLgAusC9QMAAwsDFgMhAy0DOANDA08DWgNmA3IDfgOKA5YDogOuA7oD
xwPTA+AD7AP5BAYEEwQgBC0EOwRIBFUEYwRxBH4EjASaBKgEtgTEBNME4QTwBP4FDQUcBSsFOgVJBVgFZwV3BYYFlgWmBbUFxQXVBeUF9gYGBhYGJwY3BkgG
WQZqBnsGjAadBq8GwAbRBuMG9QcHBxkHKwc9B08HYQd0B4YHmQesB78H0gflB/gICwgfCDIIRghaCG4IggiWCKoIvgjSCOcI+wkQCSUJOglPCWQJeQmPCaQJ
ugnPCeUJ+woRCicKPQpUCmoKgQqYCq4KxQrcCvMLCwsiCzkLUQtpC4ALmAuwC8gL4Qv5DBIMKgxDDFwMdQyODKcMwAzZDPMNDQ0mDUANWg10DY4NqQ3DDd4N
+A4TDi4OSQ5kDn8Omw62DtIO7g8JDyUPQQ9eD3oPlg+zD88P7BAJECYQQxBhEH4QmxC5ENcQ9RETETERTxFtEYwRqhHJEegSBxImEkUSZBKEEqMSwxLjEwMT
IxNDE2MTgxOkE8UT5RQGFCcUSRRqFIsUrRTOFPAVEhU0FVYVeBWbFb0V4BYDFiYWSRZsFo8WshbWFvoXHRdBF2UXiReuF9IX9xgbGEAYZRiKGK8Y1Rj6GSAZ
RRlrGZEZtxndGgQaKhpRGncanhrFGuwbFBs7G2MbihuyG9ocAhwqHFIcexyjHMwc9R0eHUcdcB2ZHcMd7B4WHkAeah6UHr4e6R8THz4faR+UH78f6iAVIEEg
bCCYIMQg8CEcIUghdSGhIc4h+yInIlUigiKvIt0jCiM4I2YjlCPCI/AkHyRNJHwkqyTaJQklOCVoJZclxyX3JicmVyaHJrcm6CcYJ0kneierJ9woDSg/KHEo
oijUKQYpOClrKZ0p0CoCKjUqaCqbKs8rAis2K2krnSvRLAUsOSxuLKIs1y0MLUEtdi2rLeEuFi5MLoIuty7uLyQvWi+RL8cv/jA1MGwwpDDbMRIxSjGCMbox
8jIqMmMymzLUMw0zRjN/M7gz8TQrNGU0njTYNRM1TTWHNcI1/TY3NnI2rjbpNyQ3YDecN9c4FDhQOIw4yDkFOUI5fzm8Ofk6Njp0OrI67zstO2s7qjvoPCc8
ZTykPOM9Ij1hPaE94D4gPmA+oD7gPyE/YT+iP+JAI0BkQKZA50EpQWpBrEHuQjBCckK1QvdDOkN9Q8BEA0RHRIpEzkUSRVVFmkXeRiJGZ0arRvBHNUd7R8BI
BUhLSJFI10kdSWNJqUnwSjdKfUrESwxLU0uaS+JMKkxyTLpNAk1KTZNN3E4lTm5Ot08AT0lPk0/dUCdQcVC7UQZRUFGbUeZSMVJ8UsdTE1NfU6pT9lRCVI9U
21UoVXVVwlYPVlxWqVb3V0RXklfgWC9YfVjLWRpZaVm4WgdaVlqmWvVbRVuVW+VcNVyGXNZdJ114XcleGl5sXr1fD19hX7NgBWBXYKpg/GFPYaJh9WJJYpxi
8GNDY5dj62RAZJRk6WU9ZZJl52Y9ZpJm6Gc9Z5Nn6Wg/aJZo7GlDaZpp8WpIap9q92tPa6dr/2xXbK9tCG1gbbluEm5rbsRvHm94b9FwK3CGcOBxOnGVcfBy
S3KmcwFzXXO4dBR0cHTMdSh1hXXhdj52m3b4d1Z3s3gReG54zHkqeYl553pGeqV7BHtje8J8IXyBfOF9QX2hfgF+Yn7CfyN/hH/lgEeAqIEKgWuBzYIwgpKC
9INXg7qEHYSAhOOFR4Wrhg6GcobXhzuHn4gEiGmIzokziZmJ/opkisqLMIuWi/yMY4zKjTGNmI3/jmaOzo82j56QBpBukNaRP5GokhGSepLjk02TtpQglIqU
9JVflcmWNJaflwqXdZfgmEyYuJkkmZCZ/JpomtWbQpuvnByciZz3nWSd0p5Anq6fHZ+Ln/qgaaDYoUehtqImopajBqN2o+akVqTHpTilqaYapoum/adup+Co
UqjEqTepqaocqo+rAqt1q+msXKzQrUStuK4trqGvFq+LsACwdbDqsWCx1rJLssKzOLOutCW0nLUTtYq2AbZ5tvC3aLfguFm40blKucK6O7q1uy67p7whvJu9
Fb2Pvgq+hL7/v3q/9cBwwOzBZ8Hjwl/C28NYw9TEUcTOxUvFyMZGxsPHQce/yD3IvMk6ybnKOMq3yzbLtsw1zLXNNc21zjbOts83z7jQOdC60TzRvtI/0sHT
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
""", options: .ignoreUnknownCharacters) ?? Data()
}

// MARK: - Jitter-buffered streaming playback

/// Streamed 24 kHz Int16 PCM from Gemini Live, played without stutter:
///  - per turn, hold audio until ~300 ms is queued (or the turn completes), then schedule back to back;
///  - coalesce small network chunks into buffers of at least 100 ms;
///  - if the player is about to run dry mid-turn (< 40 ms ahead), wait for ~150 ms instead of playing fragments;
///  - everything runs on a private serial queue, never waiting on the main actor (tool calls, UI, Firestore).
final class PCMStream: @unchecked Sendable {
    private let q: DispatchQueue
    private let player: AVAudioPlayerNode
    private let format: AVAudioFormat
    private let rate: Double
    private let label: String
    // Queue-confined state.
    private var pending: [Float] = []
    private var started = false
    private var scheduledEnd: CFAbsoluteTime = 0
    private var outstanding = 0
    private var turn = 0, chunks = 0, underruns = 0, prebufferMs = 0.0, maxGapMs = 0.0
    private var firstChunk: CFAbsoluteTime = 0
    private var turnStart: CFAbsoluteTime = 0
    /// DOCK_DEMO_RECORD: the Live voice goes to Documents/demo/dock_voice.wav exactly as scheduled.
    var record = false
    /// Echo gate: when the scheduled audio really ends (plus what is still queued).
    var onSpeakingUntil: (@Sendable (CFAbsoluteTime) -> Void)?
    /// Everything scheduled has played.
    var onDrained: (@Sendable () -> Void)?

    static let prebuffer = 0.30, lowWater = 0.04, rebuffer = 0.15, minChunk = 0.10

    init(player: AVAudioPlayerNode, format: AVAudioFormat, label: String) {
        self.player = player; self.format = format; self.rate = format.sampleRate; self.label = label
        q = DispatchQueue(label: "dock.pcm.\(label)", qos: .userInteractive)
    }

    func append(_ data: Data) {
        q.async { [self] in
            let n = data.count / 2
            guard n > 0 else { return }
            if chunks == 0 { firstChunk = CFAbsoluteTimeGetCurrent() }
            chunks += 1
            pending.reserveCapacity(pending.count + n)
            data.withUnsafeBytes { raw in
                for k in 0..<n { pending.append(Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: k * 2, as: Int16.self))) / 32768) }
            }
            pump(final: false)
        }
    }

    /// The model finished its turn: flush whatever is left and log the turn.
    func endTurn(text: String = "") {
        q.async { [self] in
            guard chunks > 0 || !pending.isEmpty else { return }
            pump(final: true)
            turn += 1
            if record, turnStart > 0 { DemoRecorder.current?.turn(start: turnStart, end: scheduledEnd, underruns: underruns, text: text) }
            turnStart = 0
            log.notice("[Dock] \(self.label, privacy: .public) play turn \(self.turn): chunks=\(self.chunks), prebuffer=\(Int(self.prebufferMs)) ms, underruns=\(self.underruns), max gap=\(Int(self.maxGapMs)) ms")
            started = false; chunks = 0; underruns = 0; prebufferMs = 0; maxGapMs = 0
        }
    }

    /// Barge-in / stop: drop everything now (synchronous so a following schedule cannot be wiped).
    func reset() {
        q.sync {
            player.stop()
            pending.removeAll(); started = false; scheduledEnd = 0; outstanding = 0
            chunks = 0; underruns = 0; prebufferMs = 0; maxGapMs = 0
            onSpeakingUntil?(0)
        }
    }

    private var pendingSeconds: Double { Double(pending.count) / rate }

    private func pump(final: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        let ahead = scheduledEnd - now
        if !started {
            guard pendingSeconds >= Self.prebuffer || final else { report(now); return }
            started = true
            prebufferMs = pendingSeconds * 1000
        } else if !final {
            if ahead < Self.lowWater {
                // About to run dry: re-buffer a little instead of playing fragments.
                guard pendingSeconds >= Self.rebuffer else { report(now); return }
            } else {
                guard pendingSeconds >= Self.minChunk else { report(now); return }
            }
        }
        guard !pending.isEmpty else { report(now); return }
        if scheduledEnd > 0 && ahead < 0 {
            underruns += 1
            maxGapMs = max(maxGapMs, -ahead * 1000)
        }
        let n = pending.count
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return }
        buf.frameLength = AVAudioFrameCount(n)
        pending.withUnsafeBufferPointer { src in buf.floatChannelData![0].update(from: src.baseAddress!, count: n) }
        let at = max(scheduledEnd, now)
        if turnStart == 0 { turnStart = at }
        if record { DemoRecorder.current?.voice(pending, at: at) }
        pending.removeAll(keepingCapacity: true)
        scheduledEnd = at + Double(n) / rate
        outstanding += 1
        player.scheduleBuffer(buf) { [weak self] in
            guard let self else { return }
            self.q.async {
                self.outstanding = max(0, self.outstanding - 1)
                if self.outstanding == 0 && self.pending.isEmpty { self.onDrained?() }
            }
        }
        if !player.isPlaying { player.play() }
        report(now)
    }

    private func report(_ now: CFAbsoluteTime) {
        onSpeakingUntil?(max(scheduledEnd, now) + pendingSeconds)
    }
}

// MARK: - Demo recording (DOCK_DEMO_RECORD=1)

/// iOS screen capture cannot record voice-processing output, so Dock records its own voice for the demo video:
/// Documents/demo/dock_voice.wav (24 kHz mono 16-bit, what the speaker played, on a continuous timeline from the
/// Live session start), dock_voice.json (session start + turns) and dock_mic.wav (16 kHz mic as sent, after the echo gate).
/// Flushed every 10 s and on stop, so a crash still leaves usable files. Reachable through devicectl (app data container).
final class DemoRecorder: @unchecked Sendable {
    nonisolated(unsafe) static var current: DemoRecorder?
    static var enabled: Bool { ProcessInfo.processInfo.environment["DOCK_DEMO_RECORD"] == "1" }

    private struct Wav {
        let handle: FileHandle
        let rate: Int
        var bytes = 0
        init?(_ url: URL, rate: Int) {
            FileManager.default.createFile(atPath: url.path, contents: Wav.header(rate: rate, bytes: 0))
            guard let h = try? FileHandle(forWritingTo: url) else { return nil }
            _ = try? h.seekToEnd()
            handle = h; self.rate = rate
        }
        static func header(rate: Int, bytes: Int) -> Data {
            var d = Data()
            func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
            func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
            d.append(Data("RIFF".utf8)); u32(36 + bytes); d.append(Data("WAVEfmt ".utf8))
            u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
            d.append(Data("data".utf8)); u32(bytes)
            return d
        }
        mutating func write(_ d: Data) { try? handle.write(contentsOf: d); bytes += d.count }
        func patch() {
            guard let end = try? handle.offset() else { return }
            try? handle.seek(toOffset: 0); try? handle.write(contentsOf: Wav.header(rate: rate, bytes: bytes)); try? handle.seek(toOffset: end)
            try? handle.synchronize()
        }
    }

    private let q = DispatchQueue(label: "dock.record")
    private let start = CFAbsoluteTimeGetCurrent()
    private let startEpochMs = Date().timeIntervalSince1970 * 1000
    private let dir: URL
    private var voiceWav: Wav
    private var micWav: Wav?
    private var voiceFrames = 0
    private var turns: [[String: Any]] = []
    private var timer: DispatchSourceTimer?
    private var closed = false

    init?() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        dir = docs.appendingPathComponent("demo", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for f in ["dock_voice.wav", "dock_voice.json", "dock_mic.wav"] { try? FileManager.default.removeItem(at: dir.appendingPathComponent(f)) }
        guard let v = Wav(dir.appendingPathComponent("dock_voice.wav"), rate: 24_000) else { return nil }
        voiceWav = v
        micWav = Wav(dir.appendingPathComponent("dock_mic.wav"), rate: 16_000)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 10, repeating: 10)
        t.setEventHandler { [weak self] in self?.flushNow() }
        t.resume()
        timer = t
        log.notice("[Dock] demo record → \(self.dir.path, privacy: .public) (start)")
    }

    /// Played samples at the host time they were scheduled to start; gaps become silence.
    func voice(_ samples: [Float], at host: CFAbsoluteTime) {
        q.async { [self] in
            guard !closed else { return }
            let target = Int(((host - start) * 24_000).rounded())
            if target > voiceFrames {
                let gap = target - voiceFrames
                voiceWav.write(Data(count: gap * 2)); voiceFrames += gap
            }
            var out = [Int16](repeating: 0, count: samples.count)
            for k in 0..<samples.count { out[k] = Int16(max(-1, min(1, samples[k])) * 32767) }
            voiceWav.write(out.withUnsafeBufferPointer { Data(buffer: $0) })
            voiceFrames += samples.count
        }
    }

    func mic(_ d: Data) { q.async { [self] in if !closed { micWav?.write(d) } } }

    func turn(start s: CFAbsoluteTime, end e: CFAbsoluteTime, underruns: Int, text: String) {
        q.async { [self] in
            turns.append(["start_s": ((s - start) * 1000).rounded() / 1000, "end_s": ((e - start) * 1000).rounded() / 1000,
                          "text": text.trimmingCharacters(in: .whitespaces), "underruns": underruns])
        }
    }

    private func flushNow() {
        guard !closed else { return }
        voiceWav.patch(); micWav?.patch()
        let j: [String: Any] = ["session_start_epoch": Int(startEpochMs), "sample_rate": 24_000, "seconds": Double(voiceFrames) / 24_000, "turns": turns]
        if let d = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: dir.appendingPathComponent("dock_voice.json"), options: .atomic)
        }
    }

    func close() {
        q.sync {
            guard !closed else { return }
            flushNow()
            closed = true
            timer?.cancel(); timer = nil
            try? voiceWav.handle.close(); try? micWav?.handle.close()
            log.notice("[Dock] demo record → \(self.dir.path, privacy: .public)/dock_voice.wav, \(Int(Double(self.voiceFrames) / 24_000)) s, \(self.turns.count) turns")
        }
    }
}
