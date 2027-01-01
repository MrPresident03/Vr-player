// The Mac's screens as one picture in the headset: where each of them lies in
// it, how large it is, and how to keep the mouse on them. Foundation only —
// also built by `make test`
import Foundation

struct DeskLayout: Equatable {
    struct Screen: Equatable {
        let id: UInt32
        let frame: CGRect // in points, y down, as macOS has arranged them
        let scale: Double // pixels in a point
    }

    // A screen's place in the picture, in pixels
    struct Part: Equatable {
        let id: UInt32
        let x: Int, y: Int, width: Int, height: Int
    }

    let screens: [Screen]
    // Around all of them, in points
    let bounds: CGRect
    let width: Int, height: Int
    let parts: [Part]

    // No larger than this, whatever is connected
    static let widest = 8192.0, tallest = 4320.0

    init(screens: [Screen]) {
        self.screens = screens
        let all = screens.reduce(CGRect.null) { $0.union($1.frame) }
        bounds = all.isNull ? .zero : all
        guard !screens.isEmpty, bounds.width > 0, bounds.height > 0 else {
            (width, height, parts) = (0, 0, [])
            return
        }
        // As sharp as the sharpest of them
        let scale = min(screens.map(\.scale).max() ?? 1, Self.widest / bounds.width, Self.tallest / bounds.height)
        let box = bounds
        func pixels(_ points: CGFloat) -> Int { Int((Double(points) * scale).rounded()) }
        width = pixels(box.width)
        height = pixels(box.height)
        parts = screens.map { screen in
            // Edges are rounded, not sizes: neighbours must not overlap or leave a gap
            let x = pixels(screen.frame.minX - box.minX), y = pixels(screen.frame.minY - box.minY)
            return Part(id: screen.id, x: x, y: y, width: pixels(screen.frame.maxX - box.minX) - x,
                        height: pixels(screen.frame.maxY - box.minY) - y)
        }
    }

    // How much of the view it takes up at first, in degrees: then text is as
    // large on any monitor. The headset shows about 19 pixels in a degree
    static let pointsPerDegree = 24.0
    static let degrees: ClosedRange<Float> = 40...200
    var usualDegrees: Float { Float(max(50, min(150, (bounds.width / Self.pointsPerDegree).rounded()))) }

    // Half the width along the bend, and half the height, in units of the distance
    func halfSize(degrees: Float) -> SIMD2<Float> {
        let half = degrees * .pi / 360
        return SIMD2(half, width > 0 ? half * Float(height) / Float(width) : half)
    }

    // The mouse is not to get lost on the headset's own display, which lies next
    // to the others: the nearest point on one of them
    static func nearest(_ point: CGPoint, on frames: [CGRect]) -> CGPoint? {
        func clamped(_ f: CGRect) -> CGPoint {
            CGPoint(x: min(max(point.x, f.minX), f.maxX - 1), y: min(max(point.y, f.minY), f.maxY - 1))
        }
        func away(_ p: CGPoint) -> CGFloat { (p.x - point.x) * (p.x - point.x) + (p.y - point.y) * (p.y - point.y) }
        return frames.map(clamped).min { away($0) < away($1) }
    }
}
