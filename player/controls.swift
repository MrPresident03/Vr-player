// What the panel, the keys and the headset sensor act on: the open file or
// site video, or the video of a web page being watched in VR.
import AVFoundation

protocol PlaybackControls: AnyObject {
    var isPaused: Bool { get }
    var position: Double { get }  // seconds
    var length: Double? { get }   // nil — unknown or live
    func pause()
    func play(rate: Float)
    func seek(toSeconds: Double)
    func seek(bySeconds: Double)
}

extension VideoSource: PlaybackControls {
    var isPaused: Bool { player.rate == 0 }

    var position: Double {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? seconds : 0
    }

    var length: Double? {
        guard let duration = player.currentItem?.duration, duration.isNumeric, duration.seconds > 0 else { return nil }
        return duration.seconds
    }

    func pause() { player.pause() }
    func play(rate: Float) { player.rate = rate }

    func seek(toSeconds seconds: Double) {
        let end = length ?? .infinity
        seek(to: CMTime(seconds: max(0, min(seconds, end)), preferredTimescale: 600))
    }

    // Adds up from the target of a seek still in flight, so a burst of key
    // presses isn't computed from the stale position
    func seek(bySeconds seconds: Double) {
        seek(toSeconds: (pendingSeek ?? player.currentTime()).seconds + seconds)
    }
}
