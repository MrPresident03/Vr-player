// The frames on their way to the headset's display: keeps them few, and knows
// when the next one will be seen. Foundation only — also built by `make test`
import Foundation

// A frame drawn in time is seen `usual` refreshes after the time the display
// link names for it. When the display misses a refresh, the frames behind it
// queue up: from then on every one of them is a refresh older when it is seen,
// and with two of them waiting the player has to wait for the display before it
// can draw at all. Not drawing one frame then costs nothing, as the display goes
// on with those that wait, and the queue is short again
struct FrameQueue {
    private struct Frame {
        let number: Int
        let named: Double // the display link's time for it
        var expected: Double // when it should be seen
    }

    var period: Double {
        didSet { if period != oldValue { self = FrameQueue(period: period) } }
    }
    private var waiting: [Frame] = []
    private var number = 0
    private var last = -1e9 // when the newest frame should be seen
    private(set) var usual = 1
    // How late the frames are at the moment, in refreshes
    private(set) var delay = 1

    private var judgeFrom = 0 // what was drawn before the last skip says nothing about it
    private var lateInARow = 0, earlyInARow = 0
    private var delayBeforeSkip = 0
    private var inVain = 0
    private var retryAt = 0.0, retryAfter = 20.0
    private var skipNext = false
    private var lastSkip = -1e9

    // One frame waits in reserve. Without it a frame is seen 8 ms sooner, but on
    // the owner's Mac mini about one refresh a second then showed nothing new,
    // however calm the player was; with it, one in several seconds
    static let reserve = 1

    // How often the player itself was too late since it was last asked, for the log
    private var lastNamed = 0.0
    private(set) var stallCount = 0

    init(period: Double) { self.period = period }

    mutating func takeStallCount() -> Int {
        defer { stallCount = 0 }
        return stallCount
    }

    // Asked before each frame: leave this one out?
    mutating func shouldSkip(at now: Double) -> Bool {
        if usual > 1, now > retryAt {
            // It may have been a passing state: look again
            usual = 1
            inVain = 2
        }
        guard skipNext else { return false }
        skipNext = false
        // Whatever goes wrong, never more than a few a second
        guard now - lastSkip > 0.25 else { return false }
        lastSkip = now
        lastNamed = 0
        delayBeforeSkip = delay
        judgeFrom = number
        lateInARow = 0
        return true
    }

    // When a frame drawn now for this time of the display link will be seen
    func expected(named: Double, now: Double) -> Double {
        var time = max(named + Double(usual) * period, last + period)
        // It has to be finished a refresh before
        while time - now < period + 0.0035 { time += period }
        return time
    }

    // Returns the frame's number
    mutating func drew(named: Double, now: Double) -> Int {
        if lastNamed > 0, named - lastNamed > 1.5 * period { stallCount += 1 }
        lastNamed = named
        let time = expected(named: named, now: now)
        last = time
        waiting.append(Frame(number: number, named: named, expected: time))
        if waiting.count > 30 { waiting.removeFirst(waiting.count - 30) } // frames that were never seen
        number += 1
        return number - 1
    }

    // The display says when it was seen
    mutating func seen(_ number: Int, at time: Double, now: Double) {
        guard let i = waiting.firstIndex(where: { $0.number == number }) else { return }
        let frame = waiting[i]
        waiting.removeSubrange(...i)
        let error = ((time - frame.expected) / period).rounded() * period
        if error != 0 {
            last += error
            for j in waiting.indices { waiting[j].expected += error }
        }
        guard number >= judgeFrom else { return }
        delay = max(0, min(9, Int(((time - frame.named) / period).rounded())))

        earlyInARow = delay < usual ? earlyInARow + 1 : 0
        if earlyInARow >= 60 {
            usual = delay
            earlyInARow = 0
        }
        lateInARow = delay > usual ? lateInARow + 1 : 0
        if delay <= usual { inVain = 0 }
        guard lateInARow >= 2 else { return }
        lateInARow = 0
        if delayBeforeSkip > 0 {
            inVain = delay >= delayBeforeSkip ? inVain + 1 : 0
            delayBeforeSkip = 0
        }
        if inVain >= 3 {
            // Leaving frames out changes nothing: that is how this display works
            usual = min(delay, 4)
            inVain = 0
            retryAt = now + retryAfter
            retryAfter = min(600, retryAfter * 2)
        } else if delay > usual + Self.reserve {
            skipNext = true
        }
    }
}
