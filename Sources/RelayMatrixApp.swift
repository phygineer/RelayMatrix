import Foundation
import SwiftUI
import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers

private typealias ViewState<Value> = SwiftUI.State<Value>

private let sourceColumnWidth: CGFloat = 224
private let destinationColumnWidth: CGFloat = 188
private let destinationHeaderHeight: CGFloat = 132
private let rowHeight: CGFloat = 78

@main
@MainActor
struct RelayMatrixApp: App {
    @StateObject private var router: RouterModel
    @StateObject private var activityLog: ActivityLog
    @StateObject private var transcriber: LiveTranscriber
    #if ENABLE_MCP
    @StateObject private var mcpServer: LocalMCPServer
    #endif

    init() {
        let model = RouterModel()
        let log = ActivityLog()
        let trans = LiveTranscriber(router: model, log: log)
        model.onEvent = { cat, msg in
            let category: EventCategory
            switch cat {
            case "device": category = .device
            case "mcp": category = .mcp
            case "error": category = .error
            default: category = .routing
            }
            log.record(category, msg)
        }
        log.record(.routing, "Relay Matrix ready")

        _router = StateObject(wrappedValue: model)
        _activityLog = StateObject(wrappedValue: log)
        _transcriber = StateObject(wrappedValue: trans)
        #if ENABLE_MCP
        let server = LocalMCPServer(router: model, activityLog: log, transcriber: trans)
        server.onLog = { msg in log.record(.mcp, msg) }
        _mcpServer = StateObject(wrappedValue: server)
        #endif
    }

    var body: some Scene {
        Window("Relay Matrix", id: "main") {
            #if ENABLE_MCP
            Workspace(router: router, activityLog: activityLog, transcriber: transcriber, mcpServer: mcpServer)
                .frame(minWidth: 860, minHeight: 540)
                .onDisappear { router.stop(); transcriber.stop(); mcpServer.stop() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    router.stop()
                    transcriber.stop()
                    mcpServer.stop()
                }
            #else
            Workspace(router: router, activityLog: activityLog, transcriber: transcriber)
                .frame(minWidth: 860, minHeight: 540)
                .onDisappear { router.stop(); transcriber.stop() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    router.stop()
                    transcriber.stop()
                }
            #endif
        }
        .defaultSize(width: 1160, height: 740)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            CommandMenu("Routing") {
                Button(router.running || router.starting ? "Stop Routing" : "Start Routing") {
                    if router.running || router.starting { router.stop() }
                    else { Task { await router.start() } }
                }
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(router.editable && router.activeSendCount == 0)

                Button(router.paused ? "Resume Audio" : "Pause Audio") {
                    router.togglePause()
                }
                .keyboardShortcut("p", modifiers: [.command])
                .disabled(!router.running)

                Button("Stop Audio") { router.stop() }
                    .keyboardShortcut(".", modifiers: [.command])

                Divider()

                Button(router.recordingState == .idle ? "Start Recording" : "Stop Recording") {
                    if router.recordingState == .idle { router.startRecording() }
                    else { router.stopRecording() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!router.running)

                Button(router.recordingState == .paused ? "Resume Recording" : "Pause Recording") {
                    router.toggleRecordingPause()
                }
                .disabled(router.recordingState == .idle)

                Divider()

                Button("Refresh Devices & Apps") { router.refresh() }
                    .keyboardShortcut("r", modifiers: [.command])

                Button("Clear All Sends") { router.clearSends() }
                    .disabled(router.activeSendCount == 0)
            }
        }

        // Live macOS Menu Bar Mini-Widget
        MenuBarExtra {
            MenuBarWidgetView(router: router, transcriber: transcriber)
        } label: {
            Image(systemName: router.running ? "point.3.filled.connected.trianglepath.dotted" : "point.3.connected.trianglepath.dotted")
                .symbolRenderingMode(.palette)
                .foregroundStyle(router.paused ? Color.orange : router.running ? Color.green : Color.primary)
        }
        .menuBarExtraStyle(.window)
    }
}

private enum WorkspaceMode: String, CaseIterable, Identifiable {
    case matrix = "Matrix"
    case appPatch = "Apps"
    case activity = "Activity"
    case relays = "Relays"
    case setup = "Setup"
    var id: String { rawValue }
}

@MainActor
final class PermissionsModel: ObservableObject {
    @Published private(set) var micStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published var appAudioVerified = false
    @Published var appAudioNote: String?

    var needsAttention: Bool { micStatus != .authorized }

    func refresh() {
        micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    }

    func requestMicrophone() async {
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        refresh()
    }

    func verifyAppAudio(router: RouterModel) {
        router.refresh()
        guard let proc = router.processes.first else {
            appAudioNote = "Play audio in any app first, or open System Settings to enable Relay Matrix."
            return
        }
        do {
            let tap = try ProcessTap(name: "Permission Check", processes: proc.objects, mute: false)
            _ = tap
            appAudioVerified = true
            appAudioNote = "System Audio Recording prompt triggered / verified."
        } catch {
            appAudioVerified = false
            appAudioNote = error.localizedDescription
        }
    }

    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func openSystemAudioSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
        }
    }
}

