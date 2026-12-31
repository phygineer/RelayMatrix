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

struct TranscriptEntry: Identifiable, Codable {
    var id = UUID()
    let time: Date
    let speaker: String
    let isDevice: Bool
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

/// Optional, off-by-default speech transcriber using Apple's Speech framework.
/// When Relay Matrix routing is live, transcribes the selected multi-source mix
/// (default: All Sources Group Mix — your mic + all patched apps) at 16 kHz mono.
/// When routing is offline, falls back cleanly to the system default microphone.
@MainActor
final class LiveTranscriber: ObservableObject {
    @Published var enabled = false {
        didSet {
            if suppressDidSet { return }
            if enabled { start() } else { stop(keepNote: false) }
        }
    }
    @Published private(set) var active = false
    @Published private(set) var livePartial = ""
    @Published private(set) var currentSpeaker = "Microphone"
    @Published private(set) var currentSpeakerIsDevice = true
    @Published private(set) var history: [TranscriptEntry] = []
    @Published private(set) var statusNote: String?

    private var suppressDidSet = false
    private var lastSpeakerChangeTime: TimeInterval = 0
    private var audioEngine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var pumpTimer: Timer?
    private var lastPumpTime: TimeInterval = 0
    private var usingRouterMix = false
    private var allowOnDevice = true
    private var sessionToken = UUID()
    private weak var router: RouterModel?
    private weak var log: ActivityLog?

