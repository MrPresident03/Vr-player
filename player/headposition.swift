// Where the head is, not only where it looks: so that the screen and the room
// stay where they are when you lean. Foundation only — also built by `make test`
import Foundation

// q is a unit quaternion, x y z w
func turned(_ v: SIMD3<Float>, by q: SIMD4<Float>) -> SIMD3<Float> {
    let u = SIMD3(q.x, q.y, q.z)
    let t = 2 * crossed(u, v)
    return v + q.w * t + crossed(u, t)
}

private func crossed(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> SIMD3<Float> {
    SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
}

private func size(_ v: SIMD3<Float>) -> Float { (v * v).sum().squareRoot() }

// The headset reports its position in axes of its own. Which they are is known
// from Monado's driver, but a mistake there would double every movement instead
// of undoing it, which makes people sick. So nothing is taken on trust: whoever
// turns the head carries the headset round the neck, to the side it turns to.
// That shows which way is which, and until it has, the position is not used
struct HeadAxes: Equatable {
    // Quarter turns about the upright axis between Monado's axes and what was seen
    private(set) var quarter: Int?
    // Up and down fit too
    private(set) var upright = false

    private var along = SIMD2<Float>.zero, mirrored = SIMD2<Float>.zero
    private var turns: Float = 0, moves: Float = 0
    private var candidate: Int?, lasted = 0
    private var up: Float = 0, nods: Float = 0, lifts: Float = 0
    private var from: (facing: SIMD3<Float>, place: SIMD3<Float>, time: Double)?

    init() {}

    // As they were confirmed the last time ("0", "0u"…)
    init(saved: String?) {
        guard let saved, let digit = saved.first?.wholeNumberValue, (0...3).contains(digit) else { return }
        quarter = digit
        upright = saved.hasSuffix("u")
    }

    var saved: String? { quarter.map { "\($0)" + (upright ? "u" : "") } }

    static func == (a: HeadAxes, b: HeadAxes) -> Bool { a.saved == b.saved }

    static func monado(_ raw: SIMD3<Float>) -> SIMD3<Float> { SIMD3(raw.z, raw.y, -raw.x) }

    static func turn(_ v: SIMD3<Float>, quarter: Int) -> SIMD3<Float> {
        switch quarter & 3 {
        case 1: return SIMD3(v.z, v.y, -v.x)
        case 2: return SIMD3(-v.x, v.y, -v.z)
        case 3: return SIMD3(-v.z, v.y, v.x)
        default: return v
        }
    }

    // In the axes of the head's orientation: x right, y up, z back
    func place(_ raw: SIMD3<Float>) -> SIMD3<Float>? {
        guard let quarter else { return nil }
        var v = Self.turn(Self.monado(raw), quarter: quarter)
        if !upright { v.y = 0 }
        return v
    }

    mutating func forget() { from = nil }

    // facing: the direction the head looks in
    mutating func learn(facing: SIMD3<Float>, raw: SIMD3<Float>, time: Double) {
        let place = Self.monado(raw)
        guard let start = from, time - start.time < 0.6, time > start.time else {
            from = (facing, place, time)
            return
        }
        let a = facing - start.facing, b = place - start.place
        // About 12°, and no jump
        guard (a * a).sum() > 0.044 else { return }
        from = (facing, place, time)
        guard size(b) < 0.5 else { return }

        // The movement as a turned and stretched copy of the change of direction,
        // seen from above
        along += SIMD2(b.x * a.x + b.z * a.z, b.z * a.x - b.x * a.z)
        mirrored += SIMD2(b.x * a.x - b.z * a.z, b.z * a.x + b.x * a.z)
        turns += a.x * a.x + a.z * a.z
        moves += b.x * b.x + b.z * b.z
        up += a.y * b.y
        nods += a.y * a.y
        lifts += b.y * b.y
        decide()
        // What is new counts for more
        if turns > 2 { along /= 2; mirrored /= 2; turns /= 2; moves /= 2 }
        if nods > 1 { up /= 2; nods /= 2; lifts /= 2 }
    }

    private mutating func decide() {
        let strength = (along * along).sum().squareRoot(), other = (mirrored * mirrored).sum().squareRoot()
        if turns > 0.45, moves > 0 {
            let angle = atan2(along.y, along.x) / (.pi / 2)
            let nearest = angle.rounded(), fits = strength / (turns * moves).squareRoot()
            // Seen from above, the angle runs from x (right) to z (back)
            let seen = (Int(nearest) + 4) & 3
            // Any other arrangement than the known one has to prove itself, and
            // nothing is believed that does not last for several more turns
            let fit = seen == 0 ? fits > 0.65 : fits > 0.85 && turns > 0.9
            if fit, strength > 0.8 * other, (0.08...0.5).contains(strength / turns), abs(angle - nearest) < 0.25 {
                lasted = seen == candidate ? lasted + 1 : 0
                candidate = seen
                if seen != quarter, lasted >= (seen == 0 ? 6 : 15) {
                    upright = seen == 0
                    quarter = seen
                }
            } else {
                candidate = nil
            }
            if quarter != nil, turns > 1.2, fits > 0.7, seen != quarter, abs(angle - nearest) < 0.25 {
                // What was believed does not fit any more
                quarter = nil
            }
        }
        if nods > 0.12, lifts > 0, quarter != nil {
            let fits = up / (nods * lifts).squareRoot()
            if fits > 0.6, (0.05...0.6).contains(up / nods) {
                upright = true
            } else if fits < -0.5 {
                upright = false
            }
        }
    }

    // For the log
    var summary: String {
        String(format: "turned the head %.2f, it moved %.0f cm per turn, angle %.0f°, fits %.2f; nodding %.2f, %.0f cm, fits %.2f",
               turns, turns > 0 ? 100 * (along * along).sum().squareRoot() / turns : 0, atan2(along.y, along.x) * 180 / .pi,
               turns * moves > 0 ? (along * along).sum().squareRoot() / (turns * moves).squareRoot() : 0,
               nods, nods > 0 ? 100 * up / nods : 0, nods * lifts > 0 ? up / (nods * lifts).squareRoot() : 0)
    }
}

// The eyes' place in the room, in metres from where the picture was centred
struct HeadPosition {
    var axes: HeadAxes

    // From the neck, about which the head turns, to the eyes and to the point
    // whose position the headset reports (10.5 cm in front of the eyes). The turn
    // is known far more freshly than the position: taken apart, only the slow
    // movement of the neck has to be foreseen
    static let eyes = SIMD3<Float>(0, 0.075, -0.10)
    static let reported = SIMD3<Float>(0, 0.075, -0.205)

    private var neck = SIMD3<Float>.zero, speed = SIMD3<Float>.zero
    private var time: Double?
    private var centre: SIMD3<Float>?
    private var shown = SIMD3<Float>.zero

    init(axes: HeadAxes = HeadAxes()) { self.axes = axes }

    // The picture was centred: from here on
    mutating func recentre() {
        centre = nil
        shown = .zero
    }

    // One report of the headset; time in its own seconds
    mutating func report(raw: SIMD3<Float>, orientation q: SIMD4<Float>, time now: Double, worn: Bool) {
        let before = axes
        if worn {
            axes.learn(facing: turned(SIMD3(0, 0, -1), by: q), raw: raw, time: now)
        } else {
            axes.forget()
        }
        guard let place = axes.place(raw) else {
            time = nil
            return
        }
        var reach = Self.reported
        if !axes.upright { reach.y = 0 }
        var at = place - turned(reach, by: q)
        if !axes.upright { at.y = 0 }
        guard let last = time, now > last, now - last < 0.3, axes == before else {
            // The first one, or after a pause: go on from what is shown
            neck = at
            speed = .zero
            time = now
            centre = nil
            return
        }
        time = now
        let dt = Float(now - last)
        let guess = neck + speed * dt, off = at - guess
        if size(off) > 0.08 {
            // The headset found itself anew: not a movement
            neck = at
            speed = .zero
            if let c = centre { centre = c + off }
            return
        }
        neck = guess + 0.4 * off
        speed += 0.1 * off / dt
    }

    // Where the eyes will be in `ahead` seconds from the last report, with the head
    // turned like that. dt: since the last frame; limit: how far one can lean
    mutating func eyes(orientation q: SIMD4<Float>, ahead: Double, dt: Double, limit: Float) -> SIMD3<Float> {
        guard time != nil else { return shown }
        var reach = turned(Self.eyes, by: q)
        if !axes.upright { reach.y = 0 }
        let at = neck + speed * Float(max(0, min(0.09, ahead))) + reach
        var c = centre ?? at - shown
        // Sitting differently from before slowly becomes the new middle, by a few
        // millimetres a second: too slow to be seen
        let away = at - c, far = size(away)
        if far > 0 { c += away / far * min(far / 30, 0.006) * Float(max(0, min(0.1, dt))) }
        let left = size(at - c)
        if left > limit { c += (at - c) * (1 - limit / left) }
        centre = c
        shown = at - c
        return shown
    }
}
