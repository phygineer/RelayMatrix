import Cocoa
import AVFoundation
import CoreAudio
@main struct Probe {
 @MainActor static func main() async throws {
  let r = RouterModel()
  r.resetPatch()
  defer {r.stop();r.resetPatch()}
  guard let mic=r.devices.first(where:{$0.inputs>0 && $0.name.contains("AirPods")}) else {print("Connect AirPods");return}
  guard let out=r.devices.first(where:{$0.outputs>0 && $0.name.contains("AirPods")}) else {print("Connect AirPods");return}
  let v=r.devices.filter{["RelayMic012ch_UID","RelayMic022ch_UID"].contains($0.uid)}
  guard v.count==2 else {print("Need both RelayMics");return}
  guard let speaker=r.devices.first(where:{$0.outputs>0 && Hardware.uint($0.id,kAudioDevicePropertyTransportType)==kAudioDeviceTransportTypeBuiltIn}) else {print("Need built-in output");return}
  let dir=Bundle.main.bundleURL.deletingLastPathComponent()
  guard Hardware.uint(Hardware.system,kAudioHardwarePropertyDefaultOutputDevice)==out.id else {
    print("Use AirPods for default output");return
  }
  guard await AVCaptureDevice.requestAccess(for:.audio) else {print("Need microphone access");return}
  // Exercise both directions of a profile switch while an output graph is live.
  if out.rate == 48000 {
    r.add(v[0])
    r.addDestination(out)
    r.setSend(r.sources[0],r.destinations[0],enabled:true)
    r.setMaster(r.destinations[0],muted:true)
    await r.start()
    guard r.running else {print(r.error ?? "start failed");return}
    var code:Int32=0
    guard let hold=rm_prime_inputs([mic.id],1,&code) else {print(code);return}
    var held=true
    defer {if held {rm_engine_destroy(hold)}}
    for expected in [24000.0,48000.0] {
      if expected==48000 {rm_engine_destroy(hold);held=false}
      var reconnected=false, ticks=0
      for _ in 0..<100 {
        try await Task.sleep(nanoseconds:100_000_000)
        r.meterTick()
        if r.starting {reconnected=true}
        if let error=r.error {print(error);return}
        if reconnected && r.running && r.devices.contains(where:{$0.uid==out.uid && $0.rate==expected}) {
          ticks+=1
          if ticks>=12 {break}
        }
      }
      print("Profile",expected,"recovered ticks",ticks,"muted",r.destinations[0].muted)
      guard ticks>=12, r.destinations[0].muted else {return}
    }
    r.stop()
    r.resetPatch()
    r.refresh()
  }
  var players=[Process]()
  defer {for p in players where p.isRunning {p.terminate()}}
  for path in ["/usr/bin/afplay",dir.appendingPathComponent("player").path] {
    let p=Process()
    p.executableURL=URL(fileURLWithPath:path)
    let tone=dir.appendingPathComponent("tone-\(players.count).wav")
    let format=AVAudioFormat(standardFormatWithSampleRate:48000,channels:1)!
    let samples=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:48000*30)!
    samples.frameLength=samples.frameCapacity
    let hz=players.isEmpty ? 400.0 : 650.0
    for j in 0..<Int(samples.frameLength) {
      samples.floatChannelData![0][j]=0.006*Float(sin(Double(j)*2*Double.pi*hz/48000))
    }
    try AVAudioFile(forWriting:tone,settings:format.settings).write(from:samples)
    p.arguments=[tone.path]
    try p.run()
    players.append(p)
  }
  try await Task.sleep(nanoseconds:800000000)
  r.refresh()
  r.add(mic)
  for p in players {
   guard let group=r.processes.first(where:{$0.pids.contains(p.processIdentifier)}) else {print("missing process");return}
   print(group.id)
   r.add(group,mute:true)
  }
  for d in v+[out] {r.addDestination(d)}
  guard r.canPair else {print("invalid patch");return}
  r.pairApplications()
  r.setMaster(r.destinations[2],level:0.05)
  for i in 0..<2 {r.setSend(r.sources[0],r.destinations[i],enabled:false)}
  await r.start()
  guard r.running else {print(r.error ?? "failed");return}
  var err:Int32=0
  guard let reader=rm_engine_create(v.map{$0.id},nil,2,[speaker.id],1,&err) else {print(err);return}
  defer {rm_engine_destroy(reader)}
  rm_engine_master(reader,0,0)
  guard rm_engine_start(reader)==0 else {print("Cannot start reader");return}
  var passed=0
  for i in 0..<60 {
    try await Task.sleep(nanoseconds:100000000)
    r.meterTick()
    guard r.running else {print(r.error ?? "stopped");return}
    let a=rm_engine_input_peak(reader,0), b=rm_engine_input_peak(reader,1)
    let monitor=r.outputPeaks[2]
    if [10,22,36,48,59].contains(i) {
      print(i,r.inputPeaks,r.outputPeaks,a,b,r.xruns)
      let actual=[a>0,b>0,monitor>0]
      let expected=[10:[true,true,true],22:[true,false,true],36:[false,true,true],
                    48:[true,true,false],59:[false,false,false]]
      if actual==expected[i] {passed+=1}
    }
    if i==12 {r.setSend(r.sources[1],r.destinations[1],enabled:false)}
    if i==25 {
      r.setSend(r.sources[2],r.destinations[0],enabled:false)
      r.setSend(r.sources[1],r.destinations[1],enabled:true)
    }
    if i==38 {
      r.clearSends()
      for j in 0..<2 {r.setSend(r.sources[0],r.destinations[j],enabled:true)}
    }
    if i==50 {r.clearSends()}
  }
  if passed==5 {print("PASS: live mix-minus")}
 }
}
