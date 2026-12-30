// The headset's sound output, and the Mac's own choice of output.
import CoreAudio
import Foundation

enum HeadsetAudio {
    struct Device {
        let id: AudioDeviceID
        let uid: String
        let name: String
    }

    // The "PS VR2" output. The headset shows up as more than one device under
    // this name, including its input-only mic. Routing AVPlayer's output to a
    // device with no output streams silently breaks audio rendering — which
    // stalls playback entirely, since AVPlayer's clock is normally driven by
    // the audio output
    static func find() -> Device? {
        for id in devices() {
            guard let name = text(id, kAudioObjectPropertyName),
                  name.contains("PS VR2") || name.contains("PSVR2") else { continue }
            guard hasOutput(id) else {
                print("[audio] skipping input-only device: \(name)")
                continue
            }
            guard let uid = text(id, kAudioDevicePropertyDeviceUID) else { continue }
            return Device(id: id, uid: uid, name: name)
        }
        return nil
    }

    // MARK: - The Mac's output
    //
    // Web pages play through whatever output the Mac is set to; there is no way
    // to send one page elsewhere. So while the browser is in use in the headset
    // the Mac's output is the headset, and afterwards what it was before

    private static let savedKey = "outputBeforeBrowser"

    static func takeOverOutput() {
        guard UserDefaults.standard.string(forKey: savedKey) == nil, let headset = find(),
              let current = defaultOutput(), current != headset.id,
              let uid = text(current, kAudioDevicePropertyDeviceUID) else { return }
        UserDefaults.standard.set(uid, forKey: savedKey)
        if setDefaultOutput(headset.id) {
            print("[audio] Mac sound output: \(headset.name), for the browser")
        } else {
            UserDefaults.standard.removeObject(forKey: savedKey)
        }
    }

    // Also at launch, in case the player went down with the browser open
    static func giveBackOutput() {
        guard let uid = UserDefaults.standard.string(forKey: savedKey) else { return }
        UserDefaults.standard.removeObject(forKey: savedKey)
        // Chosen by hand in the meantime: leave it
        guard let headset = find()?.id, defaultOutput() == headset else { return }
        if let id = devices().first(where: { text($0, kAudioDevicePropertyDeviceUID) == uid }), setDefaultOutput(id) {
            print("[audio] Mac sound output is back to \(text(id, kAudioObjectPropertyName) ?? "what it was")")
        }
    }

    // MARK: - CoreAudio

    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func devices() -> [AudioDeviceID] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func text(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0)
        }
        return status == noErr ? value as String : nil
    }

    private static func hasOutput(_ id: AudioDeviceID) -> Bool {
        var addr = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr && size > 0
    }

    private static func defaultOutput() -> AudioDeviceID? {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    private static func setDefaultOutput(_ id: AudioDeviceID) -> Bool {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        var id = id
        return AudioObjectSetPropertyData(system, &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id) == noErr
    }
}
