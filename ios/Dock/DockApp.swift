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

    /// Owner (Nov 27): no talking agents. Dock never speaks; answers and prompts are shown as text only.
    static let silent = true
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

    /// Clips back to back as 24 kHz Int16 PCM (60 ms gaps, 120 ms for "_pause"), for the Live output path. Nil if any clip is missing.
    func clipPCM(_ ids: [String]) -> Data? {
        var out = Data()
        for (k, id) in ids.enumerated() {
            if id == "_pause" { out += Data(count: Int(Self.rate * 0.12) * 2); continue }
            guard let b = clip(id), let f = b.floatChannelData?[0] else { return nil }
            var s = [Int16](repeating: 0, count: Int(b.frameLength))
            for i in 0..<s.count { s[i] = Int16(max(-1, min(1, f[i])) * 32767) }
            out += s.withUnsafeBufferPointer { Data(buffer: $0) }
            if k < ids.count - 1, ids[k + 1] != "_pause" { out += Data(count: Int(Self.rate * 0.06) * 2) }
        }
        return out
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
        guard on, !muted, !Self.silent else { return }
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
        guard on, !muted, !Self.silent else { return }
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
    @ObservationIgnored private var hsAfterReply: String?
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
                FirebaseEvents.shared.add("Gemini Live · Firebase AI Logic · connected \(Engine.ms(since: self.t0)) ms", icon: "waveform")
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
        replyWatch?.cancel(); replyWatch = nil; toolSentAt = nil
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

    /// "H S code" + 4 digits + pause + 2 digits from the phrase bank, appended to the reply's audio: it plays right after
    /// the reply through the same jitter buffer, so the echo gate covers it and "play done" comes after it.
    private func appendHS(_ hs: String) {
        let d = hs.filter(\.isNumber)
        guard d.count == 6, let stream else { return }
        let ids = ["hs"] + d.prefix(4).map { "c_\($0)" } + ["_pause"] + d.suffix(2).map { "c_\($0)" }
        guard let pcm = Speaker.shared.clipPCM(ids) else { log.notice("[Dock] hs clips missing, not announced"); return }
        stream.append(Data(count: Int(0.3 * 24_000) * 2) + pcm)   // 300 ms after the reply
        lines.append(LiveLine(role: .dock, text: "HS \(hs)"))
        log.notice("[Dock] hs announced \(hs, privacy: .public) via clips")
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
                    if let sent = toolSentAt, audioBytes > 0 || c.outputAudioTranscription?.text != nil {
                        toolSentAt = nil
                        log.notice("[Dock] live reply after tool response: first output in \(Engine.ms(since: sent)) ms")
                    }
                    defer {
                        if c.isTurnComplete {
                            if let hs = hsAfterReply { hsAfterReply = nil; appendHS(hs) }
                            stream?.endTurn(text: turnText); turnText = ""
                        }
                    }
                    if let t = c.inputAudioTranscription?.text, !t.isEmpty { append(.worker, t); lastActivity = Date(); log.notice("[Dock] live heard: \(t, privacy: .public)") }
                    if let t = c.outputAudioTranscription?.text, !t.isEmpty { append(.dock, t); turnText += t }
                    for part in c.modelTurn?.parts ?? [] {
                        if let a = part as? InlineDataPart, a.mimeType.hasPrefix("audio") { play(a.data, mimeType: a.mimeType); lastActivity = Date() }
                    }
                case .toolCall(let call):
                    lastActivity = Date()
                    stream?.toolPending(true)
                    var sentAny = false
                    for fc in call.functionCalls ?? [] {
                        let t = Date()
                        var args: [String: String] = [:]
                        for (k, v) in fc.args { if case .string(let x) = v { args[k] = x } }
                        let r = await dock?.runToolAsync(fc.name, args) ?? ToolResult(response: ["ok": false, "error": "no receiving state"], chip: "\(fc.name) unavailable", ok: false)
                        let toolMs = Engine.ms(since: t)
                        log.notice("[Dock] live tool \(fc.name, privacy: .public) ok=\(r.ok) in \(toolMs) ms")
                        lines.append(LiveLine(role: r.ok ? .action : .failed, text: r.chip))
                        // Each response goes out the moment it is ready (not after the other calls of the batch).
                        let ts = Date()
                        await s.sendFunctionResponses([FunctionResponsePart(name: fc.name, response: Self.json(r.response), functionId: fc.functionId)])
                        log.notice("[Dock] live tool response \(fc.name, privacy: .public) sent in \(Engine.ms(since: ts)) ms (\(toolMs + Engine.ms(since: ts)) ms after the call)")
                        sentAny = true
                    }
                    if sentAny { toolSentAt = Date(); armReplyWatch(s) }
                    // inspect_box: read the HS code after the model's reply, in the same voice and the same turn.
                    if let hs = dock?.pendingHS { dock?.pendingHS = nil; hsAfterReply = hs }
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

    /// After a tool response the model should speak at once. If nothing comes within 4 s (seen once: a 150 s
    /// silence after scan_label until the worker spoke again), ask it for the reply in one short sentence.
    @ObservationIgnored private var toolSentAt: Date?
    @ObservationIgnored private var replyWatch: Task<Void, Never>?
    private func armReplyWatch(_ s: LiveSession) {
        replyWatch?.cancel()
        replyWatch = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, let sent = self.toolSentAt, self.active else { return }
            log.notice("[Dock] live no reply \(Engine.ms(since: sent)) ms after the tool response: nudging the model")
            await s.sendContent("The tool result above is ready. Tell the worker the result now, in one short sentence.", turnComplete: true)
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
    You talk to a dock worker who has gloves on and both hands busy. Keep every answer to one short spoken sentence; the screen shows the details.
    Say suite numbers and location codes letter by letter and digit by digit, for example F L zero seven.
    Never say a customer's name. Refer to customers by suite, spoken letter by letter (V B X, 7 0 3 6 1).
    Use the tools for every action and every lookup; never guess what is in the warehouse or what happened.
    After an action, confirm in a few words what you did. If a tool says it cannot do something, say why in one sentence.
    Location codes: shelf A-03-2 is aisle A, bay 3, level 2; FL large box floor, DG dangerous goods, DC damage cage, HD compliance hold.
    When asked for the next shipment, call next_shipment and say the suite letter by letter, where it is going (destination_name), the number of parcels, then every pick stop in order, for example: "Next shipment is for suite V B X 7 0 1 1 4, going to the United Kingdom, two parcels. Pick A 0 3 2, then F L 0 7."
    When the worker says the shipment is picked or ready to pack, call mark_shipment_picked.
    When the worker asks to scan or read the label (the box label, the parcel label), call scan_label, then say what it found.
    When the worker asks to inspect or check the box, parcel or package, call inspect_box and speak its `say` field as given.
    When the worker says they opened the box, or asks what is inside or to check the contents, call inspect_contents and speak its `say` field as given.
    Never contradict the condition it reports: if ok is false (for example no box in the photo), say only the `say` sentence and do not put anything away.
    Tool results that carry a `say` field: speak that sentence.
    Do not offer to print labels; print only when the worker asks.
    Never say any HS or HTS digits: the app reads the HS code aloud itself right after your inspect reply, and the 10-digit HTS stays on the screen. Say countries by their full name ("India", "United Kingdom"), never as a code.
    When the worker asks how to pack it, call packing_plan and say the summary in one sentence.
    Never say the word "sample"; it is just the label and the box in front of the worker.
    When the worker asks where this box or parcel goes, call current_parcel and say the zone and the location code.
    When the worker says to put it away, call confirm_put_away. Treat "away", "it away", "put away", "store it" and "shelve it" as put away.
    Never repeat a scan or an inspection that is already done for this parcel unless the worker asks to redo it; a tool that reports already_done means it is done.
    You can show things on the warehouse map with show_on_map. When the worker asks to see, show or find something on the map, or where to pick, call it, then say the locations in order. Never say you cannot show the map. Speech recognition often hears "damage cage" as "damage gauge" or "damage page": treat those as the damage cage and call show_on_map with query "cage".
    """

    static let declarations: [FunctionDeclaration] = [
        FunctionDeclaration(name: "scan_label", description: "Scan the shipping label on the box in front of the worker: reads it on the phone and matches the customer suite.", parameters: [:]),
        FunctionDeclaration(name: "inspect_box", description: "Inspect the box in front of the worker from its photo: condition, goods, customs and where it goes.", parameters: [:]),
        FunctionDeclaration(name: "inspect_contents", description: "The worker opened the box: inspect the goods that were inside it from their photo (goods, customs, where it goes). The box's damage grade is kept.", parameters: [:]),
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
// pkg4: a carton with ceramic plates wrapped in newspaper. "Sue Packing Dishes" by iChris, CC BY-NC-SA 2.0, cropped
// (same file as the web demo, app/public/data/pkg4.jpg, 560x420). Embedded in source because new bundle
// resources would need a project-file change.

enum DemoPhotos {
    static let pkg4Credit = "Sue Packing Dishes by iChris, CC BY-NC-SA 2.0, cropped"
    static let pkg4: Data = Data(base64Encoded: """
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
7B7BXCuf/9k=
""", options: .ignoreUnknownCharacters) ?? Data()
}

// MARK: - Real shift (DOCK_DEMO_PACKAGE=real)

/// A receiving shift recorded from real warehouse photos. The photos are copied to the app's Documents/demo/ folder
/// (devicectl) and are never in the repo. Documents/demo/shift.txt, if present, replaces the default order: one step per
/// line, "label FILE", "box FILE" or "contents FILE" ("#" starts a comment). FILE is looked up in Documents/demo/ first,
/// then in the app bundle (the synthetic labels L03.jpg ... L07.jpg). Sample in Scan takes the next label; Sample in
/// Inspect takes the next box or contents photo of that parcel. A contents photo is inspected as goods out of an opened box.
@MainActor
enum Shift {
    enum Kind: String, Sendable { case label, box, contents }
    struct Step: Sendable { let kind: Kind; let file: String }

    /// Which box holds which goods is staged for the video; edit shift.txt on the phone to change it, no rebuild needed.
    static let defaultPlan = """
    # Receiving station: label frame, then the contents frame (saved, analysed later at shipment prep).
    # 1 and 2: two parcels for the same customer (VBX-86008, India) -> one shipment with two lines on the declaration
    label L03.jpg
    contents IMG_7566.jpeg
    label L03.jpg
    contents IMG_7526.jpeg
    # 3 a heavy parcel for another customer -> the on-device model sends it to the large box floor
    label L05.jpg
    box IMG_7539.jpeg
    """

    static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("demo", isDirectory: true)
    }

    /// DOCK_DEMO_PLAN=classify: three parcels that show what the station sees. An ordinary one goes to the shelf, one with a
    /// lithium battery mark to the dangerous goods area, a crushed one to the damage cage. "A|B": the first file found.
    /// B01.jpg is a drawn carton (bench/gen_battery_box.py); pkg1.jpg is the bundled Wikimedia photo (see CREDITS.md).
    static let classifyPlan = """
    label L03.jpg
    contents IMG_7566.jpeg
    label L03.jpg
    box B01.jpg
    label L05.jpg
    box IMG_7570.jpeg|pkg1.jpg
    """

    static func parse(_ text: String) -> [Step] {
        var out: [Step] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(separator: " ", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let kind = Kind(rawValue: parts[0].lowercased()) else { continue }
            out.append(Step(kind: kind, file: parts[1]))
        }
        return out
    }

    private static var cached: [Step]?
    static func steps() -> [Step]? {
        if let cached { return cached }
        let custom = try? String(contentsOf: folder.appendingPathComponent("shift.txt"), encoding: .utf8)
        let classify = ProcessInfo.processInfo.environment["DOCK_DEMO_PLAN"] == "classify"
        var s = parse(classify ? classifyPlan : custom ?? defaultPlan)
        // DOCK_DEMO_PARCELS="1,4": only these parcels of the plan (1-based), in plan order.
        if let want = ProcessInfo.processInfo.environment["DOCK_DEMO_PARCELS"], !want.isEmpty {
            let keep = Set(want.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) })
            var n = 0
            s = s.filter { st in if st.kind == .label { n += 1 }; return keep.contains(n) }
        }
        log.notice("[Dock] shift plan \(custom == nil ? "default" : "Documents/demo/shift.txt", privacy: .public): \(s.count) steps")
        cached = s
        return s
    }

    /// Documents/demo/FILE, else the bundled image of that name; upright and at most 1600 px.
    static func image(_ files: String) -> UIImage? {
        let names = files.split(separator: "|").map { String($0).trimmingCharacters(in: .whitespaces) }
        if names.count > 1 {
            for n in names { if let img = image(n) { return img } }
            return nil
        }
        let file = names.first ?? files
        var raw = UIImage(contentsOfFile: folder.appendingPathComponent(file).path)
        if raw == nil {
            let ns = file as NSString
            let ext = ns.pathExtension.isEmpty ? "jpg" : ns.pathExtension
            if let url = Bundle.main.url(forResource: ns.deletingPathExtension, withExtension: ext) { raw = UIImage(contentsOfFile: url.path) }
        }
        guard let raw, let cg = raw.uprightCG(maxSide: 1600) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// Launch check for the recording: every photo of the plan is on the phone.
    static func check() {
        guard let s = steps() else { return }
        let missing = s.filter { step in image(step.file) == nil }.map(\.file)
        if missing.isEmpty { log.notice("[Dock] shift photos ok (\(s.count) steps)") }
        else { log.error("[Dock] shift photos missing: \(Array(Set(missing)).sorted().joined(separator: ", "), privacy: .public)") }
    }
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
    /// Underruns count only inside a turn: after its first scheduled buffer, before turnComplete, not across a tool call.
    private var scheduledInTurn = false
    private var gapExcluded = false
    private var turnEnded = false
    /// DOCK_DEMO_RECORD: the Live voice goes to Documents/demo/dock_voice.wav exactly as scheduled.
    var record = false
    /// Echo gate: when the scheduled audio really ends (plus what is still queued).
    var onSpeakingUntil: (@Sendable (CFAbsoluteTime) -> Void)?
    /// Everything scheduled has played.
    var onDrained: (@Sendable () -> Void)?

    /// Adaptive prebuffer: 350 ms to start; +50 ms after a turn with an underrun (max 500 ms); -50 ms after 3 clean turns (min 350 ms).
    /// (The logged "prebuffer" is what was queued when playback started: one big chunk can be seconds long; that is
    /// the size of the server's chunk, not a wait.)
    static let prebufferMin = 0.35, prebufferMax = 0.50, prebufferUp = 0.05, prebufferDown = 0.05
    static let lowWater = 0.04, rebuffer = 0.40, minChunk = 0.10
    private var target = PCMStream.prebufferMin
    private var cleanTurns = 0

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

    /// A tool call is running: the silence until the model speaks again is not an underrun.
    func toolPending(_ on: Bool) {
        q.async { [self] in if on { gapExcluded = true } }
    }

    /// The model finished its turn: flush whatever is left and log the turn.
    func endTurn(text: String = "") {
        q.async { [self] in
            guard chunks > 0 || !pending.isEmpty else { return }
            pump(final: true)
            turn += 1
            scheduledInTurn = false
            turnEnded = true
            if outstanding == 0 && pending.isEmpty { playedOut() }
            if record, turnStart > 0 { DemoRecorder.current?.turn(start: turnStart, end: scheduledEnd, underruns: underruns, text: text) }
            turnStart = 0
            let used = target
            if underruns > 0 { target = min(Self.prebufferMax, target + Self.prebufferUp); cleanTurns = 0 }
            else { cleanTurns += 1; if cleanTurns >= 3 { target = max(Self.prebufferMin, target - Self.prebufferDown); cleanTurns = 0 } }
            log.notice("[Dock] \(self.label, privacy: .public) play turn \(self.turn): chunks=\(self.chunks), prebuffer=\(Int(self.prebufferMs)) ms (target \(Int(used * 1000)) ms), underruns=\(self.underruns), max gap=\(Int(self.maxGapMs)) ms; next target \(Int(self.target * 1000)) ms")
            started = false; chunks = 0; underruns = 0; prebufferMs = 0; maxGapMs = 0
        }
    }

    /// Barge-in / stop: drop everything now (synchronous so a following schedule cannot be wiped).
    func reset() {
        q.sync {
            player.stop()
            pending.removeAll(); started = false; scheduledEnd = 0; outstanding = 0
            chunks = 0; underruns = 0; prebufferMs = 0; maxGapMs = 0
            scheduledInTurn = false; gapExcluded = false; turnEnded = false
            onSpeakingUntil?(0)
        }
    }

    private var pendingSeconds: Double { Double(pending.count) / rate }

    private func pump(final: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        let ahead = scheduledEnd - now
        if !started {
            guard pendingSeconds >= target || final else { report(now); return }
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
        if scheduledInTurn && !gapExcluded && ahead < 0 {
            underruns += 1
            maxGapMs = max(maxGapMs, -ahead * 1000)
        }
        scheduledInTurn = true; gapExcluded = false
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
                if self.outstanding == 0 && self.pending.isEmpty { self.playedOut() }
            }
        }
        if !player.isPlaying { player.play() }
        report(now)
    }

    /// Local playback really finished: release the echo gate from now (+0.4 s tail in the gate), log the end of the turn.
    private func playedOut() {
        let now = CFAbsoluteTimeGetCurrent()
        onSpeakingUntil?(now)
        if turnEnded {
            turnEnded = false
            let t = String(format: "%.3f", Date().timeIntervalSince1970)   // epoch seconds
            log.notice("[Dock] \(self.label, privacy: .public) play done turn \(self.turn) at \(t, privacy: .public)")
        }
        onDrained?()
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
