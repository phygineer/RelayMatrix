import Foundation
import SwiftUI
import AVFoundation
import CoreAudio

struct Source: Identifiable, Codable, Equatable {
    enum Kind: String, Codable { case device, application }
    var id = UUID()
    var key: String
    var name: String
    var kind: Kind
    var muteOriginal = true
    var muted = false

    enum CodingKeys: String, CodingKey { case id, key, name, kind, muteOriginal, muted }
    init(id: UUID = UUID(), key: String, name: String, kind: Kind, muteOriginal: Bool = true, muted: Bool = false) {
        self.id = id; self.key = key; self.name = name; self.kind = kind; self.muteOriginal = muteOriginal; self.muted = muted
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        key = try c.decode(String.self, forKey: .key)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(Kind.self, forKey: .kind)
        muteOriginal = try c.decodeIfPresent(Bool.self, forKey: .muteOriginal) ?? true
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false
    }
}
struct Destination: Identifiable, Codable, Equatable {
    var id = UUID()
    var uid: String
    var name: String
    var excludedSource: UUID?
    var master: Double = 0.7
    var muted = false
}
struct Send: Codable, Equatable {
    var enabled = false
    var level: Double = 0.7
}
struct Patch: Codable {
    var sources: [Source] = []
    var destinations: [Destination] = []
    var sends: [String: Send] = [:]
}

enum RecordingState: String {
    case idle, recording, paused
}

enum RecordingTarget: Equatable {
    case allSources
    case customSources(Set<UUID>)
    case destination(UUID)
}

