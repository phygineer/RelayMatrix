import Foundation
import CoreAudio
@main struct ModelTests {
    @MainActor static func main() {
        let domain = UUID().uuidString
        let store = UserDefaults(suiteName: domain)!
        defer { store.removePersistentDomain(forName: domain) }
        let model = RouterModel(defaults:store)
        func device(_ uid:String, _ virtual:Bool) -> HardwareDevice {
            HardwareDevice(id:1,uid:uid,name:uid,inputs:2,outputs:2,rate:48000,virtual:virtual)
        }
        let mic=device("Mic",false), a=device("A",true), b=device("B",true), monitor=device("Monitor",false)
        model.devicesForTesting([mic,a,b,monitor])
        model.add(mic)
        for name in ["First","Second"] {
            model.add(AudioProcessGroup(id:name,name:name,objects:[],pids:[]),mute:true)
        }
        for d in [a,b,monitor] { model.addDestination(d) }
        assert(model.canPair)
        model.pairApplications()
        let restored=RouterModel(defaults:store)
        assert(restored.activeSendCount==6)
        for (i,s) in restored.sources.enumerated() {
            for (j,d) in restored.destinations.enumerated() {
                assert(restored.blocked(s,d) == (i==j+1))
                assert(restored.send(s,d).enabled == (i != j+1 && !(i==0 && j==2)))
                if i==j+1 {
                    restored.setSend(s,d,enabled:true)
                    assert(!restored.send(s,d).enabled)
                }
            }
        }
        model.resetPatch()
        for d in [a,b] { model.add(d); model.addDestination(d) }
        assert(model.blocked(model.sources[0],model.destinations[0]))
        model.setSend(model.sources[0],model.destinations[1],enabled:true)
        model.setSend(model.sources[1],model.destinations[0],enabled:true)
        assert(model.error != nil && model.activeSendCount==1)
        print("PASS: saved 3×3 mix-minus, locked sends and virtual loop rejection")
    }
}