@MainActor
struct Workspace: View {
    @ObservedObject var router: RouterModel
    @ObservedObject var activityLog: ActivityLog
    @ObservedObject var transcriber: LiveTranscriber
    #if ENABLE_MCP
    @ObservedObject var mcpServer: LocalMCPServer
    #endif
    @StateObject private var permissions = PermissionsModel()
    @StateObject private var relayManager = RelayDriverManager()
    @ViewState private var mode: WorkspaceMode = .matrix
    @ViewState private var columnVisibility: NavigationSplitViewVisibility = .all
    @ViewState private var bannerDismissed = false
    @ViewState private var confirmPair = false
    @ViewState private var confirmReset = false
    private let timer = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            EndpointSidebar(router: router, openRelays: { mode = .relays })
                .navigationSplitViewColumnWidth(min: 250, ideal: 280, max: 340)
        } detail: {
            VStack(spacing: 0) {
                if permissions.needsAttention && !bannerDismissed && mode != .setup {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .foregroundStyle(.orange)
                        Text("Microphone permission is needed before routing hardware inputs.")
                            .font(.system(size: 12))
                        Spacer()
                        Button("Grant Now") {
                            Task { await permissions.requestMicrophone() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        Button("Open Setup") {
                            mode = .setup
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button {
                            bannerDismissed = true
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Dismiss")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.10))
                    Divider()
                }

                switch mode {
                case .appPatch:
                    AppPatchView(router: router)
                case .activity:
                    #if ENABLE_MCP
                    ActivityPanelView(router: router, log: activityLog, transcriber: transcriber, mcp: mcpServer, openSetup: { mode = .setup })
                    #else
                    ActivityPanelView(router: router, log: activityLog, transcriber: transcriber, openSetup: { mode = .setup })
                    #endif
                case .relays:
                    RelayManagerView(router: router, manager: relayManager)
                case .setup:
                    #if ENABLE_MCP
                    SetupPermissionsView(router: router, permissions: permissions, mcp: mcpServer, openRelays: { mode = .relays })
                    #else
                    SetupPermissionsView(router: router, permissions: permissions, openRelays: { mode = .relays })
                    #endif
                case .matrix:
                    if router.sources.isEmpty || router.destinations.isEmpty {
                        EmptyPatchView(router: router, showSidebar: { columnVisibility = .all }, openAppPatch: { mode = .appPatch })
                    } else {
                        MatrixView(router: router)
                    }
                }
                Divider()
                #if ENABLE_MCP
                StatusBar(router: router, mcpRunning: mcpServer.running, mcpPort: mcpServer.port, openMCP: { mode = .setup })
                #else
                StatusBar(router: router)
                #endif
            }
            .background(Color(nsColor: .underPageBackgroundColor))
        }
        .navigationTitle("Relay Matrix")
        .navigationSubtitle(subtitleText)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("View Mode", selection: $mode) {
                    ForEach(WorkspaceMode.allCases) { m in
                        Text(m == .setup && permissions.needsAttention ? "Setup •" : m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Switch between Matrix, Apps, Relays, and Setup")
            }
            ToolbarItem(placement: .status) {
                StatusPill(running: router.running, starting: router.starting, paused: router.paused)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if router.canPair {
                    Button {
                        confirmPair = true
                    } label: {
                        Label("Auto Mix-Minus", systemImage: "wand.and.stars")
                    }
                    .help("Automatically configure mix-minus for your two apps, mic, and monitor")
                }

                Button {
                    router.refresh()
                    permissions.refresh()
                    relayManager.refresh()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Rescan connected audio devices, running apps, and relays (⌘R)")

                Menu {
                    Button("Clear All Sends", role: .destructive) { router.clearSends() }
                        .disabled(router.activeSendCount == 0)
                    Button("Reset Patch…", role: .destructive) { confirmReset = true }
                        .disabled(!router.editable || (router.sources.isEmpty && router.destinations.isEmpty))
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
                .help("Patch actions")

                if router.running {
                    if router.recordingState == .idle {
                        Button {
                            router.startRecording()
                        } label: {
                            Label("Record", systemImage: "record.circle")
                                .foregroundStyle(.red)
                        }
                        .help("Start stereo WAV recording (⇧⌘R)")
                    } else {
                        Button {
                            router.toggleRecordingPause()
                        } label: {
                            Label(
                                router.recordingState == .paused ? "Resume Rec" : "Pause Rec",
                                systemImage: router.recordingState == .paused ? "play.circle" : "pause.circle"
                            )
                            .foregroundStyle(.orange)
                        }
                        .help(router.recordingState == .paused ? "Resume recording" : "Pause recording")

                        Button {
                            router.stopRecording()
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(router.recordingState == .paused ? Color.orange : Color.red)
                                    .frame(width: 7, height: 7)
                                Text(formatDuration(router.recordingDuration))
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                Image(systemName: "stop.fill")
                                    .font(.system(size: 9))
                            }
                            .foregroundStyle(router.recordingState == .paused ? Color.orange : Color.red)
                        }
                        .help("Stop and save WAV recording (⇧⌘R)")
                    }

                    Button {
                        router.togglePause()
                    } label: {
                        Label(
                            router.paused ? "Resume" : "Pause",
                            systemImage: router.paused ? "play.circle.fill" : "pause.circle.fill"
                        )
                    }
                    .buttonStyle(.bordered)
                    .tint(router.paused ? .green : .orange)
                    .help(router.paused ? "Resume audio routing (⌘P)" : "Pause audio routing without disconnecting (⌘P)")
                }

                Button {
                    if router.running || router.starting {
                        router.stop()
                    } else {
                        Task { await router.start() }
                    }
                } label: {
                    Label(
                        router.running || router.starting ? "Stop" : "Start Routing",
                        systemImage: router.running || router.starting ? "stop.fill" : "play.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(router.running || router.starting ? .red : .green)
                .disabled(router.editable && router.activeSendCount == 0)
                .help(router.running || router.starting ? "Stop audio routing (⌘.)" : "Start audio routing (⌘↩)")
            }
        }
        .onReceive(timer) { _ in router.meterTick() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
            relayManager.refresh()
        }
        .onAppear {
            permissions.refresh()
            relayManager.refresh()
        }
        .alert(
            "Audio Routing",
            isPresented: Binding(get: { router.error != nil }, set: { if !$0 { router.error = nil } })
        ) {
            Button("OK", role: .cancel) { router.error = nil }
        } message: {
            Text(router.error ?? "")
        }
        .confirmationDialog("Apply Mix-Minus?", isPresented: $confirmPair, titleVisibility: .visible) {
            Button("Apply Mix-Minus") { router.pairApplications() }
            Button("Cancel", role: .cancel) {}
        } message: {
            if router.canPair {
                Text("Select \(router.destinations[0].name) in \(router.sources[1].name) and \(router.destinations[1].name) in \(router.sources[2].name). Both apps will also route to \(router.destinations[2].name).")
            }
        }
        .confirmationDialog("Reset Patch?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset Patch", role: .destructive) { router.resetPatch() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes all sources, destinations, and sends from this patch. Installed audio devices are not changed.")
        }
    }

    private var subtitleText: String {
        if router.paused {
            return "Paused · \(router.activeSendCount) send\(router.activeSendCount == 1 ? "" : "s") muted"
        }
        if router.running {
            return "\(router.activeSendCount) active send\(router.activeSendCount == 1 ? "" : "s")"
        }
        return "\(router.sources.count) input\(router.sources.count == 1 ? "" : "s") · \(router.destinations.count) output\(router.destinations.count == 1 ? "" : "s")"
    }
}

// MARK: - Status Pill

private struct StatusPill: View {
    let running: Bool
    let starting: Bool
    let paused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(running || starting ? .primary : .secondary)
        }
        .padding(.horizontal, 6)
        .fixedSize()
    }

    private var dotColor: Color {
        if starting || paused { return .orange }
        if running { return .green }
        return .secondary
    }

    private var label: String {
        if starting { return "Preparing" }
        if paused { return "Paused" }
        if running { return "Live" }
        return "Offline"
    }
}

// MARK: - Sidebar (One-Click Input & Output Picker)

@MainActor
private struct EndpointSidebar: View {
    @ObservedObject var router: RouterModel
    let openRelays: () -> Void
    @ViewState private var search = ""
    @ViewState private var showSystemProcesses = false

    private func matches(_ text: String) -> Bool {
        search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || text.localizedCaseInsensitiveContains(search)
    }

    private var inputDevices: [HardwareDevice] {
        router.devices.filter { $0.inputs > 0 && matches($0.name + " " + $0.uid) }
    }

    private var outputDevices: [HardwareDevice] {
        router.devices.filter { $0.outputs > 0 && matches($0.name + " " + $0.uid) }
    }

    private var appSources: [AudioProcessGroup] {
        router.processes.filter { proc in
            let isAdded = router.sources.contains { $0.kind == .application && $0.key == proc.id }
            let isSystem = proc.id.hasPrefix("com.apple.") && appIcon(for: proc.pids) == nil
            if isSystem && !showSystemProcesses && !isAdded && search.isEmpty { return false }
            return matches(proc.name + " " + proc.detail)
        }
    }

    private var missingSources: [Source] {
        router.sources.filter { !router.isPresent($0) && matches($0.name) }
    }

    private var missingDestinations: [Destination] {
        router.destinations.filter { !router.isPresent($0) && matches($0.name) }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Compact native search field
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 12))
                TextField("Filter devices & apps", text: $search)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !search.isEmpty {
                    Button { search = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color(nsColor: .separatorColor).opacity(0.6)))
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            if !router.editable {
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10))
                    Text("Stop routing to change inputs or outputs")
                        .font(.system(size: 11))
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.10))
            }

            List {
                Section {
                    if inputDevices.isEmpty {
                        Text("No matching input devices")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(inputDevices) { device in
                            let existing = router.sources.first { $0.kind == .device && $0.key == device.uid }
                            SidebarRow(
                                icon: device.virtual ? "mic.and.signal.meter" : "mic.fill",
                                iconColor: .indigo,
                                appIcon: nil,
                                title: device.name,
                                subtitle: "\(formatRate(device.rate)) · \(device.inputs) ch" + (device.virtual ? " · Virtual" : ""),
                                selected: existing != nil,
                                enabled: router.editable && (existing != nil || router.sources.count < 12)
                            ) {
                                if let existing { router.removeSource(existing) }
                                else { router.add(device) }
                            }
                        }
                    }
                } header: {
                    SidebarSectionHeader(title: "Input Devices", count: router.sources.filter { $0.kind == .device }.count)
                }

                Section {
                    if appSources.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("No active audio apps")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("Play audio in an app, then click Refresh.")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                    } else {
                        ForEach(appSources) { proc in
                            let existing = router.sources.first { $0.kind == .application && $0.key == proc.id }
                            SidebarRow(
                                icon: "waveform",
                                iconColor: .purple,
                                appIcon: appIcon(for: proc.pids, bundleID: proc.id),
                                title: proc.name,
                                subtitle: "Application audio",
                                selected: existing != nil,
                                enabled: router.editable && (existing != nil || router.sources.count < 12)
                            ) {
                                if let existing { router.removeSource(existing) }
                                else { router.add(proc, mute: true) }
                            }
                        }
                    }
                } header: {
                    HStack {
                        SidebarSectionHeader(title: "App Audio", count: router.sources.filter { $0.kind == .application }.count)
                        Button {
                            showSystemProcesses.toggle()
                        } label: {
                            Image(systemName: showSystemProcesses ? "eye.fill" : "eye.slash")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(showSystemProcesses ? "Hide macOS system audio daemons" : "Show macOS system audio daemons")
                    }
                }

                Section {
                    if outputDevices.isEmpty {
                        Text("No matching output devices")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(outputDevices) { device in
                            let existing = router.destinations.first { $0.uid == device.uid }
                            SidebarRow(
                                icon: device.virtual ? "mic.and.signal.meter.fill" : "speaker.wave.2.fill",
                                iconColor: device.virtual ? .teal : .blue,
                                appIcon: nil,
                                title: device.name,
                                subtitle: "\(formatRate(device.rate)) · \(device.outputs) ch" + (device.virtual ? " · Virtual Mic" : ""),
                                selected: existing != nil,
                                enabled: router.editable && (existing != nil || router.destinations.count < 12)
                            ) {
                                if let existing { router.removeDestination(existing) }
                                else { router.addDestination(device) }
                            }
                        }
                    }
                } header: {
                    SidebarSectionHeader(title: "Output Destinations", count: router.destinations.count)
                }

                if !missingSources.isEmpty || !missingDestinations.isEmpty {
                    Section("Unavailable in Patch") {
                        ForEach(missingSources) { src in
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .font(.caption)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(src.name).font(.callout).lineLimit(1)
                                    Text("Saved input · not connected").font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button { router.removeSource(src) } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .disabled(!router.editable)
                            }
                        }
                        ForEach(missingDestinations) { dest in
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .font(.caption)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(dest.name).font(.callout).lineLimit(1)
                                    Text("Saved output · not connected").font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button { router.removeDestination(dest) } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .disabled(!router.editable)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)

            Divider()
            HStack {
                Image(systemName: "mic.and.signal.meter")
                    .font(.caption)
                    .foregroundStyle(.teal)
                Text("\(router.virtualCount) virtual mic\(router.virtualCount == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Manage…") { openRelays() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }
}

private struct SidebarSectionHeader: View {
    let title: String
    let count: Int

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            if count > 0 {
                Text("\(count)")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.accentColor.opacity(0.16), in: Capsule())
                    .foregroundStyle(Color.accentColor)
            }
        }
    }
}

private struct SidebarRow: View {
    let icon: String
    let iconColor: Color
    let appIcon: NSImage?
    let title: String
    let subtitle: String
    let selected: Bool
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                if let appIcon {
                    Image(nsImage: appIcon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 20, height: 20)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(selected ? iconColor : .secondary)
                        .frame(width: 20, height: 20)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Image(systemName: selected ? "checkmark.circle.fill" : "plus.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.55))
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.6)
    }
}

// MARK: - Empty Patch Onboarding