@MainActor
final class RouterModel: ObservableObject {
    @Published private(set) var patch: Patch
    @Published private(set) var devices: [HardwareDevice] = []
    @Published private(set) var processes: [AudioProcessGroup] = []
    @Published private(set) var running = false
    @Published private(set) var starting = false
    @Published private(set) var paused = false
    @Published private(set) var recordingState: RecordingState = .idle
    @Published private(set) var recordingDuration: TimeInterval = 0
    @Published private(set) var lastRecordingURL: URL?
    @Published var recordingTarget: RecordingTarget = .allSources
    @Published var transcriptionTarget: RecordingTarget = .allSources
    private var transcriptionTapActive = false
    private var trFloatScratch = [Float](repeating: 0, count: 16384 * 2)
    @Published private(set) var inputPeaks: [Float] = []
    @Published private(set) var outputPeaks: [Float] = []
    @Published private(set) var xruns: UInt64 = 0
    @Published var error: String?
    @Published private(set) var status = "Offline · configure a patch, then start."
    var onEvent: ((String, String) -> Void)?
    private var engine: OpaquePointer?
    private var recHandle: FileHandle?
    private var recURL: URL?
    private var recDataBytes: UInt32 = 0
    private var recSampleRate: UInt32 = 48000
    private var recMode: Int32 = 1
    private var recDestIndex: UInt32 = 0
    private var recSourceMask: UInt32 = 0
    private var lastRecDrainTime: TimeInterval = 0
    private var recFloatScratch = [Float](repeating: 0, count: 16384 * 2)
    private var taps: [ProcessTap] = []
    private var fingerprints: [HardwareDevice] = []
    private var processFingerprints: [String:Set<AudioObjectID>] = [:]
    private var primer: OpaquePointer?
    private var recoveries: [TimeInterval] = []
    private var tick = 0
    private var pendingStart = UUID()
    private let storageKey = "RelayMatrix.patch.v1"

    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: "RelayMatrix.patch.v1"),
           let stored = try? JSONDecoder().decode(Patch.self,from:data) {
            patch = stored
        } else { patch=Patch() }
        refresh()
    }
    var sources: [Source] { patch.sources }
    var destinations: [Destination] { patch.destinations }
    var editable: Bool { !running && !starting }
    var virtualCount: Int { devices.filter { $0.virtual && $0.inputs > 0 && $0.outputs > 0 }.count }
    var activeSendCount: Int {
        patch.sources.reduce(0) { total, s in total + patch.destinations.filter { d in !blocked(s,d) && send(s,d).enabled }.count }
    }
    private func save() {
        if let data = try? JSONEncoder().encode(patch) { defaults.set(data,forKey:storageKey) }
    }
    func refresh() {
        devices = Hardware.devices()
        processes = Hardware.processes()
    }
    func isPresent(_ source: Source) -> Bool {
        source.kind == .device ? devices.contains { $0.uid==source.key && $0.inputs>0 } : processes.contains { $0.id==source.key }
    }
    func isPresent(_ destination: Destination) -> Bool {
        devices.contains { $0.uid==destination.uid && $0.outputs>0 }
    }
    func add(_ device: HardwareDevice) {
        guard editable,device.inputs>0,patch.sources.count<12,!patch.sources.contains(where: {$0.kind == .device && $0.key==device.uid}) else { return }
        patch.sources.append(Source(key:device.uid,name:device.name,kind:.device))
        save()
    }
    func add(_ process: AudioProcessGroup, mute: Bool) {
        guard editable,patch.sources.count<12,!patch.sources.contains(where: {$0.kind == .application && $0.key==process.id}) else { return }
        patch.sources.append(Source(key:process.id,name:process.name,kind:.application,muteOriginal:mute))
        save()
    }
    func addDestination(_ device: HardwareDevice) {
        guard editable,device.outputs>0,patch.destinations.count<12,!patch.destinations.contains(where: {$0.uid==device.uid}) else { return }
        patch.destinations.append(Destination(uid:device.uid,name:device.name))
        save()
    }
    func removeSource(_ s: Source) {
        guard editable else { return }
        patch.sources.removeAll { $0.id==s.id }
        for i in patch.destinations.indices where patch.destinations[i].excludedSource==s.id { patch.destinations[i].excludedSource=nil }
        patch.sends = patch.sends.filter { !$0.key.hasPrefix(s.id.uuidString+"|") }
        save()
    }
    func removeDestination(_ d: Destination) {
        guard editable else { return }
        patch.destinations.removeAll { $0.id==d.id }
        patch.sends = patch.sends.filter { !$0.key.hasSuffix("|"+d.id.uuidString) }
        save()
    }
    func setMuteOriginal(_ s: Source, _ value: Bool) {
        guard editable, let i=patch.sources.firstIndex(where: {$0.id==s.id}) else {return}
        patch.sources[i].muteOriginal=value
        save()
    }
    func setSourceMuted(_ s: Source, _ muted: Bool) {
        guard let i = patch.sources.firstIndex(where: { $0.id == s.id }) else { return }
        patch.sources[i].muted = muted
        syncGains(); syncRecordingMaskIfNeeded(); save()
        onEvent?("routing", "\(muted ? "Muted" : "Unmuted") \(s.name) across all outputs")
    }
    func toggleSourceMuted(_ s: Source) {
        setSourceMuted(s, !s.muted)
    }
    var allSourcesMuted: Bool {
        !patch.sources.isEmpty && patch.sources.allSatisfy(\.muted)
    }
    func toggleMuteAll() {
        let target = !allSourcesMuted
        for i in patch.sources.indices { patch.sources[i].muted = target }
        syncGains(); syncRecordingMaskIfNeeded(); save()
        onEvent?("routing", target ? "Muted all input sources" : "Unmuted all input sources")
    }
    func exclude(_ source: UUID?, from d: Destination) {
        guard let i=patch.destinations.firstIndex(where: {$0.id==d.id}) else { return }
        patch.destinations[i].excludedSource=source
        if let source, let s=patch.sources.first(where: {$0.id==source}) {
            var value=send(s,d)
            value.enabled=false
            patch.sends[key(s,d)]=value
        }
        syncGains(); save()
    }
    private func key(_ s: Source,_ d: Destination)->String { s.id.uuidString+"|"+d.id.uuidString }
    func blocked(_ s: Source,_ d: Destination)->Bool {
        let excluded=patch.destinations.first(where: {$0.id==d.id})?.excludedSource
        if excluded==s.id { return true }
        // For same-device virtual loopback, sending its output back to its own input is a direct feedback loop.
        if s.kind == .device && s.key==d.uid && devices.contains(where: {$0.uid==d.uid && $0.virtual}) { return true }
        return false
    }
    func send(_ s: Source,_ d: Destination)->Send { patch.sends[key(s,d)] ?? Send() }
    func setSend(_ s: Source,_ d: Destination, enabled: Bool? = nil, level: Double? = nil) {
        guard !blocked(s,d) else { return }
        let old=send(s,d)
        var next=old
        if let enabled { next.enabled=enabled }
        if let level { next.level=max(0,min(1,level)) }
        patch.sends[key(s,d)]=next
        if next.enabled {
            do { try validateFeedback() } catch {
                patch.sends[key(s,d)]=old
                self.error=error.localizedDescription
                return
            }
        }
        if let engine, let si=patch.sources.firstIndex(where: {$0.id==s.id}), let di=patch.destinations.firstIndex(where: {$0.id==d.id}) {
            let liveGain: Float = (next.enabled && !patch.sources[si].muted) ? Float(next.level) : 0
            rm_engine_gain(engine,UInt32(si),UInt32(di),liveGain)
        }
        save()
    }
    func setMaster(_ d: Destination, level: Double?=nil, muted: Bool?=nil) {
        guard let index=patch.destinations.firstIndex(where: {$0.id==d.id}) else {return}
        if let level { patch.destinations[index].master=max(0,min(1,level)) }
        if let muted { patch.destinations[index].muted=muted }
        syncGains();save()
    }
    var canPair: Bool {
        editable && sources.map(\.kind) == [.device, .application, .application]
        && destinations.count == 3 && destinations.prefix(2).allSatisfy { d in
            devices.contains { $0.uid == d.uid && $0.virtual && $0.inputs > 0 }
        } && devices.contains { $0.uid == destinations[2].uid && !$0.virtual }
        && devices.contains { $0.uid == sources[0].key && !$0.virtual }
    }
    func pairApplications() {
        guard canPair else { return }
        clearSends()
        for (i, bus) in destinations.enumerated() {
            exclude(i == 2 ? nil : sources[i+1].id, from: bus)
            for (j, source) in sources.enumerated() where !(i == 2 && j == 0) {
                setSend(source, bus, enabled: true)
            }
        }
    }
    func clearSends() {
        patch.sends.removeAll(); syncGains();save()
    }
    func togglePause() {
        guard running else { return }
        paused.toggle()
        syncGains()
        status = paused ? "Paused · audio muted (graph stays warm)" : "Live · audio stays on this Mac"
        onEvent?("routing", paused ? "Paused audio routing" : "Resumed audio routing")
    }

    // MARK: - Stereo WAV Recording (All Sources Group / Custom Group / Single Source / Output Bus)

    var recordingTargetLabel: String {
        switch recordingTarget {
        case .allSources:
            return "All Sources (Group Mix)"
        case .customSources(let ids):
            let matched = sources.filter { ids.contains($0.id) }
            if matched.isEmpty { return "All Sources (Group Mix)" }
            if matched.count == 1 { return matched[0].name }
            return "Group (\(matched.count) sources)"
        case .destination(let id):
            if let d = destinations.first(where: { $0.id == id }) { return "Bus: \(d.name)" }
            return "All Sources (Group Mix)"
        }
    }

    func toggleCustomRecordingSource(_ sourceID: UUID) {
        var current: Set<UUID>
        switch recordingTarget {
        case .customSources(let set): current = set
        case .allSources: current = Set(sources.map(\.id))
        case .destination: current = []
        }
        if current.contains(sourceID) {
            current.remove(sourceID)
        } else {
            current.insert(sourceID)
        }
        let allIDs = Set(sources.map(\.id))
        if current.isEmpty || current == allIDs {
            recordingTarget = .allSources
        } else {
            recordingTarget = .customSources(current)
        }
    }

    func isSourceIncludedInRecording(_ sourceID: UUID) -> Bool {
        switch recordingTarget {
        case .allSources: return true
        case .customSources(let set): return set.contains(sourceID)
        case .destination: return false
        }
    }

    private func computeRecordingSourceMask() -> UInt32 {
        var mask: UInt32 = 0
        for (i, s) in sources.enumerated() where i < 12 && !s.muted {
            switch recordingTarget {
            case .allSources:
                mask |= (1 << UInt32(i))
            case .customSources(let set):
                if set.contains(s.id) { mask |= (1 << UInt32(i)) }
            case .destination:
                break
            }
        }
        return mask
    }

    private func syncRecordingMaskIfNeeded() {
        guard let engine else { return }
        if recordingState != .idle && recMode == 1 {
            recSourceMask = computeRecordingSourceMask()
            let stateInt: Int32 = recordingState == .recording ? 1 : 2
            rm_engine_rec_set(engine, stateInt, 1, 0, recSourceMask)
        }
        if transcriptionTapActive {
            rm_engine_tr_set(engine, 1, computeTranscriptionSourceMask())
        }
    }

    // MARK: - Multi-Source Transcription Tap (All Sources Group Mix by Default)

    var transcriptionTargetLabel: String {
        switch transcriptionTarget {
        case .allSources:
            return "All Sources (Group Mix)"
        case .customSources(let ids):
            let matched = sources.filter { ids.contains($0.id) }
            if matched.isEmpty { return "All Sources (Group Mix)" }
            if matched.count == 1 { return matched[0].name }
            return "Group (\(matched.count) sources)"
        case .destination:
            return "All Sources (Group Mix)"
        }
    }

    func toggleCustomTranscriptionSource(_ sourceID: UUID) {
        var current: Set<UUID>
        switch transcriptionTarget {
        case .customSources(let set): current = set
        case .allSources, .destination: current = Set(sources.map(\.id))
        }
        if current.contains(sourceID) { current.remove(sourceID) } else { current.insert(sourceID) }
        let allIDs = Set(sources.map(\.id))
        transcriptionTarget = (current.isEmpty || current == allIDs) ? .allSources : .customSources(current)
        syncRecordingMaskIfNeeded()
    }

    func isSourceIncludedInTranscription(_ sourceID: UUID) -> Bool {
        switch transcriptionTarget {
        case .allSources, .destination: return true
        case .customSources(let set): return set.contains(sourceID)
        }
    }

    private func computeTranscriptionSourceMask() -> UInt32 {
        var mask: UInt32 = 0
        for (i, s) in sources.enumerated() where i < 12 && !s.muted {
            if isSourceIncludedInTranscription(s.id) { mask |= (1 << UInt32(i)) }
        }
        return mask
    }

    func setTranscriptionTapEnabled(_ enabled: Bool) {
        transcriptionTapActive = enabled
        guard let engine else { return }
        rm_engine_tr_set(engine, enabled ? 1 : 0, enabled ? computeTranscriptionSourceMask() : 0)
    }

    func dominantTranscriptionSpeaker() -> (name: String, isDevice: Bool)? {
        guard running else { return nil }
        var bestIdx: Int?
        var bestPeak: Float = 0.015
        for (i, s) in sources.enumerated() where i < inputPeaks.count && !s.muted && isSourceIncludedInTranscription(s.id) {
            if inputPeaks[i] > bestPeak {
                bestPeak = inputPeaks[i]
                bestIdx = i
            }
        }
        guard let idx = bestIdx else { return nil }
        let s = sources[idx]
        return (s.name, s.kind == .device)
    }

    func drainTranscriptionMono(frames: UInt32) -> [Float]? {
        guard running, transcriptionTapActive, let engine, frames > 0 else { return nil }
        let capped = min(frames, UInt32(trFloatScratch.count / 2))
        let count = trFloatScratch.withUnsafeMutableBufferPointer { buf in
            rm_engine_tr_drain(engine, buf.baseAddress, capped)
        }
        guard count > 0 else { return nil }
        var mono = [Float](repeating: 0, count: Int(count))
        for i in 0..<Int(count) {
            mono[i] = 0.5 * (trFloatScratch[2 * i] + trFloatScratch[2 * i + 1])
        }
        return mono
    }

    func startRecording() {
        guard running, let engine else {
            error = "Start live audio routing before recording."
            return
        }
        guard recordingState == .idle else { return }

        var mode: Int32 = 1
        var destIdx: UInt32 = 0
        var mask: UInt32 = 0
        let label = recordingTargetLabel

        switch recordingTarget {
        case .destination(let id):
            if let idx = destinations.firstIndex(where: { $0.id == id }) {
                mode = 0
                destIdx = UInt32(idx)
            } else {
                mode = 1
                mask = computeRecordingSourceMask()
            }
        case .allSources, .customSources:
            mode = 1
            mask = computeRecordingSourceMask()
            if mask == 0 {
                // If all selected sources are currently muted, still allow recording (will capture silence until unmuted)
                for (i, s) in sources.enumerated() where i < 12 {
                    if isSourceIncludedInRecording(s.id) { mask |= (1 << UInt32(i)) }
                }
            }
            guard !sources.isEmpty else {
                error = "No input sources available to record."
                return
            }
        }

        let rate = rm_engine_rec_rate(engine, mode, destIdx)
        let sampleRate = UInt32(rate > 0 ? rate.rounded() : 48000)

        let musicDir = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music")
        let folder = musicDir.appendingPathComponent("Relay Matrix", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyy-MM-dd-HHmmss"
            let url = folder.appendingPathComponent("RelayMatrix-\(fmt.string(from: Date())).wav")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            try handle.write(contentsOf: Self.wavHeader(sampleRate: sampleRate, dataBytes: 0))

            if mode == 0 {
                _ = recFloatScratch.withUnsafeMutableBufferPointer { buf in
                    rm_engine_rec_drain(engine, buf.baseAddress, UInt32(buf.count / 2))
                }
            }

            recHandle = handle
            recURL = url
            recDataBytes = 0
            recSampleRate = sampleRate
            recMode = mode
            recDestIndex = destIdx
            recSourceMask = mask
            lastRecDrainTime = ProcessInfo.processInfo.systemUptime
            recordingDuration = 0
            recordingState = .recording
            rm_engine_rec_set(engine, 1, mode, destIdx, mask)
            onEvent?("routing", "Recording started (\(label), \(sampleRate) Hz WAV)")
        } catch {
            self.error = "Failed to start recording: \(error.localizedDescription)"
            onEvent?("error", "Failed to start recording: \(error.localizedDescription)")
        }
    }

    func pauseRecording() {
        guard recordingState == .recording, let engine else { return }
        drainRecording()
        rm_engine_rec_set(engine, 2, recMode, recDestIndex, recSourceMask)
        recordingState = .paused
        onEvent?("routing", "Recording paused")
    }

    func resumeRecording() {
        guard recordingState == .paused, let engine else { return }
        lastRecDrainTime = ProcessInfo.processInfo.systemUptime
        rm_engine_rec_set(engine, 1, recMode, recDestIndex, recSourceMask)
        recordingState = .recording
        onEvent?("routing", "Recording resumed")
    }

    func toggleRecordingPause() {
        switch recordingState {
        case .recording: pauseRecording()
        case .paused: resumeRecording()
        case .idle: break
        }
    }

    func stopRecording() {
        guard recordingState != .idle else { return }
        if let engine {
            if recordingState == .recording { drainRecording() }
            rm_engine_rec_set(engine, 0, recMode, recDestIndex, 0)
        }
        if let handle = recHandle {
            do {
                try handle.seek(toOffset: 0)
                try handle.write(contentsOf: Self.wavHeader(sampleRate: recSampleRate, dataBytes: recDataBytes))
                try handle.close()
            } catch {
                try? handle.close()
            }
        }
        let savedURL = recURL
        let secs = Int(recordingDuration.rounded())
        recHandle = nil
        recURL = nil
        recordingState = .idle
        if let savedURL {
            lastRecordingURL = savedURL
            let mm = secs / 60, ss = secs % 60
            onEvent?("routing", String(format: "Saved recording: %@ (%02d:%02d)", savedURL.lastPathComponent, mm, ss))
        }
    }

    private func drainRecording() {
        guard let engine, let handle = recHandle else { return }
        if recMode == 1 {
            let now = ProcessInfo.processInfo.systemUptime
            let elapsed = max(0.0, min(0.5, now - lastRecDrainTime))
            let desired = UInt32((elapsed * Double(recSampleRate)).rounded(.down))
            guard desired > 0 else { return }
            lastRecDrainTime = now
            let capped = min(desired, UInt32(recFloatScratch.count / 2))
            let frames = recFloatScratch.withUnsafeMutableBufferPointer { buf in
                rm_engine_rec_drain(engine, buf.baseAddress, capped)
            }
            if frames > 0 { writePCM16(frames: Int(frames), handle: handle) }
            return
        }

        while true {
            let frames = recFloatScratch.withUnsafeMutableBufferPointer { buf in
                rm_engine_rec_drain(engine, buf.baseAddress, UInt32(buf.count / 2))
            }
            if frames == 0 { break }
            writePCM16(frames: Int(frames), handle: handle)
        }
    }

    private func writePCM16(frames: Int, handle: FileHandle) {
        let sampleCount = frames * 2
        var pcm16 = [Int16](repeating: 0, count: sampleCount)
        for i in 0..<sampleCount {
            let clamped = max(-1.0, min(1.0, recFloatScratch[i]))
            pcm16[i] = Int16(clamped * 32767.0).littleEndian
        }
        let byteCount = sampleCount * MemoryLayout<Int16>.size
        let data = pcm16.withUnsafeBytes { Data($0) }
        try? handle.write(contentsOf: data)
        recDataBytes &+= UInt32(byteCount)
        recordingDuration = Double(recDataBytes) / Double(recSampleRate * 4)
    }

    private static func wavHeader(sampleRate: UInt32, dataBytes: UInt32) -> Data {
        var d = Data()
        func append(_ s: String) { d.append(contentsOf: s.utf8) }
        func appendU32(_ v: UInt32) { var le = v.littleEndian; d.append(Data(bytes: &le, count: 4)) }
        func appendU16(_ v: UInt16) { var le = v.littleEndian; d.append(Data(bytes: &le, count: 2)) }
        let channels: UInt16 = 2
        let bitsPerSample: UInt16 = 16
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let byteRate: UInt32 = sampleRate * UInt32(blockAlign)
        append("RIFF")
        appendU32(36 &+ dataBytes)
        append("WAVE")
        append("fmt ")
        appendU32(16)
        appendU16(1) // PCM
        appendU16(channels)
        appendU32(sampleRate)
        appendU32(byteRate)
        appendU16(blockAlign)
        appendU16(bitsPerSample)
        append("data")
        appendU32(dataBytes)
        return d
    }
    func resetPatch() { guard editable else {return}; patch=Patch();save() }
    private func syncGains() {
        guard let engine else { return }
        for (di,d) in patch.destinations.enumerated() {
            rm_engine_master(engine,UInt32(di),(paused || d.muted) ? 0 : Float(d.master))
            for (si,s) in patch.sources.enumerated() {
                let r=send(s,d)
                rm_engine_gain(engine,UInt32(si),UInt32(di),r.enabled && !s.muted && !blocked(s,d) ? Float(r.level) : 0)
            }
        }
    }
    private func validateFeedback() throws {
        // Construct virtual-device loop edges, then reject direct and multi-device cycles.
        var edges: [String:[String]] = [:]
        for s in patch.sources where s.kind == .device && devices.contains(where: {$0.uid==s.key && $0.virtual}) {
            for d in patch.destinations where devices.contains(where: {$0.uid==d.uid && $0.virtual}) && send(s,d).enabled && !blocked(s,d) {
                edges[s.key,default:[]].append(d.uid)
            }
        }
        var visiting=Set<String>(), done=Set<String>()
        func hasCycle(_ u:String)->Bool {
            if visiting.contains(u) {return true}
            if done.contains(u) {return false}
            visiting.insert(u)
            for v in edges[u] ?? [] { if hasCycle(v) {return true} }
            visiting.remove(u);done.insert(u);return false
        }
        if edges.keys.contains(where: hasCycle) {throw AudioFailure("Virtual-device routing cycle detected. Disable one of the loopback sends.")}
    }
    func start() async {
        guard editable else {return}
        refresh()
        guard !sources.isEmpty && !destinations.isEmpty else {error="Add at least one source and destination first.";return}
        guard sources.count<=12 && destinations.count<=12 else {error="Maximum 12 sources and 12 destinations.";return}
        guard activeSendCount>0 else {error="Enable at least one send in the matrix first.";return}
        recoveries.removeAll()
        starting=true;status="Requesting access and preparing audio…"
        let token=UUID();pendingStart=token
        if sources.contains(where: {$0.kind == .device}) {
            let granted=await AVCaptureDevice.requestAccess(for:.audio)
            guard pendingStart==token else {return}
            if !granted { starting=false;status="Offline";error="Microphone permission is needed. Enable it in System Settings → Privacy & Security → Microphone.";return }
        }
        refresh()
        let expected = processes.filter { group in
            sources.contains { $0.kind == .application && $0.key == group.id }
        }
        processFingerprints = Dictionary(uniqueKeysWithValues: expected.map { ($0.id,Set($0.objects)) })
        await prepare(token, recovering:false)
    }
    private func sameProcesses(_ groups:[AudioProcessGroup]) -> Bool {
        processFingerprints.allSatisfy { key,ids in
            groups.contains { $0.id==key && Set($0.objects)==ids }
        }
    }
    private func selected(_ list:[HardwareDevice]) -> [HardwareDevice] {
        let keys=Set(sources.filter{$0.kind == .device}.map(\.key) + destinations.map(\.uid))
        return list.filter { keys.contains($0.uid) }.sorted { $0.uid < $1.uid }
    }
    private func prepare(_ token: UUID, recovering: Bool) async {
        guard token==pendingStart else {return}
        do {
            try validateFeedback()
            let bluetooth = devices.filter { device in
                sources.contains { $0.kind == .device && $0.key == device.uid }
                && [kAudioDeviceTransportTypeBluetooth,kAudioDeviceTransportTypeBluetoothLE]
                    .contains(Hardware.uint(device.id,kAudioDevicePropertyTransportType))
            }
            if !bluetooth.isEmpty {
                var code:Int32=0
                primer=rm_prime_inputs(bluetooth.map(\.id),UInt32(bluetooth.count),&code)
                guard primer != nil else {throw AudioFailure("Open Bluetooth microphone",code)}
            }
            if recovering || primer != nil {
                status = recovering ? "Reconnecting audio…" : "Waiting for Bluetooth audio…"
                var last=selected(devices), stable=0
                for _ in 0..<20 {
                    try await Task.sleep(nanoseconds:200_000_000)
                    guard token==pendingStart else {return}
                    let current=selected(Hardware.devices())
                    stable = current==last ? stable+1 : 0
                    last=current
                    if stable>=4 {break}
                }
                guard stable>=4 else {throw AudioFailure("Audio format did not settle. Check your devices.")}
                refresh()
                guard sameProcesses(processes) else {throw AudioFailure("Audio application changed. Refresh and start again.")}
            }
            var inputIDs:[AudioDeviceID]=[], tapIDs:[AudioObjectID]=[], outputIDs:[AudioDeviceID]=[]
            var newTaps:[ProcessTap]=[]
            var used:[HardwareDevice]=[], groupIDs:[String:Set<AudioObjectID>]=[:]
            for s in sources {
                if s.kind == .device {
                    guard let device=devices.first(where: {$0.uid==s.key && $0.inputs>0}) else {throw AudioFailure("Input unavailable: \(s.name)")}
                    inputIDs.append(device.id);tapIDs.append(0);used.append(device)
                } else {
                    guard let process=processes.first(where: {$0.id==s.key}) else {throw AudioFailure("App audio unavailable: \(s.name). Play something and refresh.")}
                    let tap=try ProcessTap(name:s.name,processes:process.objects,mute:s.muteOriginal)
                    inputIDs.append(tap.device);tapIDs.append(tap.tap);newTaps.append(tap)
                    groupIDs[s.key]=Set(process.objects)
                }
            }
            for d in destinations {
                guard let device=devices.first(where: {$0.uid==d.uid && $0.outputs>0}) else {throw AudioFailure("Output unavailable: \(d.name)")}
                outputIDs.append(device.id);used.append(device)
            }
            var code:Int32=0
            guard let e=rm_engine_create(inputIDs,tapIDs,UInt32(inputIDs.count),outputIDs,UInt32(outputIDs.count),&code) else {
                throw AudioFailure("Configure Core Audio graph (check device connectivity and format)",code)
            }
            engine=e;taps=newTaps;fingerprints=used;processFingerprints=groupIDs
            syncGains()
            let result=rm_engine_start(e)
            guard result==0 else {throw AudioFailure("Start Core Audio graph",result)}
            releasePrimer()
            paused=false
            running=true;starting=false;status="Live · audio stays on this Mac"
            if transcriptionTapActive {
                rm_engine_tr_set(e, 1, computeTranscriptionSourceMask())
            }
            onEvent?("routing", recovering ? "Recovered live audio graph (\(sources.count) in → \(destinations.count) out)" : "Started live routing (\(sources.count) in → \(destinations.count) out, \(activeSendCount) sends)")
            inputPeaks=Array(repeating:0,count:sources.count)
            outputPeaks=Array(repeating:0,count:destinations.count)
            tick=0;xruns=0
        } catch {
            guard token==pendingStart else {return}
            stop()
            self.error=error.localizedDescription
            onEvent?("error", error.localizedDescription)
        }
    }
    private func releasePrimer() {
        if let primer {rm_engine_destroy(primer)}
        primer=nil
    }
    private func closeGraph() {
        if recordingState != .idle { stopRecording() }
        releasePrimer()
        if let engine { rm_engine_destroy(engine) }
        engine=nil;taps.removeAll();fingerprints.removeAll()
        running=false;starting=false;paused=false;inputPeaks=[];outputPeaks=[];xruns=0
    }
    func stop() {
        let wasActive = running || starting
        pendingStart=UUID()
        closeGraph()
        processFingerprints.removeAll()
        status="Offline · no audio is being routed."
        if wasActive { onEvent?("routing", "Stopped audio routing") }
    }
    func meterTick() {
        guard let engine,running else {return}
        if recordingState == .recording { drainRecording() }
        inputPeaks=sources.indices.map { rm_engine_input_peak(engine,UInt32($0)) }
        outputPeaks=destinations.indices.map { rm_engine_output_peak(engine,UInt32($0)) }
        xruns=rm_engine_xruns(engine)
        tick+=1
        if tick%10==0 {
            let now=Hardware.devices(), groups=Hardware.processes()
            guard sameProcesses(groups) else {
                stop();refresh();error="An audio application changed. Refresh and start again."
                return
            }
            guard let changed=fingerprints.first(where:{ !now.contains($0) }) else {return}
            guard fingerprints.allSatisfy({ old in now.contains { $0.uid==old.uid } }) else {
                stop();refresh();error="An audio device disconnected. Reconnect it and start again."
                return
            }
            let time=ProcessInfo.processInfo.systemUptime
            recoveries.removeAll {time-$0>30}
            guard recoveries.count<3 else {
                stop();refresh();error="Repeated format changes on \(changed.name). Check the device and restart."
                return
            }
            recoveries.append(time)
            onEvent?("device", "Format change detected on \(changed.name) — rebuilding graph automatically")
            closeGraph()
            devices=now;processes=groups
            starting=true;status="Reconnecting \(changed.name)…"
            let token=UUID()
            pendingStart=token
            Task { await prepare(token,recovering:true) }
        }
    }
}

#if ROUTER_TESTS
extension RouterModel {
    func devicesForTesting(_ inventory: [HardwareDevice]) { devices = inventory }
}
#endif
