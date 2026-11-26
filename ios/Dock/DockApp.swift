import SwiftUI
import UIKit
import FoundationModels
import AVFoundation
import Speech
import CoreImage
import CoreImage.CIFilterBuiltins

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

    init() { on = UserDefaults.standard.object(forKey: "dock.voice.on") as? Bool ?? true }

    func say(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        last = t
        guard on else { return }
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