@MainActor
private struct EmptyPatchView: View {
    @ObservedObject var router: RouterModel
    let showSidebar: () -> Void
    let openAppPatch: () -> Void

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            VStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(Color.accentColor)
                Text("Build Your Audio Patch")
                    .font(.title2.weight(.semibold))
                Text("Select input sources and output destinations in the sidebar to build your routing matrix.\nEach output column receives its own independent mix.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }

            HStack(spacing: 14) {
                StepCard(
                    step: "1",
                    title: "Inputs",
                    detail: "Mics & running apps",
                    count: router.sources.count,
                    done: !router.sources.isEmpty,
                    color: .indigo
                )
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                StepCard(
                    step: "2",
                    title: "Outputs",
                    detail: "Speakers & virtual mics",
                    count: router.destinations.count,
                    done: !router.destinations.isEmpty,
                    color: .teal
                )
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                StepCard(
                    step: "3",
                    title: "Route",
                    detail: "Enable sends & start",
                    count: router.activeSendCount,
                    done: router.activeSendCount > 0,
                    color: .green
                )
            }

            HStack(spacing: 10) {
                Button {
                    router.refresh()
                    showSidebar()
                } label: {
                    Label("Pick Devices in Sidebar", systemImage: "sidebar.left")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button {
                    router.refresh()
                    openAppPatch()
                } label: {
                    Label("Open App Picker", systemImage: "app.badge")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }
}

private struct StepCard: View {
    let step: String
    let title: String
    let detail: String
    let count: Int
    let done: Bool
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(step)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .frame(width: 22, height: 22)
                    .background((done ? color : Color.secondary).opacity(0.15), in: Circle())
                    .foregroundStyle(done ? color : .secondary)
                Spacer()
                if done {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(color)
                } else {
                    Text("\(count)")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            Text(title)
                .font(.headline)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 162, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(done ? color.opacity(0.4) : Color(nsColor: .separatorColor).opacity(0.5))
        )
    }
}

// MARK: - In-App Application Picker & Plugboard

@MainActor
private struct AppPatchView: View {
    @ObservedObject var router: RouterModel
    @ViewState private var selectedAppKey: String?

    private struct AppChoice: Identifiable {
        let key: String
        let name: String
        let process: AudioProcessGroup?
        let source: Source?
        var id: String { key }
    }

    private var appChoices: [AppChoice] {
        var byKey: [String: AppChoice] = [:]
        for proc in router.processes {
            let src = router.sources.first { $0.kind == .application && $0.key == proc.id }
            byKey[proc.id] = AppChoice(key: proc.id, name: proc.name, process: proc, source: src)
        }
        for src in router.sources where src.kind == .application && byKey[src.key] == nil {
            byKey[src.key] = AppChoice(key: src.key, name: src.name, process: nil, source: src)
        }
        return byKey.values.sorted { lhs, rhs in
            if (lhs.source != nil) != (rhs.source != nil) { return lhs.source != nil }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private var activeApp: AppChoice? {
        if let key = selectedAppKey, let found = appChoices.first(where: { $0.key == key }) {
            return found
        }
        return appChoices.first
    }

    private var virtualOutputDevices: [HardwareDevice] {
        router.devices.filter { $0.virtual && $0.outputs > 0 }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Top Application Picker Strip
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Application Picker")
                                .font(.headline)
                            Text("Select an app to plug inputs into its virtual mic, route its audio out, or pause/enable its sends.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            router.refresh()
                        } label: {
                            Label("Scan Apps", systemImage: "arrow.clockwise")
                        }
                        .controlSize(.small)
                    }

                    if appChoices.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "waveform.slash")
                                .foregroundStyle(.secondary)
                            Text("No active audio applications detected. Start playing or capturing audio in an app (e.g., ChatGPT, Grok, Chrome, Zoom), then click Scan Apps.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5)))
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(appChoices) { app in
                                    let isSelected = activeApp?.key == app.key
                                    Button {
                                        selectedAppKey = app.key
                                    } label: {
                                        HStack(spacing: 8) {
                                            if let proc = app.process, let icon = appIcon(for: proc.pids, bundleID: proc.id) {
                                                Image(nsImage: icon)
                                                    .resizable()
                                                    .aspectRatio(contentMode: .fit)
                                                    .frame(width: 22, height: 22)
                                            } else {
                                                Image(systemName: "app.fill")
                                                    .font(.system(size: 16))
                                                    .foregroundStyle(.purple)
                                                    .frame(width: 22, height: 22)
                                            }

                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(app.name)
                                                    .font(.system(size: 12.5, weight: .semibold))
                                                    .lineLimit(1)
                                                Text(app.source != nil ? "Plugged in" : "Not patched")
                                                    .font(.system(size: 10))
                                                    .foregroundStyle(app.source != nil ? Color.green : Color.secondary)
                                            }

                                            if app.source != nil {
                                                Circle()
                                                    .fill(Color.green)
                                                    .frame(width: 6, height: 6)
                                            }
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(
                                            isSelected ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor),
                                            in: RoundedRectangle(cornerRadius: 10)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10)
                                                .strokeBorder(isSelected ? Color.accentColor : Color(nsColor: .separatorColor).opacity(0.5), lineWidth: isSelected ? 1.5 : 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }

                if let app = activeApp {
                    appControlHeader(app)

                    HStack(alignment: .top, spacing: 16) {
                        appInputPlugboard(app)
                        appOutputPlugboard(app)
                    }
                }
            }
            .padding(20)
        }
        .onAppear {
            if selectedAppKey == nil { selectedAppKey = appChoices.first?.key }
        }
    }

    @ViewBuilder
    private func appControlHeader(_ app: AppChoice) -> some View {
        let sourceIndex = app.source.flatMap { s in router.sources.firstIndex(where: { $0.id == s.id }) }
        let enabledSendCount = app.source.map { s in
            router.destinations.filter { d in !router.blocked(s, d) && router.send(s, d).enabled }.count
        } ?? 0

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if let proc = app.process, let icon = appIcon(for: proc.pids, bundleID: proc.id) {
                    Image(nsImage: icon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 36, height: 36)
                } else {
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.purple)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name)
                        .font(.title3.weight(.semibold))
                    Text(app.process != nil ? "Active audio process" : "Saved in patch · currently idle")
                        .font(.caption)
                        .foregroundStyle(app.process != nil ? Color.secondary : Color.orange)
                }

                Spacer()

                // Quick actions: Plug In / Plug Out, Enable/Disable Sends, Pause/Resume
                if let source = app.source {
                    if router.destinations.count > 0 {
                        Button {
                            let shouldEnable = enabledSendCount == 0
                            for d in router.destinations where !router.blocked(source, d) {
                                router.setSend(source, d, enabled: shouldEnable)
                            }
                        } label: {
                            Label(
                                enabledSendCount > 0 ? "Disable All Sends" : "Enable All Sends",
                                systemImage: enabledSendCount > 0 ? "speaker.slash" : "speaker.wave.2"
                            )
                        }
                        .buttonStyle(.bordered)
                    }

                    if router.running {
                        Button {
                            router.togglePause()
                        } label: {
                            Label(router.paused ? "Resume" : "Pause", systemImage: router.paused ? "play.fill" : "pause.fill")
                        }
                        .buttonStyle(.bordered)
                        .tint(router.paused ? .green : .orange)
                    }

                    Button(role: .destructive) {
                        router.removeSource(source)
                    } label: {
                        Label("Plug Out", systemImage: "eject.fill")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!router.editable)
                    .help(router.editable ? "Remove this app from the patch" : "Stop routing to plug out apps")
                } else if let proc = app.process {
                    Button {
                        router.add(proc, mute: true)
                    } label: {
                        Label("Plug In App", systemImage: "cable.connector")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!router.editable || router.sources.count >= 12)
                    .help(router.editable ? "Add this app to your audio patch" : "Stop routing to add apps")
                }
            }

