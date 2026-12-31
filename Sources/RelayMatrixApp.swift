import Foundation
import SwiftUI
import AppKit
import Combine
private typealias ViewState<Value> = SwiftUI.State<Value>

private let ink = Color(red:0.065,green:0.082,blue:0.12)
private let surface = Color(red:0.095,green:0.116,blue:0.165)
private let raised = Color(red:0.135,green:0.159,blue:0.216)
private let line = Color.white.opacity(0.095)
private let mint = Color(red:0.34,green:0.90,blue:0.74)
private let lavender = Color(red:0.66,green:0.69,blue:1)
private let warning = Color.orange
private let sourceWidth:CGFloat = 238
private let busWidth:CGFloat = 204

@main
@MainActor
struct RelayMatrixApp: App {
    @StateObject private var router = RouterModel()
    var body: some Scene {
        Window("Relay Matrix", id:"main") {
            Workspace(router:router)
                .frame(minWidth:880,minHeight:580)
                .preferredColorScheme(.dark)
                .onDisappear { router.stop() }
                .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in router.stop() }
        }
        .defaultSize(width:1180,height:780)
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu("Routing") {
                Button("Stop audio") { router.stop() }.keyboardShortcut(".",modifiers:[.command])
                Button("Refresh devices") { router.refresh() }.keyboardShortcut("r",modifiers:[.command])
                Button("Clear all sends") { router.clearSends() }
            }
        }
    }
}
private enum AddPanel: String, Identifiable { case source, destination, help; var id:String {rawValue} }
@MainActor
struct Workspace: View {
    @ObservedObject var router:RouterModel
    @ViewState private var panel:AddPanel?
    @ViewState private var confirmPair=false
    @ViewState private var confirmReset=false
    private let timer=Timer.publish(every:0.1,on:.main,in:.common).autoconnect()
    var body: some View {
        VStack(spacing:0) {
            header
            Divider().overlay(line)
            toolstrip
            if router.sources.isEmpty || router.destinations.isEmpty {
                emptyState
            } else {
                matrix
            }
            Divider().overlay(line)
            footer
        }
        .background(ink)
        .onReceive(timer) { _ in router.meterTick() }
        .sheet(item:$panel) { p in
            switch p {
            case .source: AddEndpoint(router:router,isSource:true)
            case .destination: AddEndpoint(router:router,isSource:false)
            case .help: SetupHelp(router:router)
            }
        }
        .alert("Audio routing",isPresented:Binding(get:{router.error != nil},set:{if !$0 {router.error=nil}})) {
            Button("OK",role:.cancel){router.error=nil}
        } message: { Text(router.error ?? "") }
        .confirmationDialog("Replace current sends?",isPresented:$confirmPair,titleVisibility:.visible) {
            Button("Apply mix-minus"){router.pairApplications()}
            Button("Cancel",role:.cancel){}
        } message: {
            if router.canPair {
                Text("Select \(router.destinations[0].name) in \(router.sources[1].name) and \(router.destinations[1].name) in \(router.sources[2].name). Both apps go to \(router.destinations[2].name).")
            }
        }
        .confirmationDialog("Clear this patch?",isPresented:$confirmReset,titleVisibility:.visible) {
            Button("Clear patch",role:.destructive){router.resetPatch()}
            Button("Cancel",role:.cancel){}
        } message: { Text("Removes all sources, destinations and sends. Installed audio devices are not changed.") }
    }
    var header:some View {
        HStack(spacing:15) {
            ZStack {
                RoundedRectangle(cornerRadius:15).fill(mint.opacity(0.16)).frame(width:52,height:52)
                Image(systemName:"point.3.connected.trianglepath.dotted").font(.system(size:26,weight:.semibold)).foregroundStyle(mint)
            }
            VStack(alignment:.leading,spacing:4) {
                Text("Relay Matrix").font(.system(size:26,weight:.bold,design:.rounded))
                Text("Local audio routing studio").font(.system(size:12,weight:.medium)).foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing:7) {
                Circle().fill(router.running ? mint : Color.gray).frame(width:8,height:8)
                Text(router.starting ? "PREPARING" : router.running ? "LIVE" : "OFFLINE")
                    .font(.system(size:11,weight:.bold,design:.monospaced))
            }
            .padding(.horizontal,12).padding(.vertical,8)
            .background((router.running ? mint : Color.gray).opacity(0.1),in:Capsule())
            Button { panel = .help } label:{ Image(systemName:"questionmark.circle").font(.system(size:19)) }
                .buttonStyle(.plain).help("Setup and virtual microphones")
            Button {
                if router.running || router.starting {router.stop()}
                else {Task { await router.start() }}
            } label: {
                HStack(spacing:8) {
                    Image(systemName:router.running || router.starting ? "stop.fill" : "play.fill")
                    Text(router.running || router.starting ? "Stop audio" : "Start routing")
                        .fontWeight(.semibold)
                }.padding(.horizontal,17).padding(.vertical,11)
                .foregroundStyle(router.running || router.starting ? Color.white : ink)
                .background(router.running || router.starting ? Color.red.opacity(0.8) : mint,in:RoundedRectangle(cornerRadius:9))
            }.disabled(router.editable && router.activeSendCount == 0).buttonStyle(.plain).keyboardShortcut(.return,modifiers:[.command])
        }.padding(22)
    }
    var toolstrip:some View {
        HStack(spacing:10) {
            Button {router.refresh();panel = .source} label:{Label("Add source",systemImage:"plus.circle")}.disabled(!router.editable || router.sources.count>=12)
            Button {router.refresh();panel = .destination} label:{Label("Add destination",systemImage:"plus.circle")}.disabled(!router.editable || router.destinations.count>=12)
            Spacer()
            Button {router.refresh()} label:{Label("Refresh",systemImage:"arrow.clockwise")}.help("Scan connected devices and app audio processes")
            Button {panel = .help} label:{Label("Virtual devices",systemImage:"mic.and.signal.meter")}.help("Create independent virtual microphones using the included scripts")
            if router.canPair {
                Button("Mix-minus"){confirmPair=true}.help("Pair each app with a separate virtual input")
            }
            Menu {
                Button("Clear sends",role:.destructive){router.clearSends()}
                Button("Reset patch",role:.destructive){confirmReset=true}.disabled(!router.editable)
            } label:{Image(systemName:"ellipsis.circle")}
            .menuStyle(.borderlessButton)
        }.buttonStyle(.bordered).controlSize(.large).padding(.horizontal,22).padding(.vertical,13)
        .background(surface.opacity(0.65))
    }
    var emptyState:some View {
        VStack(spacing:18) {
            Spacer()
            HStack(spacing:12) {
                emptyTile(icon:"mic.fill",title:"Sources",sub:"Input devices & apps",color:lavender,number:router.sources.count) {panel = .source}
                Image(systemName:"arrow.right").font(.title2).foregroundStyle(.secondary)
                emptyTile(icon:"slider.horizontal.3",title:"Mix",sub:"Individual sends",color:mint,number:router.activeSendCount,action:nil)
                Image(systemName:"arrow.right").font(.title2).foregroundStyle(.secondary)
                emptyTile(icon:"speaker.wave.2.fill",title:"Destinations",sub:"Speakers & virtual mics",color:mint,number:router.destinations.count) {panel = .destination}
            }
            Text("Build your patch").font(.system(size:26,weight:.bold))
            Text("Add at least one source and one destination, then enable the sends you want.\nEvery destination receives its own independent mix.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(5)
            if !router.sources.isEmpty || !router.destinations.isEmpty {
                ScrollView(.horizontal) { HStack {
                    ForEach(router.sources) {s in Button {router.removeSource(s)} label:{Label(s.name,systemImage:"xmark.circle")}}
                    ForEach(router.destinations) {d in Button {router.removeDestination(d)} label:{Label(d.name,systemImage:"xmark.circle")}}
                } }.fixedSize(horizontal:false,vertical:true).disabled(!router.editable)
            }
            Spacer()
        }.frame(maxWidth:.infinity,maxHeight:.infinity).padding(25)
    }
    func emptyTile(icon:String,title:String,sub:String,color:Color,number:Int,action:(()->Void)?) -> some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Image(systemName:icon).font(.system(size:24)).foregroundStyle(color)
                Spacer()
                Text("\(number)").font(.system(.title3,design:.monospaced)).foregroundStyle(.secondary)
            }
            Text(title).font(.headline)
            Text(sub).font(.caption).foregroundStyle(.secondary)
            if let action { Button("Add",action:action).controlSize(.small) }
        }
        .padding(16).frame(width:190,height:140,alignment:.topLeading)
        .background(surface,in:RoundedRectangle(cornerRadius:13))
        .overlay(RoundedRectangle(cornerRadius:13).strokeBorder(line))
    }
    var matrix:some View {
        ScrollView([.horizontal,.vertical]) {
            VStack(alignment:.leading,spacing:9) {
                HStack(alignment:.top,spacing:9) {
                    VStack(alignment:.leading,spacing:8) {
                        HStack {
                            Image(systemName:"arrow.down.right").foregroundStyle(mint)
                            Text("Routing matrix").font(.headline)
                        }
                        Text("SOURCES ↓").font(.system(size:10,weight:.semibold,design:.monospaced)).foregroundStyle(lavender)
                        Text("DESTINATIONS →").font(.system(size:10,weight:.semibold,design:.monospaced)).foregroundStyle(mint)
                        Spacer()
                        Text("Each column is a separate mix.").font(.caption).foregroundStyle(.secondary)
                    }.padding(13).frame(width:sourceWidth,height:174,alignment:.topLeading)
                    ForEach(Array(router.destinations.enumerated()),id:\.element.id) { index,d in
                        destinationCard(d,index:index)
                    }
                }
                ForEach(Array(router.sources.enumerated()),id:\.element.id) { index,s in
                    HStack(spacing:9) {
                        sourceCard(s,index:index)
                        ForEach(router.destinations) {d in routeCell(s,d) }
                    }
                }
            }.padding(22)
        }
    }
    func sourceCard(_ s:Source,index:Int)->some View {
        VStack(alignment:.leading,spacing:9) {
            HStack(alignment:.top,spacing:9) {
                Image(systemName:s.kind == .application ? "app.badge" : "mic.fill")
                    .foregroundStyle(lavender).frame(width:20,height:22)
                VStack(alignment:.leading,spacing:3) {
                    Text(s.name).font(.system(size:13,weight:.semibold)).lineLimit(2)
                    Text(router.isPresent(s) ? (s.kind == .application ? "APPLICATION" : "INPUT DEVICE") : "UNAVAILABLE")
                        .font(.system(size:9,weight:.semibold,design:.monospaced))
                        .foregroundStyle(router.isPresent(s) ? .secondary : warning)
                }
                Spacer(minLength:2)
                Button {router.removeSource(s)} label:{Image(systemName:"xmark").font(.caption)}.buttonStyle(.plain).disabled(!router.editable)
            }
            Meter(value:index<router.inputPeaks.count ? router.inputPeaks[index] : 0,color:lavender)
            if s.kind == .application {
                Toggle("Mute original audio",isOn:Binding(get:{s.muteOriginal},set:{router.setMuteOriginal(s,$0)}))
                    .toggleStyle(.checkbox).font(.caption2).disabled(!router.editable)
                    .help("When captured, prevent direct playback so only selected destination sends are heard")
            } else {
                Text("Physical / loopback input").font(.caption2).foregroundStyle(.secondary)
            }
        }.padding(12).frame(width:sourceWidth,height:120,alignment:.topLeading)
        .background(surface,in:RoundedRectangle(cornerRadius:11)).overlay(RoundedRectangle(cornerRadius:11).strokeBorder(line))
    }
    func destinationCard(_ d:Destination,index:Int)->some View {
        VStack(alignment:.leading,spacing:8) {
            HStack(alignment:.top,spacing:7) {
                let virtual=router.devices.first(where:{$0.uid==d.uid})?.virtual ?? false
                Image(systemName:virtual ? "mic.and.signal.meter.fill" : "speaker.wave.2.fill").foregroundStyle(mint)
                VStack(alignment:.leading,spacing:3) {
                    Text(d.name).font(.system(size:13,weight:.semibold)).lineLimit(2)
                    Text(router.isPresent(d) ? (virtual ? "VIRTUAL MIC" : "OUTPUT DEVICE") : "UNAVAILABLE")
                        .font(.system(size:9,weight:.semibold,design:.monospaced))
                        .foregroundStyle(router.isPresent(d) ? .secondary : warning)
                }
                Spacer(minLength:0)
                Button {router.removeDestination(d)} label:{Image(systemName:"xmark").font(.caption)}.buttonStyle(.plain).disabled(!router.editable)
            }
            Meter(value:index<router.outputPeaks.count ? router.outputPeaks[index] : 0,color:mint)
            HStack(spacing:5) {
                Button {router.setMaster(d,muted:!d.muted)} label:{Image(systemName:d.muted ? "speaker.slash.fill" : "speaker.wave.2")}.buttonStyle(.plain).foregroundStyle(d.muted ? warning : mint).help(d.muted ? "Unmute destination" : "Mute destination")
                Slider(value:Binding(get:{d.master},set:{router.setMaster(d,level:$0)}),in:0...1).tint(mint)
                Text("\(Int(d.master*100))%").font(.system(size:10,design:.monospaced)).foregroundStyle(.secondary)
            }
            Text("Mix-minus exclusion").font(.caption2).foregroundStyle(.secondary)
            Picker("Exclude",selection:Binding<UUID?>(get:{d.excludedSource},set:{router.exclude($0,from:d)})) {
                Text("None").tag(UUID?.none)
                ForEach(router.sources){s in Text(s.name).tag(Optional(s.id))}
            }.labelsHidden().controlSize(.small).frame(maxWidth:.infinity)
        }.padding(12).frame(width:busWidth,height:174,alignment:.topLeading)
        .background(surface,in:RoundedRectangle(cornerRadius:11)).overlay(RoundedRectangle(cornerRadius:11).strokeBorder(line))
    }
    func routeCell(_ s:Source,_ d:Destination)->some View {
        let send=router.send(s,d), blocked=router.blocked(s,d), active=send.enabled && !blocked
        return VStack(alignment:.leading,spacing:10) {
            HStack(spacing:7) {
                if blocked {
                    Image(systemName:"lock.shield.fill").foregroundStyle(.secondary)
                    Text("Excluded").font(.system(size:11,weight:.semibold)).foregroundStyle(.secondary)
                } else {
                    Toggle(isOn:Binding(get:{send.enabled},set:{router.setSend(s,d,enabled:$0)})) {
                        Text(active ? (router.running ? "Sending" : "Enabled") : "Off").font(.system(size:11,weight:.semibold))
                    }.toggleStyle(.switch).tint(mint).controlSize(.small)
                }
                Spacer(minLength:0)
                if active {Circle().fill(mint).frame(width:6,height:6)}
            }
            HStack(spacing:5) {
                Slider(value:Binding(get:{send.level},set:{router.setSend(s,d,level:$0)}),in:0...1)
                    .tint(active ? mint : .gray).disabled(!active)
                Text("\(Int(send.level*100))%").font(.system(size:11,design:.monospaced)).foregroundStyle(active ? mint : .secondary)
            }
            HStack(spacing:4) {
                Image(systemName:blocked ? "shield.checkerboard" : "arrow.turn.up.right").font(.system(size:10))
                Text(blocked ? "Feedback protection" : active ? (d.muted ? "Destination muted" : "Independent send") : "Send disabled").font(.caption2)
            }.foregroundStyle(.secondary)
        }.padding(13).frame(width:busWidth,height:120,alignment:.topLeading)
        .background(active ? mint.opacity(0.075) : surface.opacity(0.55),in:RoundedRectangle(cornerRadius:11))
        .overlay(RoundedRectangle(cornerRadius:11).strokeBorder(active ? mint.opacity(0.35) : line))
    }
    var footer:some View {
        HStack(spacing:14) {
            Circle().fill(router.running ? mint : .gray).frame(width:7,height:7)
            Text(router.status).font(.system(size:11)).foregroundStyle(.secondary)
            Spacer()
            Text("\(router.sources.count) sources  ·  \(router.destinations.count) destinations  ·  \(router.activeSendCount) sends")
                .font(.system(size:11,weight:.medium,design:.monospaced)).foregroundStyle(.secondary)
            if router.running {
                Text("XRuns \(router.xruns)").font(.system(size:11,design:.monospaced)).foregroundStyle(router.xruns>0 ? warning : .secondary)
                    .help("Active-send underruns and real-time callback errors since start")
            }
            Button {router.clearSends()} label:{Label("All sends off",systemImage:"speaker.slash")}.buttonStyle(.borderless).tint(warning)
        }.padding(.horizontal,22).padding(.vertical,12)
    }
}
private struct Meter:View {
    var value:Float
    var color:Color
    var body:some View {
        let normalized = value <= 0.0001 ? 0 : max(0,min(1,(20*log10(Double(value))+60)/60))
        HStack(spacing:2.5) {
            ForEach(0..<20,id:\.self) { i in
                RoundedRectangle(cornerRadius:1.5)
                    .fill(Double(i)/20 < normalized ? (i>=19 ? Color.red : i>=16 ? warning : color) : Color.white.opacity(0.07))
                    .frame(height:7)
            }
        }.accessibilityLabel("Peak level").accessibilityValue(value <= 0.0001 ? "Silent" : "\(Int(20*log10(Double(value)))) decibels")
    }
}
@MainActor
private struct AddEndpoint:View {
    @ObservedObject var router:RouterModel
    let isSource:Bool
    @Environment(\.dismiss) private var dismiss
    @ViewState private var apps=false
    @ViewState private var query=""
    @ViewState private var mute=true
    private func match(_ text:String)->Bool {query.isEmpty || text.localizedCaseInsensitiveContains(query)}
    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            HStack {
                VStack(alignment:.leading,spacing:4) {
                    Text(isSource ? "Add a source" : "Add a destination").font(.title2.bold())
                    Text(isSource ? "Choose an input device or a running audio application." : "Every selected output device is a separate mix bus.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done"){dismiss()}.keyboardShortcut(.cancelAction)
            }
            if isSource {
                Picker("Source type",selection:$apps) {Text("Audio devices").tag(false);Text("Application audio").tag(true)}.pickerStyle(.segmented)
                if apps {
                    Toggle("Mute application's direct playback while routing",isOn:$mute)
                    Text("Start playing audio in the app, then refresh. Helper processes may appear under separate bundle names.").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                TextField("Search…",text:$query).textFieldStyle(.roundedBorder)
                Button {router.refresh()} label:{Label("Refresh",systemImage:"arrow.clockwise")}
            }
            ScrollView {
                LazyVStack(spacing:8) {
                    if isSource && apps {
                        let list=router.processes.filter {match($0.name+" "+$0.detail)}
                        if list.isEmpty {Text("No matching audio processes. Play audio in the app and refresh.").foregroundStyle(.secondary).padding()}
                        ForEach(list) {p in
                            let exists=router.sources.contains { $0.kind == .application && $0.key==p.id }
                            choice(icon:"waveform",name:p.name,detail:p.detail,exists:exists) {router.add(p,mute:mute);dismiss()}
                        }
                    } else {
                        let list=router.devices.filter { (isSource ? $0.inputs>0 : $0.outputs>0) && match($0.name+" "+$0.uid) }
                        if list.isEmpty {Text("No matching audio devices. Connect one and refresh.").foregroundStyle(.secondary).padding()}
                        ForEach(list){d in
                            let exists=isSource ? router.sources.contains {$0.kind == .device && $0.key==d.uid} : router.destinations.contains {$0.uid==d.uid}
                            choice(icon:d.virtual ? "mic.and.signal.meter" : isSource ? "mic.fill" : "speaker.wave.2.fill",
                                   name:d.name,detail:d.detail+(d.virtual ? " · Virtual loopback" : ""),exists:exists) {
                                if isSource {router.add(d)} else {router.addDestination(d)}
                                dismiss()
                            }
                        }
                    }
                }
            }
            Text("Devices are identified by their Core Audio UID. Changes to connected devices require stopping and restarting an active patch.").font(.caption).foregroundStyle(.secondary)
        }.padding(24).frame(width:610,height:510).background(ink)
        .onAppear {router.refresh()}
    }
    func choice(icon:String,name:String,detail:String,exists:Bool,action:@escaping ()->Void)->some View {
        Button(action:action) {
            HStack(spacing:12) {
                Image(systemName:icon).font(.title3).foregroundStyle(mint).frame(width:34)
                VStack(alignment:.leading,spacing:4) {
                    Text(name).fontWeight(.semibold).lineLimit(1)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Image(systemName:exists ? "checkmark.circle.fill" : "plus.circle.fill").font(.title3).foregroundStyle(exists ? .secondary : mint)
            }.padding(12).background(surface,in:RoundedRectangle(cornerRadius:9))
        }.buttonStyle(.plain).disabled(exists || !router.editable)
    }
}
@MainActor
private struct SetupHelp:View {
    @ObservedObject var router:RouterModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var copied=false
    var body:some View {
        VStack(alignment:.leading,spacing:17) {
            HStack {
                Text("Virtual microphones & setup").font(.title2.bold())
                Spacer()
                Button("Done"){dismiss()}.keyboardShortcut(.cancelAction)
            }
            HStack {
                Image(systemName:"mic.and.signal.meter").font(.title).foregroundStyle(mint)
                VStack(alignment:.leading) {
                    Text("\(router.virtualCount) duplex virtual device(s) found").font(.headline)
                    Text("Each virtual loopback device is a separate selectable microphone.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh"){router.refresh()}
            }.padding(15).background(surface,in:RoundedRectangle(cornerRadius:12))
            Text("Install additional virtual endpoints").font(.headline)
            Text("From the downloaded project folder, run the included installer in Terminal. Admin approval is required to install a Core Audio HAL driver. Reboot, then add its device as a destination.")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack {
                Text("./Scripts/virtual-mics.sh install 2").font(.system(.body,design:.monospaced)).textSelection(.enabled)
                Spacer()
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("./Scripts/virtual-mics.sh install 2",forType:.string)
                    copied=true
                }
            }.padding(11).background(raised,in:RoundedRectangle(cornerRadius:8))
            Divider()
            Text("Mix-minus").font(.headline)
            Text("Set a virtual destination’s exclusion to the application that will consume it. Enable all other desired sources. In that application, select this virtual device as its microphone. Disable direct playback for captured apps and route them to headphones or speakers instead.")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Text("macOS provides only one system default input. Apps must expose separate mic selectors for two simultaneous independent virtual inputs. Avoid physical speaker-to-mic and app-level feedback loops.").foregroundStyle(warning).font(.callout).fixedSize(horizontal:false,vertical:true)
            Spacer()
        }.padding(24).frame(width:630,height:495).background(ink)
    }
}
