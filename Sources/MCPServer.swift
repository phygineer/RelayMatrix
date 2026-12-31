import Foundation
import Network

#if ENABLE_MCP

struct MCPLogEntry: Identifiable {
    let id = UUID()
    let time: Date
    let summary: String
}

/// Localhost-only (127.0.0.1) MCP Streamable HTTP server for controlling Relay Matrix.
/// Disabled by default; toggled on/off by the user inside the app.
@MainActor
final class LocalMCPServer: ObservableObject {
    @Published private(set) var running = false
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: enabledKey)
            if enabled { start() } else { stop() }
        }
    }
    @Published var port: UInt16 {
        didSet {
            UserDefaults.standard.set(Int(port), forKey: portKey)
            if enabled { restart() }
        }
    }
    @Published private(set) var lastError: String?
    @Published private(set) var recentLogs: [MCPLogEntry] = []
    var onLog: ((String) -> Void)?

    private weak var router: RouterModel?
    private weak var activityLog: ActivityLog?
    private weak var transcriber: LiveTranscriber?
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.phygineer.relaymatrix.mcp", qos: .userInitiated)
    private let enabledKey = "RelayMatrix.mcp.enabled.v1"
    private let portKey = "RelayMatrix.mcp.port.v1"

    var endpointURL: String { "http://127.0.0.1:\(port)/mcp" }

    var mcpConfigJSON: String {
        """
        {
          "mcpServers": {
            "relay-matrix": {
              "url": "\(endpointURL)"
            }
          }
        }
        """
    }

    init(router: RouterModel, activityLog: ActivityLog? = nil, transcriber: LiveTranscriber? = nil) {
        self.router = router
        self.activityLog = activityLog
        self.transcriber = transcriber
        let savedPort = UserDefaults.standard.integer(forKey: portKey)
        self.port = (1024...65535).contains(savedPort) ? UInt16(savedPort) : 47621
        self.enabled = UserDefaults.standard.bool(forKey: enabledKey)
        if enabled { start() }
    }

    func restart() {
        stop()
        if enabled { start() }
    }

    func start() {
        guard listener == nil else { return }
        lastError = nil
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host("127.0.0.1"),
                port: NWEndpoint.Port(rawValue: port) ?? 47621
            )
            params.allowLocalEndpointReuse = true
            let nwListener = try NWListener(using: params)
            nwListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.running = true
                        self.lastError = nil
                        self.log("Listening on 127.0.0.1:\(self.port)")
                    case .failed(let err):
                        self.running = false
                        self.lastError = err.localizedDescription
                        self.listener?.cancel()
                        self.listener = nil
                    case .cancelled:
                        self.running = false
                    default:
                        break
                    }
                }
            }
            nwListener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            listener = nwListener
            nwListener.start(queue: queue)
        } catch {
            lastError = error.localizedDescription
            running = false
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        if running {
            running = false
            log("Stopped MCP server")
        }
    }

    private func log(_ summary: String) {
        recentLogs.insert(MCPLogEntry(time: Date(), summary: summary), at: 0)
        if recentLogs.count > 25 { recentLogs.removeLast(recentLogs.count - 25) }
        onLog?(summary)
    }

    // MARK: - HTTP Connection Handling

    nonisolated private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveHTTP(on: conn, buffer: Data())
    }

    nonisolated private func receiveHTTP(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var acc = buffer
            if let chunk { acc.append(chunk) }

            if let headerEnd = acc.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = acc[..<headerEnd.lowerBound]
                let headerStr = String(data: headerData, encoding: .utf8) ?? ""
                let bodyStart = headerEnd.upperBound
                let contentLength = Self.parseContentLength(headerStr)
                let bodyAvailable = acc.count - bodyStart

                if bodyAvailable >= contentLength {
                    let bodyData = Data(acc[bodyStart..<(bodyStart + contentLength)])
                    let requestLine = headerStr.components(separatedBy: "\r\n").first ?? ""
                    let parts = requestLine.split(separator: " ")
                    let method = parts.count > 0 ? String(parts[0]) : "GET"
                    let path = parts.count > 1 ? String(parts[1]) : "/"

                    Task { @MainActor in
                        let (status, contentType, respBody) = await self.routeHTTP(method: method, path: path, body: bodyData)
                        self.sendHTTP(on: conn, status: status, contentType: contentType, body: respBody)
                    }
                    return
                }
            }

            if isComplete || error != nil || acc.count > 1_048_576 {
                conn.cancel()
                return
            }
            self.receiveHTTP(on: conn, buffer: acc)
        }
    }

    nonisolated private static func parseContentLength(_ header: String) -> Int {
        for line in header.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                return Int(val) ?? 0
            }
        }
        return 0
    }

    nonisolated private func sendHTTP(on conn: NWConnection, status: String, contentType: String, body: Data) {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Connection: close\r\n"
        header += "\r\n"
        var packet = Data(header.utf8)
        packet.append(body)
        conn.send(content: packet, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    // MARK: - MCP JSON-RPC 2.0 Router

    private func routeHTTP(method: String, path: String, body: Data) async -> (String, String, Data) {
        if method == "GET" && (path == "/health" || path == "/") {
            let info: [String: Any] = [
                "ok": true,
                "name": "relay-matrix",
                "version": "0.1.0",
                "mcp_endpoint": endpointURL
            ]
            return ("200 OK", "application/json", jsonData(info))
        }

        guard method == "POST" && (path == "/mcp" || path == "/") else {
            return ("404 Not Found", "application/json", jsonData(["error": "Use POST /mcp or GET /health"]))
        }

        guard let req = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let rpcMethod = req["method"] as? String else {
            let err = rpcError(id: nil, code: -32700, message: "Invalid JSON-RPC request")
            return ("400 Bad Request", "application/json", jsonData(err))
        }

        let id = req["id"]
        let params = req["params"] as? [String: Any] ?? [:]

        // Notifications have no id and expect 202 Accepted
        if id == nil {
            return ("202 Accepted", "application/json", Data())
        }

        switch rpcMethod {
        case "initialize":
            log("initialize")
            let result: [String: Any] = [
                "protocolVersion": "2024-11-05",
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": "relay-matrix", "version": "0.1.0"]
            ]
            return ("200 OK", "application/json", jsonData(rpcResult(id: id, result: result)))

        case "ping":
            return ("200 OK", "application/json", jsonData(rpcResult(id: id, result: [:])))

        case "tools/list":
            log("tools/list")
            return ("200 OK", "application/json", jsonData(rpcResult(id: id, result: ["tools": toolSchemas])))

        case "tools/call":
            guard let name = params["name"] as? String else {
                return ("200 OK", "application/json", jsonData(rpcError(id: id, code: -32602, message: "Missing tool name")))
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            log("tools/call → \(name)")
            let (payload, isError) = await executeTool(name: name, args: args)
            let text = String(data: jsonData(payload), encoding: .utf8) ?? "{}"
            let result: [String: Any] = [
                "content": [["type": "text", "text": text]],
                "isError": isError
            ]
            return ("200 OK", "application/json", jsonData(rpcResult(id: id, result: result)))

        default:
            return ("200 OK", "application/json", jsonData(rpcError(id: id, code: -32601, message: "Method not found: \(rpcMethod)")))
        }
    }

    // MARK: - Tool Implementations

    private func executeTool(name: String, args: [String: Any]) async -> ([String: Any], Bool) {
        guard let router else { return (["error": "Router unavailable"], true) }

        switch name {
        case "get_status":
            return ([
                "running": router.running,
                "starting": router.starting,
                "paused": router.paused,
                "editable": router.editable,
                "status": router.status,
                "sources_count": router.sources.count,
                "destinations_count": router.destinations.count,
                "active_sends": router.activeSendCount,
                "xruns": router.xruns,
                "virtual_mics": router.virtualCount,
                "error": router.error as Any
            ], false)

        case "refresh_endpoints":
            router.refresh()
            return (["ok": true, "devices_count": router.devices.count, "processes_count": router.processes.count], false)

        case "list_endpoints":
            router.refresh()
            let devices: [[String: Any]] = router.devices.map { d in
                [
                    "uid": d.uid,
                    "name": d.name,
                    "inputs": d.inputs,
                    "outputs": d.outputs,
                    "sample_rate": d.rate,
                    "virtual": d.virtual
                ]
            }
            let apps: [[String: Any]] = router.processes.map { p in
                ["id": p.id, "name": p.name, "pids": p.pids.map { Int($0) }]
            }
            return (["devices": devices, "applications": apps], false)

        case "get_patch":
            return (serializePatch(router), false)

        case "add_source":
            guard router.editable else { return (["error": "Stop routing before adding sources."], true) }
            router.refresh()
            let query = (args["key"] as? String) ?? (args["uid"] as? String) ?? (args["name"] as? String) ?? ""
            let kind = (args["kind"] as? String)?.lowercased()
            let mute = (args["mute_original"] as? Bool) ?? true

            if kind != "application",
               let dev = router.devices.first(where: { $0.inputs > 0 && ($0.uid == query || $0.name.localizedCaseInsensitiveContains(query)) }) {
                router.add(dev)
                return (["ok": true, "added_device": dev.name, "patch": serializePatch(router)], false)
            }
            if kind != "device",
               let proc = router.processes.first(where: { $0.id == query || $0.name.localizedCaseInsensitiveContains(query) }) {
                router.add(proc, mute: mute)
                return (["ok": true, "added_application": proc.name, "patch": serializePatch(router)], false)
            }
            return (["error": "No matching input device or audio application found for '\(query)'."], true)

        case "remove_source":
            guard router.editable else { return (["error": "Stop routing before removing sources."], true) }
            let query = (args["id"] as? String) ?? (args["key"] as? String) ?? (args["name"] as? String) ?? ""
            guard let src = findSource(query, in: router) else {
                return (["error": "Source not found: '\(query)'."], true)
            }
            router.removeSource(src)
            return (["ok": true, "removed": src.name, "patch": serializePatch(router)], false)

        case "add_destination":
            guard router.editable else { return (["error": "Stop routing before adding destinations."], true) }
            router.refresh()
            let query = (args["uid"] as? String) ?? (args["name"] as? String) ?? ""
            guard let dev = router.devices.first(where: { $0.outputs > 0 && ($0.uid == query || $0.name.localizedCaseInsensitiveContains(query)) }) else {
                return (["error": "No matching output device found for '\(query)'."], true)
            }
            router.addDestination(dev)
            return (["ok": true, "added_destination": dev.name, "patch": serializePatch(router)], false)

        case "remove_destination":
            guard router.editable else { return (["error": "Stop routing before removing destinations."], true) }
            let query = (args["id"] as? String) ?? (args["uid"] as? String) ?? (args["name"] as? String) ?? ""
            guard let dest = findDestination(query, in: router) else {
                return (["error": "Destination not found: '\(query)'."], true)
            }
            router.removeDestination(dest)
            return (["ok": true, "removed": dest.name, "patch": serializePatch(router)], false)

        case "set_send":
            let sq = (args["source"] as? String) ?? ""
            let dq = (args["destination"] as? String) ?? ""
            guard let src = findSource(sq, in: router) else { return (["error": "Source not found: '\(sq)'."], true) }
            guard let dest = findDestination(dq, in: router) else { return (["error": "Destination not found: '\(dq)'."], true) }
            if router.blocked(src, dest) {
                return (["error": "Send from '\(src.name)' to '\(dest.name)' is blocked by mix-minus or loop guard."], true)
            }
            let enabled = args["enabled"] as? Bool
            let level = (args["level"] as? NSNumber)?.doubleValue
            router.setSend(src, dest, enabled: enabled, level: level)
            let updated = router.send(src, dest)
            return (["ok": true, "source": src.name, "destination": dest.name, "enabled": updated.enabled, "level": updated.level], false)

        case "set_destination_master":
            let dq = (args["destination"] as? String) ?? ""
            guard let dest = findDestination(dq, in: router) else { return (["error": "Destination not found: '\(dq)'."], true) }
            let level = (args["level"] as? NSNumber)?.doubleValue
            let muted = args["muted"] as? Bool
            router.setMaster(dest, level: level, muted: muted)
            return (["ok": true, "destination": dest.name], false)

        case "set_source_muted":
            let sq = (args["source"] as? String) ?? ""
            guard let src = findSource(sq, in: router) else { return (["error": "Source not found: '\(sq)'."], true) }
            let muted = (args["muted"] as? Bool) ?? !src.muted
            router.setSourceMuted(src, muted)
            return (["ok": true, "source": src.name, "muted": muted], false)

        case "toggle_mute_all":
            router.toggleMuteAll()
            return (["ok": true, "all_muted": router.allSourcesMuted], false)

        case "set_mix_minus":
            let dq = (args["destination"] as? String) ?? ""
            guard let dest = findDestination(dq, in: router) else { return (["error": "Destination not found: '\(dq)'."], true) }
            if let sq = args["exclude_source"] as? String, !sq.isEmpty {
                guard let src = findSource(sq, in: router) else { return (["error": "Source not found: '\(sq)'."], true) }
                router.exclude(src.id, from: dest)
                return (["ok": true, "destination": dest.name, "excluded": src.name], false)
            } else {
                router.exclude(nil, from: dest)
                return (["ok": true, "destination": dest.name, "excluded": NSNull()], false)
            }

        case "clear_sends":
            router.clearSends()
            return (["ok": true], false)

        case "reset_patch":
            guard router.editable else { return (["error": "Stop routing before resetting the patch."], true) }
            router.resetPatch()
            return (["ok": true], false)

        case "start_routing":
            await router.start()
            return ([
                "ok": router.running,
                "running": router.running,
                "status": router.status,
                "error": router.error as Any
            ], !router.running)

        case "stop_routing":
            router.stop()
            return (["ok": true, "running": router.running, "status": router.status], false)

        case "toggle_pause":
            guard router.running else { return (["error": "Routing is not currently live."], true) }
            if let desired = args["paused"] as? Bool {
                if router.paused != desired { router.togglePause() }
            } else {
                router.togglePause()
            }
            return (["ok": true, "paused": router.paused, "status": router.status], false)

        case "get_recording_status":
            return ([
                "state": router.recordingState.rawValue,
                "duration_seconds": router.recordingDuration,
                "target": router.recordingTargetLabel,
                "last_recording_path": router.lastRecordingURL?.path as Any
            ], false)

        case "start_recording":
            if let sourceNames = args["sources"] as? [String], !sourceNames.isEmpty {
                let ids = Set(sourceNames.compactMap { findSource($0, in: router)?.id })
                if ids.isEmpty { return (["error": "None of the specified sources were found in the current patch."], true) }
                router.recordingTarget = .customSources(ids)
            } else if let dq = args["destination"] as? String, !dq.isEmpty, let dest = findDestination(dq, in: router) {
                router.recordingTarget = .destination(dest.id)
            } else {
                router.recordingTarget = .allSources
            }
            router.startRecording()
            return ([
                "ok": router.recordingState == .recording,
                "state": router.recordingState.rawValue,
                "target": router.recordingTargetLabel,
                "error": router.error as Any
            ], router.recordingState != .recording)

        case "pause_recording":
            guard router.recordingState == .recording else { return (["error": "No active recording to pause."], true) }
            router.pauseRecording()
            return (["ok": true, "state": router.recordingState.rawValue, "duration_seconds": router.recordingDuration], false)

        case "resume_recording":
            guard router.recordingState == .paused else { return (["error": "Recording is not paused."], true) }
            router.resumeRecording()
            return (["ok": true, "state": router.recordingState.rawValue, "duration_seconds": router.recordingDuration], false)

        case "stop_recording":
            guard router.recordingState != .idle else { return (["error": "No recording is active."], true) }
            router.stopRecording()
            return ([
                "ok": true,
                "state": router.recordingState.rawValue,
                "saved_path": router.lastRecordingURL?.path as Any
            ], false)

        case "get_activity_log":
            guard let activityLog else { return (["error": "Activity log unavailable."], true) }
            let category = (args["category"] as? String)?.lowercased()
            let limit = max(1, min(200, (args["limit"] as? NSNumber)?.intValue ?? 50))
            let fmt = ISO8601DateFormatter()
            let filtered = activityLog.events.filter { ev in
                category == nil || category!.isEmpty || ev.category.rawValue.lowercased() == category
            }.prefix(limit)
            let rows: [[String: Any]] = filtered.map { ev in
                ["time": fmt.string(from: ev.time), "category": ev.category.rawValue, "message": ev.message]
            }
            return (["count": rows.count, "events": rows], false)

        case "clear_activity_log":
            activityLog?.clear()
            return (["ok": true], false)

        case "set_transcription":
            guard let transcriber else { return (["error": "Transcriber unavailable."], true) }
            guard let desired = args["enabled"] as? Bool else {
                return (["error": "Missing boolean parameter 'enabled'."], true)
            }
            transcriber.enabled = desired
            try? await Task.sleep(nanoseconds: 250_000_000)
            return ([
                "ok": true,
                "enabled": transcriber.enabled,
                "active": transcriber.active,
                "status": transcriber.statusNote as Any
            ], false)

        case "get_transcription":
            guard let transcriber else { return (["error": "Transcriber unavailable."], true) }
            let limit = max(1, min(200, (args["limit"] as? NSNumber)?.intValue ?? 50))
            let fmt = ISO8601DateFormatter()
            let items: [[String: Any]] = transcriber.history.suffix(limit).map { entry in
                ["time": fmt.string(from: entry.time), "speaker": entry.speaker, "text": entry.text]
            }
            return ([
                "enabled": transcriber.enabled,
                "active": transcriber.active,
                "status": transcriber.statusNote as Any,
                "current_speaker": transcriber.currentSpeaker,
                "live_partial": transcriber.livePartial,
                "history": items
            ], false)

        case "clear_transcription":
            transcriber?.clear()
            return (["ok": true], false)

        case "listen_and_transcribe":
            guard let transcriber else { return (["error": "Transcriber unavailable."], true) }
            let duration = max(1.0, min(30.0, (args["duration_seconds"] as? NSNumber)?.doubleValue ?? 5.0))
            let stopAfter = (args["stop_after"] as? Bool) ?? false
            let wasEnabled = transcriber.enabled
            let beforeCount = transcriber.history.count
            if !wasEnabled {
                transcriber.enabled = true
            }
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            let partial = transcriber.livePartial
            let newCount = max(0, transcriber.history.count - beforeCount)
            let newEntries = transcriber.history.prefix(newCount).map(\.text)
            if stopAfter && !wasEnabled {
                transcriber.enabled = false
            }
            return ([
                "ok": transcriber.active || !partial.isEmpty || !newEntries.isEmpty,
                "duration_seconds": duration,
                "active": transcriber.active,
                "status": transcriber.statusNote as Any,
                "live_partial": partial,
                "captured_segments": Array(newEntries.reversed())
            ], false)

        case "list_relays":
            router.refresh()
            let halDir = "/Library/Audio/Plug-Ins/HAL"
            let fm = FileManager.default
            var relays: [[String: Any]] = []
            for slot in 1...12 {
                let name = String(format: "RelayMic%02d", slot)
                let expectedID = String(format: "com.phygineer.relaymatrix.virtual.%02d", slot)
                let path = "\(halDir)/\(name).driver"
                let plist = "\(path)/Contents/Info.plist"
                if fm.fileExists(atPath: plist),
                   let dict = NSDictionary(contentsOfFile: plist),
                   let id = dict["CFBundleIdentifier"] as? String,
                   id == expectedID {
                    let live = router.devices.first { $0.virtual && $0.name.hasPrefix(name) }
                    relays.append([
                        "slot": slot,
                        "name": live?.name ?? "\(name) 2ch",
                        "bundle_id": id,
                        "active": live != nil,
                        "sample_rate": live?.rate ?? 0
                    ])
                }
            }
            return (["installed_count": relays.count, "max_slots": 12, "relays": relays], false)

        default:
            return (["error": "Unknown tool: \(name)"], true)
        }
    }

    private func findSource(_ query: String, in router: RouterModel) -> Source? {
        router.sources.first {
            $0.id.uuidString.caseInsensitiveCompare(query) == .orderedSame
                || $0.key == query
                || $0.name.caseInsensitiveCompare(query) == .orderedSame
                || $0.name.localizedCaseInsensitiveContains(query)
        }
    }

    private func findDestination(_ query: String, in router: RouterModel) -> Destination? {
        router.destinations.first {
            $0.id.uuidString.caseInsensitiveCompare(query) == .orderedSame
                || $0.uid == query
                || $0.name.caseInsensitiveCompare(query) == .orderedSame
                || $0.name.localizedCaseInsensitiveContains(query)
        }
    }

    private func serializePatch(_ router: RouterModel) -> [String: Any] {
        let srcs: [[String: Any]] = router.sources.map { s in
            ["id": s.id.uuidString, "key": s.key, "name": s.name, "kind": s.kind.rawValue, "mute_original": s.muteOriginal, "present": router.isPresent(s)]
        }
        let dests: [[String: Any]] = router.destinations.map { d in
            [
                "id": d.id.uuidString,
                "uid": d.uid,
                "name": d.name,
                "master": d.master,
                "muted": d.muted,
                "excluded_source": d.excludedSource?.uuidString as Any,
                "present": router.isPresent(d)
            ]
        }
        var routes: [[String: Any]] = []
        for s in router.sources {
            for d in router.destinations {
                let send = router.send(s, d)
                let blocked = router.blocked(s, d)
                if send.enabled || blocked {
                    routes.append([
                        "source": s.name,
                        "destination": d.name,
                        "enabled": send.enabled && !blocked,
                        "level": send.level,
                        "blocked": blocked
                    ])
                }
            }
        }
        return ["sources": srcs, "destinations": dests, "routes": routes]
    }

    // MARK: - Tool Schemas

    private var toolSchemas: [[String: Any]] {
        [
            schema("get_status", "Get Relay Matrix live state, active send count, XRuns, and status message.", props: [:]),
            schema("refresh_endpoints", "Rescan connected Core Audio devices and running audio applications.", props: [:]),
            schema("list_endpoints", "List all available Core Audio input/output devices, virtual mics, and active audio apps.", props: [:]),
            schema("get_patch", "Get the current Relay Matrix patch (sources, destinations, active sends, and mix-minus exclusions).", props: [:]),
            schema("add_source", "Add an input device or audio application to the patch (when routing is stopped).", props: [
                "name": ["type": "string", "description": "Device or app name (substring match supported)"],
                "key": ["type": "string", "description": "Optional exact Core Audio UID or app bundle ID"],
                "kind": ["type": "string", "enum": ["device", "application"], "description": "Optional filter"],
                "mute_original": ["type": "boolean", "description": "Mute app direct playback (default true)"]
            ]),
            schema("remove_source", "Remove a source from the patch by name, key, or ID.", props: [
                "name": ["type": "string", "description": "Source name, key, or UUID"]
            ], required: ["name"]),
            schema("add_destination", "Add an output device or virtual microphone to the patch (when routing is stopped).", props: [
                "name": ["type": "string", "description": "Output device name (substring match supported)"],
                "uid": ["type": "string", "description": "Optional exact Core Audio device UID"]
            ]),
            schema("remove_destination", "Remove a destination from the patch by name, UID, or ID.", props: [
                "name": ["type": "string", "description": "Destination name, UID, or UUID"]
            ], required: ["name"]),
            schema("set_send", "Enable/disable or set volume (0.0-1.0) for a route from a source to a destination.", props: [
                "source": ["type": "string", "description": "Source name, key, or UUID"],
                "destination": ["type": "string", "description": "Destination name, UID, or UUID"],
                "enabled": ["type": "boolean", "description": "Turn the send on or off"],
                "level": ["type": "number", "description": "Send gain from 0.0 to 1.0"]
            ], required: ["source", "destination"]),
            schema("set_destination_master", "Set master volume (0.0-1.0) and/or mute state for a destination.", props: [
                "destination": ["type": "string", "description": "Destination name, UID, or UUID"],
                "level": ["type": "number", "description": "Master level from 0.0 to 1.0"],
                "muted": ["type": "boolean", "description": "Mute or unmute destination"]
            ], required: ["destination"]),
            schema("set_source_muted", "Mute or unmute an input source across all output destinations (works live).", props: [
                "source": ["type": "string", "description": "Source name, key, or UUID"],
                "muted": ["type": "boolean", "description": "True to mute, false to unmute (omit to toggle)"]
            ], required: ["source"]),
            schema("toggle_mute_all", "Mute or unmute all input sources across every output destination.", props: [:]),
            schema("set_mix_minus", "Set or clear the mix-minus excluded source on a destination.", props: [
                "destination": ["type": "string", "description": "Destination name, UID, or UUID"],
                "exclude_source": ["type": "string", "description": "Source name/ID to exclude, or empty to clear"]
            ], required: ["destination"]),
            schema("clear_sends", "Disable all active sends in the matrix.", props: [:]),
            schema("reset_patch", "Remove all sources, destinations, and sends (when routing is stopped).", props: [:]),
            schema("start_routing", "Start live audio routing with the current patch.", props: [:]),
            schema("stop_routing", "Stop live audio routing.", props: [:]),
            schema("toggle_pause", "Pause or resume live audio routing while keeping the audio graph warm.", props: [
                "paused": ["type": "boolean", "description": "Optional explicit paused state (omit to toggle)"]
            ]),
            schema("get_recording_status", "Get current WAV recording state (idle/recording/paused), duration, target bus, and last saved file path.", props: [:]),
            schema("start_recording", "Start recording a stereo 16-bit WAV file to ~/Music/Relay Matrix (defaults to All Sources group mix).", props: [
                "sources": ["type": "array", "items": ["type": "string"], "description": "Optional list of source names/keys for a custom group or single-source recording"],
                "destination": ["type": "string", "description": "Optional output bus name/UID to record instead of a source group"]
            ]),
            schema("pause_recording", "Pause the active WAV recording without closing the file.", props: [:]),
            schema("resume_recording", "Resume a paused WAV recording.", props: [:]),
            schema("stop_recording", "Stop and finalize the WAV recording, returning the saved file path.", props: [:]),
            schema("get_activity_log", "Read recent Relay Matrix activity log events.", props: [
                "category": ["type": "string", "enum": ["Routing", "Devices", "MCP", "Errors"], "description": "Optional category filter"],
                "limit": ["type": "integer", "description": "Maximum events to return (default 50)"]
            ]),
            schema("clear_activity_log", "Clear the in-app activity event log.", props: [:]),
            schema("set_transcription", "Enable or disable on-device speech transcription.", props: [
                "enabled": ["type": "boolean", "description": "True to start on-device transcription, false to stop"]
            ], required: ["enabled"]),
            schema("get_transcription", "Get live on-device transcription status, current partial text, and recent history.", props: [
                "limit": ["type": "integer", "description": "Maximum transcript entries to return (default 25)"]
            ]),
            schema("clear_transcription", "Clear the local transcription history.", props: [:]),
            schema("listen_and_transcribe", "Enable on-device transcription, listen for a duration (1-30s), and return captured speech.", props: [
                "duration_seconds": ["type": "number", "description": "Seconds to listen (1-30, default 5)"],
                "stop_after": ["type": "boolean", "description": "Stop transcription after listening if it was previously off (default false)"]
            ]),
            schema("list_relays", "List installed RelayMic virtual HAL drivers and whether they are active in Core Audio.", props: [:])
        ]
    }

    private func schema(_ name: String, _ description: String, props: [String: Any], required: [String] = []) -> [String: Any] {
        var input: [String: Any] = ["type": "object", "properties": props]
        if !required.isEmpty { input["required"] = required }
        return ["name": name, "description": description, "inputSchema": input]
    }

    private func rpcResult(id: Any?, result: Any) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result]
    }

    private func rpcError(id: Any?, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]]
    }

    private func jsonData(_ obj: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
    }
}

#endif