            if let source = app.source {
                HStack(spacing: 16) {
                    LevelMeter(
                        value: sourceIndex.flatMap { $0 < router.inputPeaks.count ? router.inputPeaks[$0] : nil } ?? 0,
                        tint: .indigo
                    )
                    .frame(maxWidth: 260)

                    Toggle("Mute direct playback (recommended)", isOn: Binding(
                        get: { source.muteOriginal },
                        set: { router.setMuteOriginal(source, $0) }
                    ))
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .disabled(!router.editable)

                    Spacer()
                }
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor).opacity(0.55)))
    }

    @ViewBuilder
    private func appInputPlugboard(_ app: AppChoice) -> some View {
        // Virtual mic assigned to this app (either via mix-minus exclusion or first virtual destination)
        let assignedDest = app.source.flatMap { src in
            router.destinations.first { $0.excludedSource == src.id }
        }

        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("Audio Input Into \(app.name)", systemImage: "mic.and.signal.meter.fill")
                        .font(.headline)
                        .foregroundStyle(.teal)
                    Spacer()
                }

                Text("Pick which virtual mic \(app.name) listens to. Mix-minus is enabled automatically so it never hears itself.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if virtualOutputDevices.isEmpty {
                    Text("No virtual microphones installed yet. Open Virtual Mics in the toolbar to install RelayMic01 & RelayMic02.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    HStack(spacing: 8) {
                        Text("Virtual Mic:")
                            .font(.callout.weight(.medium))
                        Picker("Virtual Mic", selection: Binding<String?>(
                            get: { assignedDest?.uid },
                            set: { newUID in
                                guard let src = app.source else { return }
                                // Clear previous exclusion for this app
                                for d in router.destinations where d.excludedSource == src.id {
                                    router.exclude(nil, from: d)
                                }
                                guard let uid = newUID else { return }
                                if let existing = router.destinations.first(where: { $0.uid == uid }) {
                                    router.exclude(src.id, from: existing)
                                } else if router.editable, let dev = virtualOutputDevices.first(where: { $0.uid == uid }) {
                                    router.addDestination(dev)
                                    if let added = router.destinations.first(where: { $0.uid == uid }) {
                                        router.exclude(src.id, from: added)
                                    }
                                }
                            }
                        )) {
                            Text("None").tag(String?.none)
                            ForEach(virtualOutputDevices) { dev in
                                Text(dev.name).tag(Optional(dev.uid))
                            }
                        }
                        .labelsHidden()
                        .disabled(app.source == nil)
                    }

                    if let dest = assignedDest {
                        Divider()
                        Text("Plug sources into \(dest.name):")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        let feedableSources = router.sources.filter { $0.id != app.source?.id }
                        if feedableSources.isEmpty {
                            Text("Add a microphone or another app in the sidebar to plug it into \(dest.name).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            VStack(spacing: 8) {
                                ForEach(feedableSources) { src in
                                    let send = router.send(src, dest)
                                    let blocked = router.blocked(src, dest)
                                    HStack(spacing: 8) {
                                        Toggle(isOn: Binding(
                                            get: { send.enabled && !blocked },
                                            set: { router.setSend(src, dest, enabled: $0) }
                                        )) {
                                            Text(src.name)
                                                .font(.callout)
                                                .lineLimit(1)
                                        }
                                        .toggleStyle(.switch)
                                        .controlSize(.small)
                                        .disabled(blocked)
                                        .frame(width: 155, alignment: .leading)

                                        Slider(
                                            value: Binding(
                                                get: { send.level },
                                                set: { router.setSend(src, dest, level: $0) }
                                            ),
                                            in: 0...1
                                        )
                                        .controlSize(.small)
                                        .disabled(!send.enabled || blocked)

                                        Text("\(Int(send.level * 100))%")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(send.enabled ? Color.primary : Color.secondary)
                                            .frame(width: 34, alignment: .trailing)
                                    }
                                }
                            }
                        }
                    } else if app.source == nil {
                        Text("Click \"Plug In App\" above first to assign a virtual microphone.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func appOutputPlugboard(_ app: AppChoice) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("Send \(app.name) Audio To", systemImage: "speaker.wave.2.fill")
                        .font(.headline)
                        .foregroundStyle(.blue)
                    Spacer()
                }

                Text("Choose which speakers, headphones, or virtual mics receive \(app.name)'s audio.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let src = app.source {
                    if router.destinations.isEmpty {
                        Text("Select one or more Output Destinations in the sidebar to route this app's audio.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(spacing: 8) {
                            ForEach(router.destinations) { dest in
                                let send = router.send(src, dest)
                                let blocked = router.blocked(src, dest)
                                HStack(spacing: 8) {
                                    if blocked {
                                        Image(systemName: "lock.shield.fill")
                                            .foregroundStyle(.secondary)
                                            .frame(width: 28)
                                        Text("\(dest.name) (Mix-Minus)")
                                            .font(.callout)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        Spacer()
                                    } else {
                                        Toggle(isOn: Binding(
                                            get: { send.enabled },
                                            set: { router.setSend(src, dest, enabled: $0) }
                                        )) {
                                            Text(dest.name)
                                                .font(.callout)
                                                .lineLimit(1)
                                        }
                                        .toggleStyle(.switch)
                                        .controlSize(.small)
                                        .frame(width: 155, alignment: .leading)

                                        Slider(
                                            value: Binding(
                                                get: { send.level },
                                                set: { router.setSend(src, dest, level: $0) }
                                            ),
                                            in: 0...1
                                        )
                                        .controlSize(.small)
                                        .disabled(!send.enabled)

                                        Text("\(Int(send.level * 100))%")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(send.enabled ? Color.primary : Color.secondary)
                                            .frame(width: 34, alignment: .trailing)
                                    }
                                }
                            }
                        }
                    }
                } else {
                    Text("Click \"Plug In App\" above to route \(app.name)'s audio output.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Routing Matrix (Native macOS Hairline Grid)

@MainActor
private struct MatrixView: View {
    @ObservedObject var router: RouterModel

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            VStack(spacing: 0) {
                // Header Row: Corner Legend + Destination Columns
                HStack(spacing: 0) {
                    CornerCell(
                        router: router,
                        sourcesCount: router.sources.count,
                        destinationsCount: router.destinations.count,
                        activeSends: router.activeSendCount
                    )
                    ForEach(Array(router.destinations.enumerated()), id: \.element.id) { index, destination in
                        Divider()
                        DestinationHeaderCell(router: router, destination: destination, index: index)
                    }
                }
                .frame(height: destinationHeaderHeight)
                .background(Color(nsColor: .windowBackgroundColor))

                Divider()

                // Source Rows + Route Cells
                ForEach(Array(router.sources.enumerated()), id: \.element.id) { index, source in
                    HStack(spacing: 0) {
                        SourceRowCell(router: router, source: source, index: index)
                        ForEach(router.destinations) { destination in
                            Divider()
                            RouteGridCell(router: router, source: source, destination: destination)
                        }
                    }
                    .frame(height: rowHeight)
                    .background(index % 2 == 1 ? Color.primary.opacity(0.015) : Color.clear)

                    if index < router.sources.count - 1 {
                        Divider()
                    }
                }
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.75), lineWidth: 1)
            )
            .padding(20)
        }
    }
}

@MainActor
private struct CornerCell: View {
    @ObservedObject var router: RouterModel
    let sourcesCount: Int
    let destinationsCount: Int
    let activeSends: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Routing Matrix")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)

            VStack(alignment: .leading, spacing: 3) {
                Label("Inputs", systemImage: "arrow.down")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Label("Outputs", systemImage: "arrow.right")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            HStack {
                Text("\(activeSends) of \(sourcesCount * destinationsCount) active")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button {
                    router.toggleMuteAll()
                } label: {
                    Label(router.allSourcesMuted ? "Unmute All" : "Mute All",
                          systemImage: router.allSourcesMuted ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .tint(router.allSourcesMuted ? .orange : .secondary)
                .controlSize(.mini)
                .help(router.allSourcesMuted ? "Unmute all input sources" : "Mute all input sources across every output")
            }
        }
        .padding(12)
        .frame(width: sourceColumnWidth, height: destinationHeaderHeight, alignment: .topLeading)
    }
}

@MainActor
private struct SourceRowCell: View {
    @ObservedObject var router: RouterModel
    let source: Source
    let index: Int
    @ViewState private var hovering = false

    private var present: Bool { router.isPresent(source) }
    private var device: HardwareDevice? {
        source.kind == .device ? router.devices.first { $0.uid == source.key } : nil
    }
    private var process: AudioProcessGroup? {
        source.kind == .application ? router.processes.first { $0.id == source.key } : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Button {
                    router.toggleSourceMuted(source)
                } label: {
                    if source.kind == .application, !source.muted, let icon = appIcon(for: process?.pids ?? [], bundleID: source.key) {
                        Image(nsImage: icon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 20, height: 20)
                    } else {
                        Image(systemName: source.muted
                              ? "mic.slash.fill"
                              : (source.kind == .application ? "waveform" : (device?.virtual == true ? "mic.and.signal.meter" : "mic.fill")))
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(source.muted ? Color.orange : (present ? Color.secondary : Color.orange))
                            .frame(width: 20, height: 20)
                    }
                }
                .buttonStyle(.plain)
                .help(source.muted ? "Unmute \(source.name) across all outputs" : "Mute \(source.name) across all outputs")

                VStack(alignment: .leading, spacing: 1) {
                    Text(source.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(source.muted ? .secondary : .primary)
                        .lineLimit(1)
                    Text(source.muted ? "Muted across all outputs" : subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(source.muted || !present ? Color.orange : Color.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 2)

                Button {
                    router.toggleSourceMuted(source)
                } label: {
                    Image(systemName: source.muted ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(source.muted ? Color.orange : Color.secondary.opacity(hovering ? 0.9 : 0.45))
                }
                .buttonStyle(.plain)
                .help(source.muted ? "Unmute \(source.name)" : "Mute \(source.name) across all outputs")

                if router.editable && hovering {
                    Button { router.removeSource(source) } label: {
                        Image(systemName: "minus.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Remove \(source.name) from patch")
                }
            }

            LevelMeter(
                value: index < router.inputPeaks.count ? router.inputPeaks[index] : 0,
                tint: .accentColor
            )

            if source.kind == .application {
                Toggle("Mute direct audio", isOn: Binding(
                    get: { source.muteOriginal },
                    set: { router.setMuteOriginal(source, $0) }
                ))
                .toggleStyle(.checkbox)
                .controlSize(.mini)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .disabled(!router.editable)
                .help("Silence direct playback so this app only plays through your routed outputs")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(width: sourceColumnWidth, height: rowHeight, alignment: .center)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            if router.editable {
                Button("Remove \(source.name) from Patch", role: .destructive) {
                    router.removeSource(source)
                }
            }
        }
    }

    private var subtitle: String {
        guard present else { return "Unavailable" }
        if source.kind == .application { return "App Audio" }
        if let device { return "\(formatRate(device.rate)) · \(device.inputs) ch" }
        return "Input"
    }
}

@MainActor
private struct DestinationHeaderCell: View {
    @ObservedObject var router: RouterModel
    let destination: Destination
    let index: Int
    @ViewState private var hovering = false

    private var present: Bool { router.isPresent(destination) }
    private var device: HardwareDevice? { router.devices.first { $0.uid == destination.uid } }
    private var isVirtual: Bool { device?.virtual ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 7) {
                Image(systemName: isVirtual ? "mic.and.signal.meter" : "speaker.wave.2.fill")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(present ? (isVirtual ? Color.teal : Color.secondary) : Color.orange)
                    .frame(width: 18, height: 18)

                VStack(alignment: .leading, spacing: 1) {
                    Text(destination.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(present ? Color.secondary : Color.orange)
                        .lineLimit(1)
                }

                Spacer(minLength: 2)

                if router.editable && hovering {
                    Button { router.removeDestination(destination) } label: {
                        Image(systemName: "minus.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Remove \(destination.name) from patch")
                }
            }

            LevelMeter(
                value: index < router.outputPeaks.count ? router.outputPeaks[index] : 0,
                tint: isVirtual ? .teal : .accentColor
            )

            // Master Volume & Mute
            HStack(spacing: 5) {
                Button {
                    router.setMaster(destination, muted: !destination.muted)
                } label: {
                    Image(systemName: destination.muted ? "speaker.slash.fill" : "speaker.wave.2")
                        .font(.system(size: 11))
                        .foregroundStyle(destination.muted ? Color.orange : Color.secondary)
                        .frame(width: 16)
                }
                .buttonStyle(.plain)
                .help(destination.muted ? "Unmute output" : "Mute output")

                Slider(
                    value: Binding(
                        get: { destination.master },
                        set: { router.setMaster(destination, level: $0) }
                    ),
                    in: 0...1
                )
                .controlSize(.mini)

                Text("\(Int(destination.master * 100))%")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(destination.muted ? Color.orange : Color.secondary)
                    .frame(width: 28, alignment: .trailing)
            }

            // Mix-Minus Exclusion
            Picker("Mix-Minus", selection: Binding<UUID?>(
                get: { destination.excludedSource },
                set: { router.exclude($0, from: destination) }
            )) {
                Text("No exclusion").tag(UUID?.none)
                ForEach(router.sources) { src in
                    Text("Exclude \(src.name)").tag(Optional(src.id))
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(maxWidth: .infinity)
            .help("Mix-minus: prevent one source from ever reaching this output")
        }
        .padding(12)
        .frame(width: destinationColumnWidth, height: destinationHeaderHeight, alignment: .topLeading)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            if router.editable {
                Button("Remove \(destination.name) from Patch", role: .destructive) {
                    router.removeDestination(destination)
                }
            }
        }
    }

    private var subtitle: String {
        guard present else { return "Unavailable" }
        let kind = isVirtual ? "Virtual Mic" : "Output"
        if let device { return "\(kind) · \(formatRate(device.rate))" }
        return kind
    }
}

@MainActor
private struct RouteGridCell: View {
    @ObservedObject var router: RouterModel
    let source: Source
    let destination: Destination

    var body: some View {
        let send = router.send(source, destination)
        let blocked = router.blocked(source, destination)
        let active = send.enabled && !blocked

        Group {
            if blocked {
                HStack(spacing: 5) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    Text(destination.excludedSource == source.id ? "Mix-Minus" : "Loop Guard")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Toggle(isOn: Binding(
                            get: { send.enabled },
                            set: { router.setSend(source, destination, enabled: $0) }
                        )) {
                            EmptyView()
                        }
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .tint(router.running ? .green : .accentColor)

                        Spacer()

                        if active && (source.muted || destination.muted) {
                            Image(systemName: source.muted ? "mic.slash.fill" : "speaker.slash.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.orange)
                                .help(source.muted ? "\(source.name) is muted" : "Destination is muted")
                        }

                        Text("\(Int(send.level * 100))%")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(active ? Color.primary : Color.secondary.opacity(0.6))
                    }

                    Slider(
                        value: Binding(
                            get: { send.level },
                            set: { router.setSend(source, destination, level: $0) }
                        ),
                        in: 0...1
                    )
                    .controlSize(.mini)
                    .tint(router.running ? .green : .accentColor)
                    .disabled(!active)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(active ? (source.muted ? Color.orange.opacity(0.05) : (router.running ? Color.green : Color.accentColor).opacity(0.065)) : Color.clear)
            }
        }
        .frame(width: destinationColumnWidth, height: rowHeight)
    }
}

// MARK: - Level Meter

private struct LevelMeter: View {
    var value: Float
    var tint: Color

    var body: some View {
        let db = value <= 0.0001 ? -60.0 : 20.0 * log10(Double(value))
        let normalized = max(0, min(1, (db + 60.0) / 60.0))

        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                if normalized > 0.01 {
                    Capsule()
                        .fill(db > -3 ? Color.red : (db > -10 ? Color.orange : tint))
                        .frame(width: max(3, geo.size.width * normalized))
                }
            }
        }
        .frame(height: 3.5)
        .accessibilityLabel("Peak level")
        .accessibilityValue(value <= 0.0001 ? "Silent" : "\(Int(db)) dB")
    }
}

// MARK: - Status Bar

@MainActor
private struct StatusBar: View {
    @ObservedObject var router: RouterModel
    var mcpRunning: Bool = false
    var mcpPort: UInt16 = 47621
    var openMCP: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(router.starting || router.paused ? Color.orange : router.running ? Color.green : Color.secondary.opacity(0.5))
                .frame(width: 7, height: 7)

            Text(router.status)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer()

            if let openMCP {
                Button(action: openMCP) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(mcpRunning ? Color.green : Color.secondary.opacity(0.45))
                            .frame(width: 6, height: 6)
                        Text(mcpRunning ? "MCP 127.0.0.1:\(mcpPort)" : "MCP Off")
                            .font(.system(size: 10.5, design: .monospaced))
                    }
                    .foregroundStyle(mcpRunning ? Color.primary : Color.secondary)
                }
                .buttonStyle(.plain)
                .help("Configure local MCP server")
            }

            if router.running {
                HStack(spacing: 4) {
                    Text("XRuns:")
                    Text("\(router.xruns)")
                        .fontWeight(.semibold)
                }
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(router.xruns > 0 ? Color.orange : Color.secondary)
                .help("Active-send underruns and real-time callback errors since start")
            }

            if router.activeSendCount > 0 {
                Button("Mute All Sends") {
                    router.clearSends()
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(.bar)
    }
}

// MARK: - Menu Bar Live Mini-Widget

@MainActor
private struct MenuBarWidgetView: View {
    @ObservedObject var router: RouterModel
    @ObservedObject var transcriber: LiveTranscriber
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 7) {
                    Circle()
                        .fill(router.paused ? Color.orange : router.running ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 8, height: 8)
                    Text("Relay Matrix")
                        .font(.system(size: 13, weight: .semibold))
                }
                Spacer()
                Text(router.paused ? "Paused" : router.running ? "Live" : "Offline")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(router.paused ? Color.orange : router.running ? Color.green : Color.secondary)
            }

