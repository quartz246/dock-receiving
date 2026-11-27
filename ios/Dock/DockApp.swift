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
        return p
    }

    private func releaseEngine() {
        player?.stop(); engine?.stop()
        player = nil; engine = nil
    }

    func stop() {
        gen += 1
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
                    guard let a = part as? InlineDataPart, a.mimeType.hasPrefix("audio"), let b = Self.pcm(a.data) else { continue }
                    if !ttsGotAudio {
                        if ttsDone { break }   // the system voice already took over
                        ttsGotAudio = true
                        log.notice("[Dock] voice tts first audio \(Engine.ms(since: t0)) ms")
                    }
                    guard let p = ensurePlayer() else { continue }
                    p.scheduleBuffer(b, completionHandler: nil)
                    if !p.isPlaying { p.play() }
                }
                if c.isTurnComplete { break }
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
        engine = nil; player = nil; speaking = false; pendingBuffers = 0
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
            cont.yield(outS.withUnsafeBufferPointer { Data(buffer: $0) })
        }
    }

    /// Model audio arrives as 24 kHz Int16 PCM; the player wants Float32.
    private func play(_ data: Data, mimeType: String) {
        guard let player, let playFormat else { log.error("[Dock] live play skipped: no player"); return }
        if !(engine?.isRunning ?? false) { log.error("[Dock] live play while engine stopped") }
        let n = data.count / 2
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(n)) else { return }
        buf.frameLength = AVAudioFrameCount(n)
        let dst = buf.floatChannelData![0]
        data.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for i in 0..<n { dst[i] = Float(Int16(littleEndian: src[i])) / 32768 }
        }
        let now = CFAbsoluteTimeGetCurrent()
        Self.speakingUntil = max(Self.speakingUntil, now) + Double(n) / playFormat.sampleRate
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
        Self.speakingUntil = 0
        player?.play()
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
    When asked for the next shipment, call next_shipment and read the suite, the number of parcels, then every pick stop in order ("pick A 0 3 2, then F L 0 7").
    When the worker says the shipment is picked or ready to pack, call mark_shipment_picked.
    When the worker asks to scan or read the label (the box label, the parcel label), call scan_label, then say what it found.
    When the worker asks to inspect or check the box, parcel or package, call inspect_box, then say what it found.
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
        FunctionDeclaration(name: "show_on_map", description: "Highlight locations on the warehouse map on the worker's screen. Empty query or 'pick' shows the next shipment's pick stops; otherwise a suite, customer name, location code, zone (shelf, floor, dangerous goods, cage, hold) or goods.",
                            parameters: ["query": .string(description: "What to show: empty or 'pick' for the next shipment, or a suite like VBX-26952, a name, a code like FL-07, a zone, or goods")],
                            optionalParameters: ["query"]),
        FunctionDeclaration(name: "warehouse_summary", description: "Parcels in stock per zone and parcels received today.", parameters: [:]),
    ]
}
