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
/// Runs completely independently of the real-time C Core Audio router.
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
    private weak var log: ActivityLog?

    init(log: ActivityLog) {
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

        let engine = AVAudioEngine()
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }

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
            self.request = req
            self.active = true
            self.statusNote = recognizer.supportsOnDeviceRecognition
                ? "Listening (100% on-device)"
                : "Listening"
            self.log?.record(.routing, "Live transcription started")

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
        } catch {
            input.removeTap(onBus: 0)
            statusNote = error.localizedDescription
            enabled = false
        }
    }

    func stop(keepNote: Bool = false) {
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