            HStack(spacing: 12) {
                miniStat("Inputs", "\(router.sources.count)")
                miniStat("Outputs", "\(router.destinations.count)")
                miniStat("Sends", "\(router.activeSendCount)")
                if router.running {
                    miniStat("XRuns", "\(router.xruns)")
                }
            }

            HStack(spacing: 8) {
                Button {
                    if router.running || router.starting { router.stop() }
                    else { Task { await router.start() } }
                } label: {
                    Label(router.running || router.starting ? "Stop" : "Start", systemImage: router.running || router.starting ? "stop.fill" : "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(router.running || router.starting ? .red : .green)
                .disabled(router.editable && router.activeSendCount == 0)

                if router.running {
                    Button {
                        router.togglePause()
                    } label: {
                        Label(router.paused ? "Resume" : "Pause", systemImage: router.paused ? "play.fill" : "pause.fill")
                    }
                    .buttonStyle(.bordered)
                }
            }

            if router.running {
                HStack(spacing: 8) {
                    if router.recordingState == .idle {
                        Button {
                            router.startRecording()
                        } label: {
                            Label("Record WAV", systemImage: "record.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                    } else {
                        Button {
                            router.toggleRecordingPause()
                        } label: {
                            Label(router.recordingState == .paused ? "Resume" : "Pause Rec", systemImage: router.recordingState == .paused ? "play.fill" : "pause.fill")
                        }
                        .buttonStyle(.bordered)
                        .tint(.orange)

                        Button {
                            router.stopRecording()
                        } label: {
                            Label("Stop \(formatDuration(router.recordingDuration))", systemImage: "stop.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    }
                }
            }

            Toggle("On-Device Transcription", isOn: $transcriber.enabled)
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.caption)

            Divider()

            HStack {
                Button("Open Relay Matrix") {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "main")
                }
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                Spacer()
                Button("Quit") {
                    router.stop()
                    transcriber.stop()
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 260)
    }

    private func miniStat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
            Text(label)
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Activity Panel (3 Live Widgets + Event Log + Optional Transcription)

@MainActor
private struct ActivityPanelView: View {
    @ObservedObject var router: RouterModel
    @ObservedObject var log: ActivityLog
    @ObservedObject var transcriber: LiveTranscriber
    #if ENABLE_MCP
    @ObservedObject var mcp: LocalMCPServer
    #endif
    let openSetup: () -> Void

    @ViewState private var filter: EventCategory? = nil
    @ViewState private var search = ""
    @ViewState private var showSignalWidget = true
    @ViewState private var showEngineWidget = true
    @ViewState private var showControlWidget = true

    private var filteredEvents: [ActivityEvent] {
        log.events.filter { ev in
            if let filter, ev.category != filter { return false }
            if !search.isEmpty && !ev.message.localizedCaseInsensitiveContains(search) { return false }
            return true
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Header + Widget Customizer Menu
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Activity & Live Widgets")
                            .font(.title3.weight(.semibold))
                        Text("Real-time audio telemetry, event log, and optional on-device transcription.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()

                    Menu {
                        Toggle("Signal & Routes Widget", isOn: $showSignalWidget)
                        Toggle("Audio Engine Widget", isOn: $showEngineWidget)
                        Toggle("Speech & Control Widget", isOn: $showControlWidget)
                    } label: {
                        Label("Widgets", systemImage: "square.grid.2x2")
                    }
                    .controlSize(.small)
                }

                // 3 Active Live Widgets
                if showSignalWidget || showEngineWidget || showControlWidget {
                    HStack(alignment: .top, spacing: 12) {
                        if showSignalWidget { signalWidget }
                        if showEngineWidget { engineWidget }
                        if showControlWidget { controlWidget }
                    }
                }

                // Recording Strip (Start / Pause / Resume / Stop + Reveal in Finder)
                recordingBar

                // Event Log + Transcription Split
                HStack(alignment: .top, spacing: 14) {
                    eventLogPanel
                    transcriptionPanel
                }
            }
            .padding(20)
        }
    }

    // Widget 1: Live Signal & Routing
    private var signalWidget: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Signal & Routes", systemImage: "waveform.path.ecg")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Circle()
                    .fill(router.paused ? Color.orange : router.running ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 7, height: 7)
            }

            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(router.activeSendCount)")
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                    Text("Active sends")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(router.sources.count)→\(router.destinations.count)")
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                    Text("In → Out")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            VStack(spacing: 5) {
                let maxIn = router.inputPeaks.max() ?? 0
                let maxOut = router.outputPeaks.max() ?? 0
                HStack(spacing: 6) {
                    Text("IN").font(.system(size: 9, weight: .semibold, design: .monospaced)).foregroundStyle(.secondary).frame(width: 22, alignment: .leading)
                    LevelMeter(value: maxIn, tint: .indigo)
                }
                HStack(spacing: 6) {
                    Text("OUT").font(.system(size: 9, weight: .semibold, design: .monospaced)).foregroundStyle(.secondary).frame(width: 22, alignment: .leading)
                    LevelMeter(value: maxOut, tint: .green)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 126, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.7)))
    }

    // Widget 2: Audio Engine Health
    private var engineWidget: some View {
        let rates = Set(router.devices.filter { d in
            router.destinations.contains { $0.uid == d.uid } || router.sources.contains { $0.kind == .device && $0.key == d.uid }
        }.map { formatRate($0.rate) }).sorted()
        let rateSummary = rates.isEmpty ? "—" : rates.joined(separator: " / ")

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Engine Health", systemImage: "gauge.with.dots.needle.33percent")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(router.running ? "LIVE" : "IDLE")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(router.running ? Color.green : Color.secondary)
            }

            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(router.xruns)")
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .foregroundStyle(router.xruns > 0 ? Color.orange : Color.primary)
                    Text("XRuns")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(router.virtualCount)")
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .foregroundStyle(.teal)
                    Text("Virtual mics")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Text("Sample rate: \(rateSummary)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 126, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.7)))
    }

    // Widget 3: Speech & MCP Control
    private var controlWidget: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Speech & Control", systemImage: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("Setup") { openSetup() }
                    .buttonStyle(.link)
                    .font(.caption2)
            }

            HStack {
                Text("Transcription")
                    .font(.callout)
                Spacer()
                Toggle("", isOn: $transcriber.enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }

            #if ENABLE_MCP
            HStack {
                Text("Local MCP")
                    .font(.callout)
                Spacer()
                Toggle("", isOn: $mcp.enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
            #endif

            Text(transcriber.active ? "Transcribing on-device…" : "Menu bar widget active in top bar")
                .font(.caption2)
                .foregroundStyle(transcriber.active ? Color.green : Color.secondary)
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 126, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.7)))
    }

