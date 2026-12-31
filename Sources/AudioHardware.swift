import Foundation
import CoreAudio
import AppKit
import AVFoundation
import Darwin

struct HardwareDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let inputs: Int
    let outputs: Int
    let rate: Double
    let virtual: Bool
    var detail: String { "\(Int(rate)) Hz · \(inputs) in / \(outputs) out" }
}
struct AudioProcessGroup: Identifiable, Hashable {
    let id: String
    let name: String
    let objects: [AudioObjectID]
    let pids: [pid_t]
    var detail: String { "\(id) · PID \(pids.map { String($0) }.joined(separator: ", "))" }
}
struct AudioFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
    init(_ operation: String, _ status: OSStatus) {
        let bits = UInt32(bitPattern: status)
        let bytes = [UInt8(truncatingIfNeeded: bits >> 24), UInt8(truncatingIfNeeded: bits >> 16), UInt8(truncatingIfNeeded: bits >> 8), UInt8(truncatingIfNeeded: bits)]
        let code = bytes.allSatisfy { $0 >= 32 && $0 <= 126 } ? " (\(String(decoding: bytes, as: UTF8.self)))" : ""
        self.message = "\(operation): OSStatus \(status)\(code)"
    }
}
enum Hardware {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    static func ids(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var a = address(selector), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size >= UInt32(MemoryLayout<AudioObjectID>.stride) else { return [] }
        var result = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.stride)
        let status = result.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(object, &a, 0, nil, &size, $0.baseAddress!)
        }
        return status == noErr ? Array(result.prefix(Int(size) / MemoryLayout<AudioObjectID>.stride)) : []
    }
    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = address(selector)
        var value: CFString? = nil
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &a, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value as String
    }
    static func uint(_ object: AudioObjectID,_ selector: AudioObjectPropertySelector) -> UInt32 {
        var a = address(selector), value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object,&a,0,nil,&size,&value) == noErr ? value : 0
    }
    static func sampleRate(_ object: AudioObjectID) -> Double {
        var a = address(kAudioDevicePropertyNominalSampleRate), value: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        return AudioObjectGetPropertyData(object,&a,0,nil,&size,&value) == noErr ? value : 0
    }
    static func channels(_ object: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration,scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object,&a,0,nil,&size) == noErr, size >= UInt32(MemoryLayout<AudioBufferList>.size) else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(object,&a,0,nil,&size,raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
    static func devices() -> [HardwareDevice] {
        ids(system,kAudioHardwarePropertyDevices).compactMap { object in
            guard uint(object,kAudioDevicePropertyDeviceIsAlive) != 0,
                  let uid = string(object,kAudioDevicePropertyDeviceUID),
                  !uid.hasPrefix("com.phygineer.relaymatrix.tap.") else { return nil }
            let name = string(object,kAudioObjectPropertyName) ?? uid
            let input = channels(object,kAudioObjectPropertyScopeInput)
            let output = channels(object,kAudioObjectPropertyScopeOutput)
            guard input+output>0 else { return nil }
            let transport = uint(object,kAudioDevicePropertyTransportType)
            let isVirtual = transport == kAudioDeviceTransportTypeVirtual || name.localizedCaseInsensitiveContains("BlackHole") || name.hasPrefix("RelayMic")
            return HardwareDevice(id:object,uid:uid,name:name,inputs:input,outputs:output,rate:sampleRate(object),virtual:isVirtual)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    static func enclosingApp(for pid: pid_t) -> (bundleID: String?, name: String, path: String)? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard len > 0 else { return nil }
        let fullPath = String(cString: buffer)
        guard let range = fullPath.range(of: ".app/") else { return nil }
        let appPath = String(fullPath[..<range.upperBound].dropLast())
        let bundle = Bundle(path: appPath)
        let displayName = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
        return (bundle?.bundleIdentifier, displayName, appPath)
    }

    static func processes() -> [AudioProcessGroup] {
        let own = ProcessInfo.processInfo.processIdentifier
        var groups: [String:AudioProcessGroup] = [:]
        for object in ids(system,kAudioHardwarePropertyProcessObjectList) {
            let pid = pid_t(bitPattern: uint(object,kAudioProcessPropertyPID))
            guard pid > 0, pid != own else { continue }
            let running = NSRunningApplication(processIdentifier:pid)
            let parent = enclosingApp(for: pid)
            let rawBundle = string(object,kAudioProcessPropertyBundleID).flatMap { $0.isEmpty ? nil : $0 } ?? running?.bundleIdentifier
            let key = parent?.bundleID ?? rawBundle ?? "pid:\(pid)"
            let name = parent?.name ?? running?.localizedName ?? rawBundle ?? "Process \(pid)"
            let old = groups[key]
            groups[key] = AudioProcessGroup(id:key,name:old?.name ?? name,objects:(old?.objects ?? [])+[object],pids:(old?.pids ?? [])+[pid])
        }
        return groups.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

final class ProcessTap {
    let tap: AudioObjectID
    let device: AudioDeviceID
    init(name: String, processes: [AudioObjectID], mute: Bool) throws {
        guard !processes.isEmpty else { throw AudioFailure("No live audio processes for \(name). Play audio, then refresh.") }
        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.name = "RelayMatrix - \(name)"
        description.isPrivate = true
        description.muteBehavior = mute ? .mutedWhenTapped : .unmuted
        var tapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description,&tapID)
        guard status == noErr else { throw AudioFailure("Create process tap for \(name)", status) }
        guard let uid = Hardware.string(tapID,kAudioTapPropertyUID) else {
            AudioHardwareDestroyProcessTap(tapID)
            throw AudioFailure("Cannot read process tap UID for \(name).")
        }
        let properties: [String:Any] = [
            kAudioAggregateDeviceNameKey: "RelayMatrix - \(name)",
            kAudioAggregateDeviceUIDKey: "com.phygineer.relaymatrix.tap."+UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: uid, kAudioSubTapDriftCompensationKey: true]]
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        let createStatus = AudioHardwareCreateAggregateDevice(properties as CFDictionary,&aggregate)
        guard createStatus == noErr else {
            AudioHardwareDestroyProcessTap(tapID)
            throw AudioFailure("Create private aggregate for \(name)",createStatus)
        }
        self.tap=tapID; self.device=aggregate
    }
    deinit {
        AudioHardwareDestroyAggregateDevice(device)
        AudioHardwareDestroyProcessTap(tap)
    }
}
