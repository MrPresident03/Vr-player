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

    // MARK: - Volume
    //
    // The headset's own volume, which macOS keeps for it and the volume keys
    // change too. Both a real control and macOS's stand-in for one are used

    // Looked up again only when it is gone: this is asked several times a second
    private static var known: Device?
    private static var lookedUp = 0.0
    private static var device: Device? {
        if let known, isAlive(known.id) { return known }
        let now = Date.timeIntervalSinceReferenceDate
        guard now - lookedUp > 3 else { return nil }
        lookedUp = now
        known = find()
        return known
    }

    private static var volumeAddresses: [AudioObjectPropertyAddress] {
        [address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput),
         AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                    mScope: kAudioObjectPropertyScopeOutput, mElement: 1),
         AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                    mScope: kAudioObjectPropertyScopeOutput, mElement: 2),
         address(AudioObjectPropertySelector(0x766D_7663), kAudioObjectPropertyScopeOutput)] // 'vmvc'
    }

    static var isDefaultOutput: Bool { device.map { $0.id == defaultOutput() } ?? false }

    // nil — no headset, or it has no volume of its own
    static var volume: Float? {
        guard let id = device?.id else { return nil }
        for var addr in volumeAddresses where AudioObjectHasProperty(id, &addr) {
            var value: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr {
                return isMuted(id) ? 0 : value
            }
        }
        return nil
    }

    static func setVolume(_ wanted: Float) -> Bool {
        guard let id = device?.id else { return false }
        var value = Float32(max(0, min(1, wanted)))
        var done = false
        for var addr in volumeAddresses where AudioObjectHasProperty(id, &addr) {
            guard AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
            else { continue }
            done = true
            // The left and right channels are the only ones set one by one
            if addr.mElement == kAudioObjectPropertyElementMain { break }
        }
        guard done else { return false }
        if value > 0 {
            if isMuted(id) { setMuted(id, false) }
            UserDefaults.standard.set(value, forKey: "headsetVolume")
        }
        last = volume
        return true
    }

    // Before a video starts: a headset turned all the way down gets its last
    // volume back
    static func makeAudible() {
        guard let now = volume, now < 0.02 else { return }
        let before = UserDefaults.standard.object(forKey: "headsetVolume") as? Float ?? 0.5
        if setVolume(max(0.2, before)) {
            print("[audio] the headset was silent: volume back to \(Int(max(0.2, before) * 100))%")
        }
    }

    // Once a second: changes made by something else, for the log
    private static var last: Float?
    static func noteChanges() {
        let now = volume
        defer { last = now }
        guard let now, let last, abs(now - last) > 0.005 else { return }
        print("[audio] headset volume \(Int((last * 100).rounded()))% → \(Int((now * 100).rounded()))%, not by the player")
    }

    private static func isAlive(_ id: AudioDeviceID) -> Bool {
        var addr = address(kAudioDevicePropertyDeviceIsAlive)
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &alive) == noErr && alive != 0
    }

    private static func isMuted(_ id: AudioDeviceID) -> Bool {
        var addr = address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectHasProperty(id, &addr)
            && AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &muted) == noErr && muted != 0
    }

    private static func setMuted(_ id: AudioDeviceID, _ on: Bool) {
        var addr = address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
        var muted: UInt32 = on ? 1 : 0
        _ = AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &muted)
    }

    // MARK: - The Mac's output
    //
    // Web pages play through whatever output the Mac is set to; there is no way
    // to send one page elsewhere. So while the browser (or the Mac's own screens)
    // is in use in the headset the Mac's output is the headset, and afterwards
    // what it was before

    private static let savedKey = "outputBeforeBrowser"

    static func takeOverOutput() {
        guard UserDefaults.standard.string(forKey: savedKey) == nil, let headset = find(),
              let current = defaultOutput(), current != headset.id,
              let uid = text(current, kAudioDevicePropertyDeviceUID) else { return }
        UserDefaults.standard.set(uid, forKey: savedKey)
        if setDefaultOutput(headset.id) {
            print("[audio] Mac sound output: \(headset.name), volume \(volume.map { "\(Int($0 * 100))%" } ?? "unknown")")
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