    // Recording Bar (Start / Pause / Resume / Stop)
    private var recordingBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(router.recordingState == .recording ? Color.red : router.recordingState == .paused ? Color.orange : Color.secondary.opacity(0.4))
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 1) {
                    Text(router.recordingState == .recording ? "Recording WAV · \(formatDuration(router.recordingDuration))"
                         : router.recordingState == .paused ? "Recording Paused · \(formatDuration(router.recordingDuration))"
                         : "Audio Recorder")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(router.recordingState == .idle
                         ? "Saves stereo 16-bit WAV to ~/Music/Relay Matrix"
                         : "Capturing \(router.recordingTargetLabel)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Menu {
                Button {
                    router.recordingTarget = .allSources
                } label: {
                    Label("All Sources (Group Mix)", systemImage: router.recordingTarget == .allSources ? "checkmark" : "person.3.fill")
                }

                if !router.sources.isEmpty {
                    Menu("Custom Source Group") {
                        ForEach(router.sources) { src in
                            Button {
                                router.toggleCustomRecordingSource(src.id)
                            } label: {
                                Label(src.name, systemImage: router.isSourceIncludedInRecording(src.id) ? "checkmark.square.fill" : "square")
                            }
                        }
                    }

                    Divider()

                    Section("Single Source") {
                        ForEach(router.sources) { src in
                            Button {
                                router.recordingTarget = .customSources([src.id])
                            } label: {
                                let isSingle: Bool = {
                                    if case .customSources(let s) = router.recordingTarget { return s == [src.id] }
                                    return false
                                }()
                                Label(src.name, systemImage: isSingle ? "checkmark" : (src.kind == .application ? "waveform" : "mic.fill"))
                            }
                        }
                    }
                }

                if !router.destinations.isEmpty {
                    Divider()

                    Section("Output Bus") {
                        ForEach(router.destinations) { dest in
                            Button {
                                router.recordingTarget = .destination(dest.id)
                            } label: {
                                let isDest: Bool = {
                                    if case .destination(let id) = router.recordingTarget { return id == dest.id }
                                    return false
                                }()
                                Label(dest.name, systemImage: isDest ? "checkmark" : "speaker.wave.2")
                            }
                        }
                    }
                }
            } label: {
                Label(router.recordingTargetLabel, systemImage: "waveform.badge.plus")
            }
            .controlSize(.small)
            .disabled(router.recordingState != .idle)
            .help("Choose All Sources (group call), a custom source group, a single source, or an output bus")

            if router.recordingState == .idle {
                Button {
                    router.startRecording()
                } label: {
                    Label("Record", systemImage: "record.circle")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.small)
                .disabled(!router.running)
                .help(router.running ? "Start recording selected output bus (⇧⌘R)" : "Start live audio routing first")
            } else {
                Button {
                    router.toggleRecordingPause()
                } label: {
                    Label(router.recordingState == .paused ? "Resume" : "Pause",
                          systemImage: router.recordingState == .paused ? "play.fill" : "pause.fill")
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .controlSize(.small)

                Button {
                    router.stopRecording()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.small)
            }

            if let last = router.lastRecordingURL {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([last])
                } label: {
                    Label("Show File", systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Reveal \(last.lastPathComponent) in Finder")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(router.recordingState == .recording ? Color.red.opacity(0.45)
                              : router.recordingState == .paused ? Color.orange.opacity(0.45)
                              : Color(nsColor: .separatorColor).opacity(0.7))
        )
    }

    // Event Log Table
    private var eventLogPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Event Log")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Picker("Category", selection: $filter) {
                    Text("All").tag(EventCategory?.none)
                    ForEach(EventCategory.allCases) { cat in
                        Text(cat.rawValue).tag(Optional(cat))
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 96)

                TextField("Filter…", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(minWidth: 70, maxWidth: 110)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(log.plainText, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc").font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Copy event log")

                Button {
                    log.clear()
                } label: {
                    Image(systemName: "trash").font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Clear event log")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            if filteredEvents.isEmpty {
                Text("No events matching filter.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 220)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(filteredEvents) { ev in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(ev.time, style: .time)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 62, alignment: .leading)
                                Text(ev.category.rawValue)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(color(for: ev.category).opacity(0.14), in: Capsule())
                                    .foregroundStyle(color(for: ev.category))
                                    .frame(width: 58)
                                Text(ev.message)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.primary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            Divider().padding(.leading, 12)
                        }
                    }
                }
                .frame(minHeight: 240, maxHeight: 340)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.7)))
        .frame(maxWidth: .infinity)
    }

    // Transcription History Panel
    private var transcriptionPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Transcription")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                if !router.sources.isEmpty {
                    Menu {
                        Button {
                            router.transcriptionTarget = .allSources
                        } label: {
                            Label("All Sources (Group Mix)", systemImage: router.transcriptionTarget == .allSources ? "checkmark" : "person.3.fill")
                        }
                        Menu("Custom Source Group") {
                            ForEach(router.sources) { src in
                                Button {
                                    router.toggleCustomTranscriptionSource(src.id)
                                } label: {
                                    Label(src.name, systemImage: router.isSourceIncludedInTranscription(src.id) ? "checkmark.square.fill" : "square")
                                }
                            }
                        }
                        Divider()
                        Section("Single Source") {
                            ForEach(router.sources) { src in
                                Button {
                                    router.transcriptionTarget = .customSources([src.id])
                                } label: {
                                    let isSingle: Bool = {
                                        if case .customSources(let s) = router.transcriptionTarget { return s == [src.id] }
                                        return false
                                    }()
                                    Label(src.name, systemImage: isSingle ? "checkmark" : (src.kind == .application ? "waveform" : "mic.fill"))
                                }
                            }
                        }
                    } label: {
                        Text(router.transcriptionTargetLabel)
                            .font(.system(size: 10.5))
                            .lineLimit(1)
                    }
                    .controlSize(.mini)
                    .help("Choose which sources to transcribe (defaults to All Sources group mix)")
                }

                Toggle("", isOn: $transcriber.enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .help("Enable or disable on-device speech transcription")

                if !transcriber.history.isEmpty {
                    Menu {
                        Button("Copy Transcript") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(transcriber.plainText, forType: .string)
                        }
                        Divider()
                        Button("Export as Text (.txt)…") {
                            exportTranscript(content: transcriber.plainText, ext: "txt")
                        }
                        Button("Export as Markdown (.md)…") {
                            exportTranscript(content: transcriber.markdownText, ext: "md")
                        }
                        Button("Export as JSON (.json)…") {
                            exportTranscript(content: transcriber.jsonText, ext: "json")
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 11))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Copy or export transcript")

                    Button {
                        transcriber.clear()
                    } label: {
                        Image(systemName: "trash").font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Clear transcription history")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                if let note = transcriber.statusNote {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(transcriber.active ? Color.green : Color.orange)
                            .frame(width: 6, height: 6)
                        Text(note)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                }

                if transcriber.history.isEmpty && transcriber.livePartial.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(.title3)
                            .foregroundStyle(.tertiary)
                        Text(transcriber.enabled ? "Listening for conversation…" : "Transcription is off")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text("Turn the switch on to transcribe \(router.sources.isEmpty ? "your default mic" : router.transcriptionTargetLabel) with speaker labels and timestamps.")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 240)
                    }
                    .frame(maxWidth: .infinity, minHeight: 240)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(transcriber.history) { item in
                                    transcriptBubble(
                                        speaker: item.speaker,
                                        isDevice: item.isDevice,
                                        time: item.time,
                                        text: item.text,
                                        isLive: false
                                    )
                                    .id(item.id)
                                }
                                if !transcriber.livePartial.isEmpty {
                                    transcriptBubble(
                                        speaker: transcriber.currentSpeaker,
                                        isDevice: transcriber.currentSpeakerIsDevice,
                                        time: Date(),
                                        text: transcriber.livePartial,
                                        isLive: true
                                    )
                                    .id("live-partial")
                                }
                            }
                            .padding(12)
                        }
                        .frame(minHeight: 240, maxHeight: 340)
                        .onChange(of: transcriber.history.count) { _, _ in
                            if let last = transcriber.history.last {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo(last.id, anchor: .bottom)
                                }
                            }
                        }
                        .onChange(of: transcriber.livePartial) { _, newVal in
                            if !newVal.isEmpty {
                                proxy.scrollTo("live-partial", anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.7)))
        .frame(minWidth: 260, maxWidth: 360)
    }

    private func transcriptBubble(speaker: String, isDevice: Bool, time: Date, text: String, isLive: Bool) -> some View {
        let accent: Color = isDevice ? .accentColor : speakerAccent(for: speaker)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(accent)
                    .frame(width: 6, height: 6)
                Text("\(speaker):")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                Spacer()
                Text(formatTimestamp(time))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(isLive ? .secondary : .primary)
                .italic(isLive)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accent.opacity(isLive ? 0.06 : 0.09), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(accent.opacity(isLive ? 0.28 : 0.16), style: isLive ? StrokeStyle(lineWidth: 1, dash: [4, 3]) : StrokeStyle(lineWidth: 1))
        )
    }

    private func speakerAccent(for name: String) -> Color {
        let palette: [Color] = [.purple, .teal, .indigo, .orange, .pink, .mint]
        let hash = abs(name.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) })
        return palette[hash % palette.count]
    }

    private func exportTranscript(content: String, ext: String) {
        let panel = NSSavePanel()
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd-HHmmss"
        panel.nameFieldStringValue = "RelayMatrix-Transcript-\(fmt.string(from: Date())).\(ext)"
        panel.canCreateDirectories = true
        if ext == "json" {
            panel.allowedContentTypes = [.json]
        } else if ext == "md" {
            panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        } else {
            panel.allowedContentTypes = [.plainText]
        }
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try content.write(to: url, atomically: true, encoding: .utf8)
                log.record(.routing, "Exported transcript: \(url.lastPathComponent)")
            } catch {
                log.record(.error, "Export transcript failed: \(error.localizedDescription)")
            }
        }
    }

    private func color(for category: EventCategory) -> Color {
        switch category {
        case .routing: return .blue
        case .device: return .teal
        case .mcp: return .purple
        case .error: return .red
        }
    }
}

