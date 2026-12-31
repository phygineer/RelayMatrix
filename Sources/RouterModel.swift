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

@MainActor
final class RouterModel: ObservableObject {
    @Published private(set) var patch: Patch
    @Published private(set) var devices: [HardwareDevice] = []
    @Published private(set) var processes: [AudioProcessGroup] = []
    @Published private(set) var running = false
    @Published private(set) var starting = false
    @Published private(set) var inputPeaks: [Float] = []
    @Published private(set) var outputPeaks: [Float] = []
    @Published private(set) var xruns: UInt64 = 0
    @Published var error: String?
    @Published private(set) var status = "Offline · configure a patch, then start."
    private var engine: OpaquePointer?
    private var taps: [ProcessTap] = []
    private var fingerprints: [HardwareDevice] = []
    private var processFingerprints: [String:Set<AudioObjectID>] = [:]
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
            rm_engine_gain(engine,UInt32(si),UInt32(di),next.enabled ? Float(next.level) : 0)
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
    func resetPatch() { guard editable else {return}; patch=Patch();save() }
    private func syncGains() {
        guard let engine else { return }
        for (di,d) in patch.destinations.enumerated() {
            rm_engine_master(engine,UInt32(di),d.muted ? 0 : Float(d.master))
            for (si,s) in patch.sources.enumerated() {
                let r=send(s,d)
                rm_engine_gain(engine,UInt32(si),UInt32(di),r.enabled && !blocked(s,d) ? Float(r.level) : 0)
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
        starting=true;status="Requesting access and preparing audio…"
        let token=UUID();pendingStart=token
        if sources.contains(where: {$0.kind == .device}) {
            let granted=await AVCaptureDevice.requestAccess(for:.audio)
            guard pendingStart==token else {return}
            if !granted { starting=false;status="Offline";error="Microphone permission is needed. Enable it in System Settings → Privacy & Security → Microphone.";return }
        }
        do {
            try validateFeedback()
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
            running=true;starting=false;status="Live · audio stays on this Mac"
            inputPeaks=Array(repeating:0,count:sources.count)
            outputPeaks=Array(repeating:0,count:destinations.count)
            tick=0;xruns=0
        } catch {
            stop()
            self.error=error.localizedDescription
        }
    }
    func stop() {
        pendingStart=UUID()
        if let engine { rm_engine_destroy(engine) }
        engine=nil;taps.removeAll();fingerprints.removeAll();processFingerprints.removeAll()
        running=false;starting=false;inputPeaks=[];outputPeaks=[];xruns=0
        status="Offline · no audio is being routed."
    }
    func meterTick() {
        guard let engine,running else {return}
        inputPeaks=sources.indices.map { rm_engine_input_peak(engine,UInt32($0)) }
        outputPeaks=destinations.indices.map { rm_engine_output_peak(engine,UInt32($0)) }
        xruns=rm_engine_xruns(engine)
        tick+=1
        if tick%20==0 {
            let now=Hardware.devices()
            let groups=Hardware.processes()
            if fingerprints.contains(where: { old in !now.contains(where: {$0.uid==old.uid && $0.id==old.id && $0.rate==old.rate && $0.inputs==old.inputs && $0.outputs==old.outputs}) }) ||
                processFingerprints.contains(where: { key,ids in !groups.contains(where: {$0.id==key && Set($0.objects)==ids}) }) {
                stop();refresh();error="An active audio device, format or application process changed. The patch was stopped for safety. Refresh and start again."
            }
        }
    }
}

#if ROUTER_TESTS
extension RouterModel {
    func devicesForTesting(_ inventory: [HardwareDevice]) { devices = inventory }
}
#endif
