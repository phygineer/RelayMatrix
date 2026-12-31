import AVFoundation
let p=try AVAudioPlayer(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))
p.numberOfLoops = -1
p.play()
Thread.sleep(forTimeInterval:60)