// MARK: - Unified In-App Setup View (Permissions + Local MCP)

@MainActor
private struct SetupPermissionsView: View {
    @ObservedObject var router: RouterModel
    @ObservedObject var permissions: PermissionsModel
    #if ENABLE_MCP
    @ObservedObject var mcp: LocalMCPServer
    @ViewState private var portText = ""
    @ViewState private var copiedURL = false
    @ViewState private var copiedConfig = false
    #endif
    let openRelays: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Readiness Header Banner
                HStack(spacing: 14) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 11))

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text("Permissions & Local Control")
                                .font(.title3.weight(.semibold))
                            Text(permissions.needsAttention ? "Action Needed" : "Ready")
                                .font(.system(size: 10.5, weight: .semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background((permissions.needsAttention ? Color.orange : Color.green).opacity(0.16), in: Capsule())
                                .foregroundStyle(permissions.needsAttention ? Color.orange : Color.green)
                        }
                        Text("All audio stays 100% local on this Mac. Manage permissions and optional local MCP control right here.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        permissions.refresh()
                        router.refresh()
                    } label: {
                        Label("Re-check", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(16)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.7)))

                // Permissions Section (Native macOS grouped table)
                VStack(alignment: .leading, spacing: 8) {
                    Text("macOS Audio Permissions")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)

                    VStack(spacing: 0) {
                        // 1. Microphone
                        PermissionRow(
                            icon: "mic.fill",
                            iconColor: .indigo,
                            title: "Microphone Access",
                            detail: "Captures hardware microphones (AirPods, USB mics) and loopback inputs.",
                            badgeText: micBadgeText,
                            badgeColor: micBadgeColor
                        ) {
                            switch permissions.micStatus {
                            case .authorized:
                                Label("Allowed", systemImage: "checkmark.circle.fill")
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(.green)
                            case .notDetermined:
                                Button("Allow Microphone") {
                                    Task { await permissions.requestMicrophone() }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            default:
                                Button("Open Settings") {
                                    permissions.openMicrophoneSettings()
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .controlSize(.small)
                            }
                        }

                        Divider().padding(.leading, 54)

                        // 2. System Audio Recording
                        PermissionRow(
                            icon: "waveform.badge.mic",
                            iconColor: .purple,
                            title: "System Audio Recording",
                            detail: permissions.appAudioNote ?? "Captures audio directly from apps like ChatGPT, Grok, Chrome, or Zoom.",
                            badgeText: permissions.appAudioVerified ? "Verified" : "App Audio",
                            badgeColor: permissions.appAudioVerified ? .green : .purple
                        ) {
                            HStack(spacing: 8) {
                                Button(permissions.appAudioVerified ? "Re-verify" : "Allow App Audio") {
                                    permissions.verifyAppAudio(router: router)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)

                                Button("Settings") {
                                    permissions.openSystemAudioSettings()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("Open System Settings → Privacy & Security → System Audio Recording Only")
                            }
                        }

                        Divider().padding(.leading, 54)

                        // 3. Virtual Microphones
                        PermissionRow(
                            icon: "mic.and.signal.meter",
                            iconColor: .teal,
                            title: "Virtual Microphones (Relays)",
                            detail: router.virtualCount > 0
                                ? "\(router.virtualCount) duplex virtual mic\(router.virtualCount == 1 ? "" : "s") active for mix-minus routing."
                                : "Create virtual loopback microphones in the Relays tab.",
                            badgeText: router.virtualCount > 0 ? "\(router.virtualCount) Active" : "None",
                            badgeColor: router.virtualCount > 0 ? .teal : .secondary
                        ) {
                            Button("Manage Relays") { openRelays() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    }
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.7)))
                }

                #if ENABLE_MCP
                // Local MCP Server Section
                VStack(alignment: .leading, spacing: 8) {
                    Text("Local MCP Server (AI Control)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)

                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            HStack(spacing: 10) {
                                Image(systemName: mcp.running ? "antenna.radiowaves.left.and.right" : "cpu")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(mcp.running ? Color.green : Color.secondary)
                                    .frame(width: 28, height: 28)
                                    .background((mcp.running ? Color.green : Color.secondary).opacity(0.12), in: RoundedRectangle(cornerRadius: 7))

                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Enable Local MCP Server")
                                        .font(.system(size: 13, weight: .semibold))
                                    Text(mcp.running ? "Listening on \(mcp.endpointURL) (localhost only)" : "Off by default · Bound strictly to 127.0.0.1")
                                        .font(.caption)
                                        .foregroundStyle(mcp.running ? Color.green : Color.secondary)
                                }
                            }
                            Spacer()
                            Toggle("", isOn: $mcp.enabled)
                                .labelsHidden()
                                .toggleStyle(.switch)
                        }

                        if let err = mcp.lastError {
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        Divider()

                        HStack(spacing: 10) {
                            Text("Port:")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            TextField("47621", text: $portText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 78)
                                .controlSize(.small)
                                .onSubmit { applyPort() }
                            Button("Apply") { applyPort() }
                                .controlSize(.small)
                                .disabled(UInt16(portText) == nil || UInt16(portText) == mcp.port)

                            Spacer()

                            Text(mcp.endpointURL)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)

                            Button(copiedURL ? "Copied" : "Copy URL") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(mcp.endpointURL, forType: .string)
                                copiedURL = true
                            }
                            .controlSize(.small)

                            Button(copiedConfig ? "Copied" : "Copy JSON") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(mcp.mcpConfigJSON, forType: .string)
                                copiedConfig = true
                            }
                            .controlSize(.small)
                        }

                        if !mcp.recentLogs.isEmpty {
                            Divider()
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Recent MCP Activity")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                ForEach(mcp.recentLogs.prefix(6)) { entry in
                                    HStack(spacing: 8) {
                                        Text(entry.time, style: .time)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                        Text(entry.summary)
                                            .font(.system(size: 11, design: .monospaced))
                                            .lineLimit(1)
                                    }
                                }
                            }
                        }
                    }
                    .padding(14)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.7)))
                }
                #endif
            }
            .padding(20)
            .frame(maxWidth: 780, alignment: .leading)
        }
        .onAppear {
            permissions.refresh()
            router.refresh()
            #if ENABLE_MCP
            portText = String(mcp.port)
            #endif
        }
    }

    #if ENABLE_MCP
    private func applyPort() {
        if let parsed = UInt16(portText), parsed >= 1024 {
            mcp.port = parsed
        }
    }
    #endif

    private var micBadgeText: String {
        switch permissions.micStatus {
        case .authorized: return "Allowed"
        case .notDetermined: return "Needed"
        default: return "Denied"
        }
    }

    private var micBadgeColor: Color {
        switch permissions.micStatus {
        case .authorized: return .green
        case .notDetermined: return .orange
        default: return .red
        }
    }
}