    // 16 kHz mono Float32 is Apple Speech's native rate (3:1 clean decimation from 48 kHz)
    private let speechFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)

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
        return history.map { "[\(fmt.string(from: $0.time))] \($0.speaker): \($0.text)" }.joined(separator: "\n")
    }

    var markdownText: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        let header = "# Relay Matrix Transcript\n\n"
        let body = history.map { "**\($0.speaker)** *(\(fmt.string(from: $0.time)))*\n\($0.text)" }.joined(separator: "\n\n")
        return header + body + "\n"
    }

    var jsonText: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(history), let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "[]"
    }

    private func appendEntry(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        history.append(TranscriptEntry(time: Date(), speaker: currentSpeaker, isDevice: currentSpeakerIsDevice, text: trimmed))
        if history.count > 200 { history.removeFirst(history.count - 200) }
    }

    private func setEnabledSilently(_ value: Bool) {
        suppressDidSet = true
        enabled = value
        suppressDidSet = false
    }

    private func start() {
        allowOnDevice = true
        statusNote = "Requesting Speech Recognition access…"
        SFSpeechRecognizer.requestAuthorization { [weak self] auth in
            Task { @MainActor [weak self] in
                guard let self, self.enabled else { return }
                guard auth == .authorized else {
                    self.statusNote = "Speech Recognition denied — enable in System Settings → Privacy & Security → Speech Recognition."
                    self.log?.record(.error, "Speech Recognition permission denied")
                    self.setEnabledSilently(false)
                    return
                }
                self.beginSession(isRestart: false)
            }
        }
    }

    private func beginSession(isRestart: Bool) {
        guard let recognizer = SFSpeechRecognizer() ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else {
            statusNote = "Speech recognizer unavailable for current locale."
            log?.record(.error, "Speech recognizer unavailable")
            setEnabledSilently(false)
            return
        }

        let token = UUID()
        sessionToken = token

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        let useOnDevice = allowOnDevice && recognizer.supportsOnDeviceRecognition
        if useOnDevice {
            req.requiresOnDeviceRecognition = true
        }
        self.request = req

        let modeTag = useOnDevice ? " (on-device)" : ""

        if let router, router.running, !router.sources.isEmpty, let format = speechFormat {
            usingRouterMix = true
            if let first = router.sources.first(where: { router.isSourceIncludedInTranscription($0.id) }) {
                currentSpeaker = first.name
                currentSpeakerIsDevice = first.kind == .device
            }
            router.setTranscriptionTapEnabled(true)
            lastPumpTime = ProcessInfo.processInfo.systemUptime
            pumpTimer?.invalidate()
            pumpTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.pumpRouterAudio(format: format)
                }
            }
            self.active = true
            self.statusNote = "Transcribing \(router.transcriptionTargetLabel)\(modeTag)"
            if !isRestart {
                self.log?.record(.routing, "Live transcription started (\(router.transcriptionTargetLabel))")
            }
        } else {
            usingRouterMix = false
            currentSpeaker = "Default Mic"
            currentSpeakerIsDevice = true
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0 && format.channelCount > 0 else {
                statusNote = "No active default microphone available for transcription."
                log?.record(.error, statusNote!)
                setEnabledSilently(false)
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
                self.statusNote = "Transcribing default mic\(modeTag)"
                if !isRestart {
                    self.log?.record(.routing, "Live transcription started (default mic)")
                }
            } catch {
                input.removeTap(onBus: 0)
                statusNote = error.localizedDescription
                log?.record(.error, "Transcription audio error: \(error.localizedDescription)")
                setEnabledSilently(false)
                return
            }
        }

        self.task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.sessionToken == token else { return }
                if let result {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if result.isFinal {
                        self.appendEntry(text)
                        self.livePartial = ""
                        if self.enabled {
                            self.teardownRecognitionOnly()
                            self.beginSession(isRestart: true)
                        }
                        return
                    } else {
                        self.livePartial = text
                    }
                }
                if let error, self.active {
                    let nsErr = error as NSError
                    let msg = error.localizedDescription
                    if !self.livePartial.isEmpty {
                        self.appendEntry(self.livePartial)
                        self.livePartial = ""
                    }
                    // Benign silence / utterance timeout errors: seamlessly restart while still enabled
                    let isSilenceTimeout = nsErr.code == 1110 || nsErr.code == 203 || nsErr.code == 301 || msg.localizedCaseInsensitiveContains("no speech")
                    if isSilenceTimeout && self.enabled {
                        self.teardownRecognitionOnly()
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        if self.enabled && self.sessionToken == token {
                            self.beginSession(isRestart: true)
                        }
                        return
                    }
                    // If on-device assets aren't available yet, fall back once to standard Apple Speech
                    if self.allowOnDevice && self.enabled {
                        self.allowOnDevice = false
                        self.log?.record(.error, "On-device speech unavailable (\(msg)) — retrying with standard Speech")
                        self.teardownRecognitionOnly()
                        self.beginSession(isRestart: true)
                        return
                    }
                    self.statusNote = "Transcription error: \(msg)"
                    self.log?.record(.error, "Transcription stopped: \(msg) (code \(nsErr.code))")
                    self.stop(keepNote: true)
                    self.setEnabledSilently(false)
                }
            }
        }
    }

    private func teardownRecognitionOnly() {
        task?.cancel()
        task = nil
        request?.endAudio()
        request = nil
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        audioEngine = nil
    }

    private func pumpRouterAudio(format: AVAudioFormat) {
        guard active, usingRouterMix, let router, let req = request else { return }
        guard router.running else {
            stop(keepNote: false)
            setEnabledSilently(false)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let dom = router.dominantTranscriptionSpeaker() {
            if dom.name != currentSpeaker && (now - lastSpeakerChangeTime > 0.8 || livePartial.isEmpty) {
                if !livePartial.isEmpty {
                    appendEntry(livePartial)
                    livePartial = ""
                }
                currentSpeaker = dom.name
                currentSpeakerIsDevice = dom.isDevice
                lastSpeakerChangeTime = now
            }
        }
        let elapsed = max(0.0, min(0.5, now - lastPumpTime))
        let desired48k = UInt32((elapsed * 48000.0).rounded(.down))
        guard desired48k >= 3 else { return }
        lastPumpTime = now

        guard let mono48k = router.drainTranscriptionMono(frames: desired48k), mono48k.count >= 3 else { return }
        // Clean 3:1 box-filter decimation (48 kHz → 16 kHz)
        let outCount = mono48k.count / 3
        guard outCount > 0,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(outCount)) else {
            return
        }
        pcm.frameLength = AVAudioFrameCount(outCount)
        if let ch0 = pcm.floatChannelData?[0] {
            for i in 0..<outCount {
                let b = i * 3
                ch0[i] = (mono48k[b] + mono48k[b + 1] + mono48k[b + 2]) / 3.0
            }
        }
        req.append(pcm)
    }

    func stop(keepNote: Bool = false) {
        sessionToken = UUID()
        pumpTimer?.invalidate()
        pumpTimer = nil
        if usingRouterMix {
            router?.setTranscriptionTapEnabled(false)
            usingRouterMix = false
        }
        if !livePartial.isEmpty {
            appendEntry(livePartial)
            livePartial = ""
        }
        teardownRecognitionOnly()
        if active {
            active = false
            log?.record(.routing, "Live transcription stopped")
        }
        if !keepNote { statusNote = nil }
    }
}
