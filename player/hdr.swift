import Foundation

// HDR and wide-colour videos (iPhone, 360° cameras' 10-bit mode, HDR films).
// Their numbers mean another brightness and other colours than an ordinary
// video's, and nothing between the shader and the headset's panel converts
// them: shown as they are, they look flat, dull and dim. So they become what an
// ordinary video of the same scene would have, by a table the shader looks up.

struct VideoColours: Equatable {
    // How brightness is written down
    enum Light { case ordinary, hlg, pq }
    var light = Light.ordinary
    // BT.2020's colours instead of BT.709's
    var wide = false

    var isOrdinary: Bool { light == .ordinary && !wide }

    var label: String {
        switch light {
        case .hlg: return "HDR (HLG)"
        case .pq: return "HDR (PQ)"
        case .ordinary: return wide ? "wide colours" : "ordinary colours"
        }
    }

    // MARK: The conversion

    // White paper in an HDR video, in cd/m² (ITU-R BT.2408); 1 from here on
    private static let white = 203.0
    // How the light of a normal video is written down (BT.1886)
    private static let gamma = 2.4
    // Up to here nothing is changed; what is brighter shares the rest
    private static let knee = 0.5

    // The brightest light there can be
    private var peak: Double {
        switch light {
        case .ordinary: return 1
        case .hlg: return 1000 / Self.white
        case .pq: return 4000 / Self.white
        }
    }

    // The light one of the three numbers of a pixel stands for. HLG's is still
    // the light in front of the camera (see rendered)
    private func decoded(_ v: Double) -> Double {
        switch light {
        case .ordinary:
            return pow(v, Self.gamma)
        case .hlg:
            return v <= 0.5 ? v * v / 3 : (exp((v - 0.55991073) / 0.17883277) + 0.28466892) / 12
        case .pq:
            let p = pow(v, 1 / 78.84375)
            return pow(max(p - 0.8359375, 0) / (18.8515625 - 18.6875 * p), 1 / 0.1593017578125) * 10000 / Self.white
        }
    }

    private func luma(_ c: SIMD3<Double>) -> Double { 0.2627 * c.x + 0.6780 * c.y + 0.0593 * c.z }

    // HLG leaves it to the screen to add contrast
    private func rendered(_ c: SIMD3<Double>) -> SIMD3<Double> {
        guard light == .hlg else { return c }
        let y = luma(c)
        return y > 0 ? c * (pow(y, 0.2) * peak) : c
    }

    private func softened(_ x: Double) -> Double {
        guard peak > 1, x > Self.knee else { return min(x, 1) }
        let room = 1 - Self.knee, t = (x - Self.knee) / room, most = (peak - Self.knee) / room
        return min(Self.knee + room * t * (1 + t / (most * most)) / (1 + t), 1)
    }

    private func ordinary(_ light: SIMD3<Double>) -> SIMD3<Double> {
        var c = rendered(light)
        let top = c.max()
        if peak > 1, top > Self.knee {
            // Half keeps the colour, half lets bright lights go white, as film does
            let each = SIMD3(softened(c.x), softened(c.y), softened(c.z))
            c = 0.5 * (c * (softened(top) / top) + each)
        }
        if wide {
            c = SIMD3(1.660491 * c.x - 0.587641 * c.y - 0.072850 * c.z,
                      -0.124550 * c.x + 1.132900 * c.y - 0.008349 * c.z,
                      -0.018151 * c.x - 0.100579 * c.y + 1.118730 * c.z)
            // Colours an ordinary video can't have: half way towards grey, the
            // rest is cut off. Only cutting would change their hue
            let y = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
            let low = min(c.min(), 0), high = max(c.max(), 1)
            var keep = 1.0
            if low < 0 { keep = min(keep, max(y, 0) / max(y - low, 1e-9)) }
            if high > 1 { keep = min(keep, max(1 - y, 0) / max(high - y, 1e-9)) }
            if keep < 1 { c = SIMD3(repeating: y) + (c - SIMD3(repeating: y)) * ((1 + keep) / 2) }
        }
        func written(_ x: Double) -> Double { pow(min(max(x, 0), 1), 1 / Self.gamma) }
        return SIMD3(written(c.x), written(c.y), written(c.z))
    }

    // One colour, 0…1 each
    func converted(_ c: SIMD3<Double>) -> SIMD3<Double> {
        ordinary(SIMD3(decoded(c.x), decoded(c.y), decoded(c.z)))
    }

    // The answers for size³ colours as RGBA, red changing fastest, then green
    func table(size: Int = VideoColours.tableSize) -> [Float16] {
        let steps = (0..<size).map { decoded(Double($0) / Double(size - 1)) }
        var all: [Float16] = []
        all.reserveCapacity(size * size * size * 4)
        for b in steps {
            for g in steps {
                for r in steps {
                    let c = ordinary(SIMD3(r, g, b))
                    all.append(Float16(c.x))
                    all.append(Float16(c.y))
                    all.append(Float16(c.z))
                    all.append(1)
                }
            }
        }
        return all
    }

    // With 48, dark strong colours were up to 3 % off
    static let tableSize = 80
}