private struct PermissionRow<Actions: View>: View {
    let icon: String
    let iconColor: Color
    let title: String
    let detail: String
    let badgeText: String
    let badgeColor: Color
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(iconColor)
                .frame(width: 30, height: 30)
                .background(iconColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                    Text(badgeText)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(badgeColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(badgeColor)
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 10)

            actions()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

// MARK: - In-App Relay Manager (Virtual Mic CRUD)

struct InstalledRelay: Identifiable, Equatable {
    let slot: Int
    let name: String
    let bundleID: String
    let path: String
    var id: Int { slot }
}

@MainActor
final class RelayDriverManager: ObservableObject {
    @Published private(set) var installed: [InstalledRelay] = []
    @Published private(set) var busy = false
    @Published private(set) var statusMessage: String?
    @Published var errorMessage: String?

    private let halDir = "/Library/Audio/Plug-Ins/HAL"

    init() {
        refresh()
    }

    var nextAvailableSlot: Int? {
        let used = Set(installed.map(\.slot))
        return (1...12).first { !used.contains($0) }
    }

    func refresh() {
        var found: [InstalledRelay] = []
        let fm = FileManager.default
        for slot in 1...12 {
            let name = String(format: "RelayMic%02d", slot)
            let expectedID = String(format: "com.phygineer.relaymatrix.virtual.%02d", slot)
            let path = "\(halDir)/\(name).driver"
            let plist = "\(path)/Contents/Info.plist"
            if fm.fileExists(atPath: plist),
               let dict = NSDictionary(contentsOfFile: plist),
               let id = dict["CFBundleIdentifier"] as? String,
               id == expectedID {
                found.append(InstalledRelay(slot: slot, name: name, bundleID: id, path: path))
            }
        }
        installed = found
    }

    private func locateScript() -> (script: String, buildRoot: String)? {
        let fm = FileManager.default
        let repoRoot = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let repoScript = repoRoot.appendingPathComponent("Scripts/virtual-mics.sh").path
        if fm.fileExists(atPath: repoScript) {
            return (repoScript, repoRoot.appendingPathComponent("build/virtual-mics").path)
        }
        if let resScript = Bundle.main.path(forResource: "virtual-mics", ofType: "sh") {
            let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appendingPathComponent("RelayMatrix/virtual-mics").path
            return (resScript, appSupport)
        }
        return nil
    }

    func addRelay(slot: Int, autoReload: Bool, router: RouterModel) async {
        guard !busy, (1...12).contains(slot) else { return }
        guard let loc = locateScript() else {
            errorMessage = "Could not locate virtual-mics.sh script."
            return
        }
        busy = true
        errorMessage = nil
        let name = String(format: "RelayMic%02d", slot)
        let builtDriver = "\(loc.buildRoot)/\(name).driver"
        let dest = "\(halDir)/\(name).driver"

        defer { busy = false }

        do {
            if !FileManager.default.fileExists(atPath: builtDriver) {
                statusMessage = "Building \(name) driver (this may take ~15s)…"
                try await runShell("/bin/bash", args: [loc.script, "build", "\(slot)"])
            }
            statusMessage = "Requesting administrator approval to install \(name)…"
            var adminCmd = "mkdir -p '\(halDir)' && ditto '\(builtDriver)' '\(dest)' && chown -R root:wheel '\(dest)' && chmod -R go-w '\(dest)' && codesign --verify --strict '\(dest)'"
            if autoReload {
                adminCmd += " && killall -9 coreaudiod || true"
            }
            try await runAdminShell(adminCmd)
            statusMessage = autoReload ? "Reloading Core Audio…" : "Installed \(name)."
            if autoReload {
                try? await Task.sleep(nanoseconds: 1_800_000_000)
            }
            refresh()
            router.refresh()
            statusMessage = "\(name) installed\(autoReload ? " and Core Audio reloaded" : "")."
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = nil
        }
    }

    func removeRelay(_ relay: InstalledRelay, autoReload: Bool, router: RouterModel) async {
        guard !busy else { return }
        // Safety check: verify bundle ID matches before invoking admin removal
        let plist = "\(relay.path)/Contents/Info.plist"
        guard let dict = NSDictionary(contentsOfFile: plist),
              let id = dict["CFBundleIdentifier"] as? String,
              id == relay.bundleID else {
            errorMessage = "Refusing to remove \(relay.name): bundle identifier mismatch."
            return
        }

        busy = true
        errorMessage = nil
        defer { busy = false }

        do {
            // Remove from active patch first if present
            if router.editable {
                if let src = router.sources.first(where: { $0.kind == .device && $0.name.hasPrefix(relay.name) }) {
                    router.removeSource(src)
                }
                if let dest = router.destinations.first(where: { $0.name.hasPrefix(relay.name) }) {
                    router.removeDestination(dest)
                }
            }
            statusMessage = "Requesting administrator approval to remove \(relay.name)…"
            var adminCmd = "/bin/rm -rf '\(relay.path)'"
            if autoReload {
                adminCmd += " && killall -9 coreaudiod || true"
            }
            try await runAdminShell(adminCmd)
            statusMessage = autoReload ? "Reloading Core Audio…" : "Removed \(relay.name)."
            if autoReload {
                try? await Task.sleep(nanoseconds: 1_800_000_000)
            }
            refresh()
            router.refresh()
            statusMessage = "\(relay.name) removed\(autoReload ? " and Core Audio reloaded" : "")."
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = nil
        }
    }

    func reloadCoreAudio(router: RouterModel) async {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            statusMessage = "Restarting Core Audio…"
            try await runAdminShell("killall -9 coreaudiod || true")
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            refresh()
            router.refresh()
            statusMessage = "Core Audio reloaded."
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = nil
        }
    }

    private func runShell(_ launchPath: String, args: [String]) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: launchPath)
                p.arguments = args
                let errPipe = Pipe()
                p.standardError = errPipe
                p.standardOutput = Pipe()
                do {
                    try p.run()
                    p.waitUntilExit()
                    if p.terminationStatus == 0 {
                        cont.resume()
                    } else {
                        let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        cont.resume(throwing: AudioFailure(msg?.isEmpty == false ? msg! : "Command failed with status \(p.terminationStatus)."))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func runAdminShell(_ command: String) async throws {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        try await runShell("/usr/bin/osascript", args: ["-e", script])
    }
}

@MainActor
private struct RelayManagerView: View {
    @ObservedObject var router: RouterModel
    @ObservedObject var manager: RelayDriverManager
    @ViewState private var autoReload = true
    @ViewState private var relayToDelete: InstalledRelay?
    @ViewState private var showMixMinusHelp = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: "mic.and.signal.meter")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.teal)
                        .frame(width: 40, height: 40)
                        .background(Color.teal.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Relay Manager")
                            .font(.title3.weight(.semibold))
                        Text("Create, inspect, or remove virtual loopback microphones installed in Core Audio.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

            // Installed Relays Table
            VStack(spacing: 0) {
                HStack {
                    Text("Installed Relays (\(manager.installed.count) / 12)")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button {
                        manager.refresh()
                        router.refresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Refresh installed relays")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(nsColor: .windowBackgroundColor))

                Divider()

                if manager.installed.isEmpty {
                    VStack(spacing: 6) {
                        Text("No RelayMic drivers installed yet")
                            .font(.callout.weight(.medium))
                        Text("Click Add Relay below to create your first virtual microphone.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(manager.installed.enumerated()), id: \.element.id) { idx, relay in
                                let liveDevice = router.devices.first { $0.virtual && $0.name.hasPrefix(relay.name) }
                                HStack(spacing: 10) {
                                    Image(systemName: "mic.and.signal.meter")
                                        .font(.system(size: 13))
                                        .foregroundStyle(liveDevice != nil ? Color.teal : Color.orange)
                                        .frame(width: 20)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(liveDevice?.name ?? "\(relay.name) 2ch")
                                            .font(.system(size: 12.5, weight: .medium))
                                        Text(liveDevice != nil
                                             ? "\(formatRate(liveDevice!.rate)) · \(liveDevice!.inputs) in / \(liveDevice!.outputs) out · Active"
                                             : "Installed · Reload Core Audio to activate")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(liveDevice != nil ? Color.secondary : Color.orange)
                                    }

                                    Spacer()

                                    Button(role: .destructive) {
                                        relayToDelete = relay
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 12))
                                    }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(.secondary)
                                    .disabled(manager.busy || !router.editable)
                                    .help(router.editable ? "Uninstall \(relay.name)" : "Stop audio routing before removing a relay")
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)

                                if idx < manager.installed.count - 1 {
                                    Divider().padding(.leading, 42)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 190)
                }
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.7)))

            // Action Bar: Add Relay + Reload Core Audio
            HStack(spacing: 10) {
                if let next = manager.nextAvailableSlot {
                    Button {
                        Task { await manager.addRelay(slot: next, autoReload: autoReload, router: router) }
                    } label: {
                        Label(String(format: "Add RelayMic%02d", next), systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(manager.busy || !router.editable)
                } else {
                    Text("Maximum 12 relays installed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button {
                    Task { await manager.reloadCoreAudio(router: router) }
                } label: {
                    Label("Reload Core Audio", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.bordered)
                .disabled(manager.busy || !router.editable)
                .help("Restarts macOS coreaudiod (~1s pause) so installed/removed relays update without rebooting")

                Spacer()

                Toggle("Auto-reload audio", isOn: $autoReload)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.caption)
            }

            if !router.editable {
                Text("Stop live audio routing before adding or removing system relays.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if manager.busy, let status = manager.statusMessage {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let err = manager.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let status = manager.statusMessage {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            DisclosureGroup("How Mix-Minus & Virtual Relays Work", isExpanded: $showMixMinusHelp) {
                Text("Each RelayMic is an independent Core Audio HAL loopback device in /Library/Audio/Plug-Ins/HAL. Select a RelayMic as an output column in Relay Matrix, exclude the voice app that will listen to it, then choose that RelayMic as the microphone inside that voice app.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)

            Spacer(minLength: 0)
            }
            .padding(20)
            .frame(maxWidth: 780, alignment: .leading)
        }
        .onAppear {
            manager.refresh()
            router.refresh()
        }
        .confirmationDialog(
            "Uninstall \(relayToDelete?.name ?? "Relay")?",
            isPresented: Binding(get: { relayToDelete != nil }, set: { if !$0 { relayToDelete = nil } }),
            titleVisibility: .visible
        ) {
            if let relay = relayToDelete {
                Button("Uninstall \(relay.name)", role: .destructive) {
                    relayToDelete = nil
                    Task { await manager.removeRelay(relay, autoReload: autoReload, router: router) }
                }
            }
            Button("Cancel", role: .cancel) { relayToDelete = nil }
        } message: {
            Text("Removes \(relayToDelete?.name ?? "this driver") from /Library/Audio/Plug-Ins/HAL. Admin approval is required\(autoReload ? " and Core Audio will briefly reload." : ".")")
        }
    }
}

// MARK: - Helpers

private func formatTimestamp(_ date: Date) -> String {
    let fmt = DateFormatter()
    fmt.dateFormat = "HH:mm:ss"
    return fmt.string(from: date)
}

private func formatDuration(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds.rounded()))
    return String(format: "%02d:%02d", total / 60, total % 60)
}

private func formatRate(_ rate: Double) -> String {
    if rate <= 0 { return "—" }
    let khz = rate / 1000.0
    return khz.truncatingRemainder(dividingBy: 1) == 0
        ? "\(Int(khz)) kHz"
        : String(format: "%.1f kHz", khz)
}

private func appIcon(for pids: [pid_t], bundleID: String? = nil) -> NSImage? {
    for pid in pids {
        if let parent = Hardware.enclosingApp(for: pid) {
            return NSWorkspace.shared.icon(forFile: parent.path)
        }
    }
    if let bundleID {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        var parts = bundleID.split(separator: ".")
        while parts.count > 2 {
            parts.removeLast()
            let candidate = parts.joined(separator: ".")
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: candidate) {
                return NSWorkspace.shared.icon(forFile: url.path)
            }
        }
    }
    for pid in pids {
        if let app = NSRunningApplication(processIdentifier: pid),
           let bundleURL = app.bundleURL {
            return NSWorkspace.shared.icon(forFile: bundleURL.path)
        }
    }
    return nil
}
