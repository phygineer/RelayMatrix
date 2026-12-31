import Foundation
import AVFoundation
import Speech

enum EventCategory: String, CaseIterable, Identifiable {
    case routing = "Routing"
    case device = "Devices"
    case mcp = "MCP"
    case error = "Errors"
    var id: String { rawValue }
}

struct ActivityEvent: Identifiable {
    let id = UUID()
    let time: Date
    let category: EventCategory
    let message: String
}

struct TranscriptEntry: Identifiable {
    let id = UUID()
    let time: Date
    let text: String
}

@MainActor
final class ActivityLog: ObservableObject {
    @Published private(set) var events: [ActivityEvent] = []

    func record(_ category: EventCategory, _ message: String) {
        events.insert(ActivityEvent(time: Date(), category: category, message: message), at: 0)
        if events.count > 200 {
            events.removeLast(events.count - 200)
        }
    }

    func clear() {
        events.removeAll()
    }

    var plainText: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return events.reversed().map { "[\(fmt.string(from: $0.time))] [\($0.category.rawValue)] \($0.message)" }.joined(separator: "\n")
    }
}

/// Optional, off-by-default on-device speech transcriber using Apple's Speech framework.
/// When Relay Matrix routing is live, transcribes the selected multi-source mix
/// (default: All Sources Group Mix — your mic + all patched apps). When routing is offline,
/// falls back cleanly to the system default microphone.
@MainActor
final class LiveTranscriber: ObservableObject {
    @Published var enabled = false {
        didSet {
            if enabled { start() } else { stop() }
        }
    }
    @Published private(set) var active = false
    @Published private(set) var livePartial = ""
    @Published private(set) var history: [TranscriptEntry] = []
    @Published private(set) var statusNote: String?

    private var audioEngine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var pumpTimer: Timer?
    private var lastPumpTime: TimeInterval = 0
    private var usingRouterMix = false
    private weak var router: RouterModel?
    private weak var log: ActivityLog?

    private let routerAudioFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)

    init(router: RouterModel, log: ActivityLog) {
        self.router = router
        self.log = log
    }

    func clear() {
        history.removeAll()
        livePartial = ""
    }

    var plainText: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return history.reversed().map { "[\(fmt.string(from: $0.time))] \($0.text)" }.joined(separator: "\n")
    }

    private func start() {
        statusNote = "Requesting Speech Recognition access…"
        SFSpeechRecognizer.requestAuthorization { [weak self] auth in
            Task { @MainActor [weak self] in
                guard let self, self.enabled else { return }
                guard auth == .authorized else {
                    self.enabled = false
                    self.statusNote = "Speech Recognition permission denied (enable in System Settings → Privacy & Security → Speech Recognition)."
                    self.log?.record(.error, "Speech Recognition permission denied")
                    return
                }
                self.beginSession()
            }
        }
    }

    private func beginSession() {
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            statusNote = "On-device speech recognizer is unavailable for the current locale."
            enabled = false
            return
        }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }
        self.request = req

        let onDeviceSuffix = recognizer.supportsOnDeviceRecognition ? " (on-device)" : ""

        if let router, router.running, !router.sources.isEmpty, let format = routerAudioFormat {
            usingRouterMix = true
            router.setTranscriptionTapEnabled(true)
            lastPumpTime = ProcessInfo.processInfo.systemUptime
            pumpTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.pumpRouterAudio(format: format)
                }
            }
            self.active = true
            self.statusNote = "Transcribing \(router.transcriptionTargetLabel)\(onDeviceSuffix)"
            self.log?.record(.routing, "Live transcription started (\(router.transcriptionTargetLabel))")
        } else {
            usingRouterMix = false
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0 && format.channelCount > 0 else {
                statusNote = "No active default microphone available for transcription."
                enabled = false
                return
            }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                req.append(buffer)
            }
            do {
                engine.prepare()
                try engine.start()
                self.audioEngine = engine
                self.active = true
                self.statusNote = "Transcribing default mic\(onDeviceSuffix)"
                self.log?.record(.routing, "Live transcription started (default mic)")
            } catch {
                input.removeTap(onBus: 0)
                statusNote = error.localizedDescription
                enabled = false
                return
            }
        }

        self.task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let result {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if result.isFinal {
                        if !text.isEmpty {
                            self.history.insert(TranscriptEntry(time: Date(), text: text), at: 0)
                            if self.history.count > 100 { self.history.removeLast(self.history.count - 100) }
                        }
                        self.livePartial = ""
                    } else {
                        self.livePartial = text
                    }
                }
                if let error, self.active {
                    if !self.livePartial.isEmpty {
                        self.history.insert(TranscriptEntry(time: Date(), text: self.livePartial), at: 0)
                        self.livePartial = ""
                    }
                    self.statusNote = error.localizedDescription
                    self.stop(keepNote: true)
                    self.enabled = false
                }
            }
        }
    }

    private func pumpRouterAudio(format: AVAudioFormat) {
        guard active, usingRouterMix, let router, let req = request else { return }
        guard router.running else {
            stop(keepNote: false)
            enabled = false
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = max(0.0, min(0.5, now - lastPumpTime))
        let desired = UInt32((elapsed * 48000.0).rounded(.down))
        guard desired > 0 else { return }
        lastPumpTime = now

        guard let mono = router.drainTranscriptionMono(frames: desired), !mono.isEmpty,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(mono.count)) else {
            return
        }
        pcm.frameLength = AVAudioFrameCount(mono.count)
        if let ch0 = pcm.floatChannelData?[0] {
            mono.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    ch0.update(from: base, count: mono.count)
                }
            }
        }
        req.append(pcm)
    }

    func stop(keepNote: Bool = false) {
        pumpTimer?.invalidate()
        pumpTimer = nil
        if usingRouterMix {
            router?.setTranscriptionTapEnabled(false)
            usingRouterMix = false
        }
        if !livePartial.isEmpty {
            history.insert(TranscriptEntry(time: Date(), text: livePartial), at: 0)
            livePartial = ""
        }
        task?.cancel()
        task = nil
        request?.endAudio()
        request = nil
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        audioEngine = nil
        if active {
            active = false
            log?.record(.routing, "Live transcription stopped")
        }
        if !keepNote { statusNote = nil }
    }
}
