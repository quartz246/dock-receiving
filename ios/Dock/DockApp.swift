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
    When the worker asks to inspect or check the box, parcel or package, call inspect_box. Then say, in at most two sentences and in this order:
    the condition, the contents and the HS code read digit by digit in groups (use hs_spoken, for example "H S 8 5 1 7 point 6 2"), and where it goes.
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
// pkg3: Flipper Zero unboxed (lithium battery in equipment), the same photo as the web demo (app/public/data/pkg3.jpg),
// downscaled to 1024 px. Embedded in source because new bundle resources would need a project-file change.

enum DemoPhotos {
    static let pkg3: Data = Data(base64Encoded: """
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
FIOeaUdKQe9Axcj8qTvngmg80h65oELjNNIOBjNOzSg+woAXYFA+bJ+lNOMmlJ5pPrQIQc80vTigdO9IeQaBinFJml4H9KDgCgBOepoz9cUZpTzQAn1oXr7U
g60oPt+NACH2FFO6U0nI6UCYh9qQDnmnd6TPNAGjSDpRRUljm6CkPSiigBP8KO/4UUUwHdhR/wAs2oooEN7ig9fyoopDGt94fShun40UUAKeg+tNXvRRTAU9
aYelFFACih+lFFADT1H1oPUUUUAM709ep+lFFACpR3oooAdSv96iigA9KcO1FFACH7v40i9DRRQMcO1IOlFFADW6U0d6KKBocn3hSD+lFFAhw/hoPQ0UUAN7
Ckbqv0oooAB0NHeiigBB1NOH3DRRQAh60HoKKKAGjqaG6iiigBP8aB1oooAVqWiigBDTO1FFAxy9BSGiimIOxpaKKAFXpS+tFFACL3pWoooAQ9qP4qKKAQg6
mnelFFAMTvSDpRRSAdTfWiigQ7+MUL9+iigAb7opO9FFAw7mloooAQdacehoooAUd6TuKKKABuv40g+6PxoooAQfe/CkHSiigApe1FFAhvc0vpRRQAdhSjpR
RQAjUN1NFFACHpQKKKAChvuiiimIE/1ZooooAaeppT92iigTG9qRuooopMBx60poooGIelAoopoQrdBSDr+FFFAhOzUDoKKKBid6aaKKAFHWlTqfxoopAO7n
61H3oopgPb7v41G3aiigB1Ifu/jRRQAv8IooooAb2FOTqKKKAHdjTB0/CiigQrdPxpveiigD/9k=
""", options: .ignoreUnknownCharacters) ?? Data()
}
