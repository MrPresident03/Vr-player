// The places to watch in: 360° pictures around the screen; also the rules for
// the mouse wheel, the screen's distance and the on-screen keyboard.
// Foundation only — also built by `make test`
import Foundation

struct Place: Equatable {
    let id: String
    let name: String
    // Which part of the panorama is straight ahead: 0 — its left edge, 0.5 — the middle
    var forward: Float = 0.5
    // How bright the photo is around a film (1 — as taken)
    var light: Float = 0.4
    // Where the screen belongs in this place: degrees above the horizon, and
    // its width where the place has a real screen to cover
    var screenHeight: Float = 0
    var screenWidth: Float?

    // Made for the player (places/ in the repository), with a picture for each eye
    var isOurs = false
    // When you lean, near things move more than far ones: how deep the floor lies
    // below the eyes, and how far away the walls are (0 — no walls), in metres
    var floor: Float = 1.5
    var reach: Float = 0

    // Ours are kept with the app's releases. The photographs come from Poly Haven
    // (polyhaven.com), public domain (CC0). Two of them it lists but no longer
    // has as pictures (404): those were made from its originals
    private static let keptHere: Set<String> = ["umhlanga_sunrise", "moonlit_golf"]
    var download: URL? {
        if Place.builtIn.contains(id) { return nil }
        return URL(string: isOurs || Place.keptHere.contains(id) ? "https://github.com/MrPresident03/Vr-player/releases/download/places-1/\(id).jpg"
                                  : "https://dl.polyhaven.org/file/ph-assets/HDRIs/extra/Tonemapped%20JPG/\(id).jpg")
    }

    // How bright it is with nothing playing
    var lightAlone: Float { isOurs || id == "space" ? 1 : min(1, light * 1.6) }

    static let builtIn: Set<String> = ["space", "dark"]

    static let all: [Place] = [
        Place(id: "jupiter", name: "Jupiter", light: 0.5, screenHeight: -5, screenWidth: 52, isOurs: true, floor: 1.18),
        Place(id: "saturn", name: "Saturn", light: 0.5, screenHeight: -5, screenWidth: 52, isOurs: true, floor: 1.18),
        Place(id: "moon", name: "Moon", light: 0.4, screenHeight: 4, isOurs: true, floor: 1.55),
        Place(id: "northern_lights", name: "Aurora", light: 0.6, screenHeight: 5, isOurs: true, floor: 1.32),
        Place(id: "alps", name: "Mountains", light: 0.4, screenHeight: 5, isOurs: true, floor: 1.32),
        Place(id: "space", name: "Space", light: 0.3, floor: 1e6),
        Place(id: "cinema_hall", name: "Cinema", forward: 0.756, light: 0.3, screenHeight: 4, screenWidth: 54, reach: 9),
        Place(id: "theater_01", name: "Theatre", forward: 0.499, light: 0.3, screenHeight: 14, screenWidth: 60, reach: 12),
        Place(id: "fireplace", name: "Fireside", forward: 0.36, light: 0.55, screenHeight: 4, reach: 3.5),
        Place(id: "shanghai_bund", name: "City lights", forward: 0.62, light: 0.6, screenHeight: 10),
        Place(id: "dark", name: "Dark", light: 0),
        Place(id: "rogland_clear_night", name: "Milky Way", forward: 0.66, light: 0.9, screenHeight: 10),
        Place(id: "umhlanga_sunrise", name: "Beach", forward: 0.6, light: 0.45, screenHeight: 8),
        Place(id: "lake_pier", name: "Lake pier", forward: 0.6, light: 0.4, screenHeight: 8),
        Place(id: "moonlit_golf", name: "Golf course", forward: 0.55, light: 0.75, screenHeight: 8),
    ]

    static func named(_ id: String?) -> Place { all.first { $0.id == id } ?? all.first { $0.id == "space" }! }

    // A finished download is a JPEG of a sensible size, not an error page
    static func isPhoto(_ start: Data, bytes: Int) -> Bool {
        start.starts(with: [0xFF, 0xD8, 0xFF]) && (200_000...150_000_000).contains(bytes)
    }
}

enum ClockPlace: String, CaseIterable {
    case off, screen, view

    var label: String {
        switch self {
        case .off: return "Off"
        case .screen: return "Above screen"
        case .view: return "Always in view"
        }
    }
}

// MARK: - Mouse wheel

enum Wheel {
    // Whole steps in one wheel event. An ordinary mouse reports a slow notch as
    // 0.1 of a line and a fast one as many: every notch counts, none counts for
    // more than 3. A touchpad's small deltas add up in `rest`
    static func steps(delta: Double, precise: Bool, rest: inout Double) -> Int {
        guard delta != 0, delta.isFinite else { return 0 }
        if !precise {
            rest = 0
            return Int(max(1, min(3, abs(delta).rounded()))) * (delta > 0 ? 1 : -1)
        }
        rest += max(-280, min(280, delta)) / 28
        let whole = rest.rounded(.towardZero)
        rest -= whole
        return Int(whole)
    }
}

// MARK: - Screen geometry

// The flat screen has a size and a distance, like a real one. The size is the
// view angle it has at 3 m, so moving it changes how large it looks
enum ScreenGeometry {
    static let nearest: Float = 1, farthest: Float = 15, usual: Float = 3

    // Half its width in tangents of the view angle
    static func halfWidth(sizeDeg: Float, distance: Float) -> Float {
        min(tanf(sizeDeg * .pi / 360) * usual / distance, 2.2)
    }

    // Per-eye shift that puts it at that distance: half the distance between
    // the eyes over the distance. A 3D film stays at 3 m or nearer, or its own
    // background would ask the eyes to turn outwards
    static func eyeShift(distance: Float, film3D: Bool) -> Float {
        0.0315 / (film3D ? min(distance, usual) : distance)
    }
}

// MARK: - Zoom and depth of 180°/360° videos

// The video is on a sphere of radius 1 around the eye. To zoom, the eye moves
// towards or away from what is looked at: away, it all gets smaller, and the
// angle the eyes have to cross for something close shrinks with it. Out of a
// 180° video one can back up right out of the half sphere
enum SphereView {
    static func range(whole: Bool) -> ClosedRange<Float> { (whole ? 0.55 : 0.35)...3 }

    // 1 — as filmed
    static func zoom(_ wanted: Float, whole: Bool) -> Float {
        let range = range(whole: whole)
        return max(range.lowerBound, min(range.upperBound, wanted))
    }

    // Where the eye then is; x right, y up, z backwards, angles in radians
    static func eye(zoom: Float, up: Float, left: Float) -> SIMD3<Float> {
        let step = 1 - 1 / zoom // what is one away is then 1/zoom away
        return SIMD3(-sinf(left) * cosf(up), sinf(up), -cosf(left) * cosf(up)) * step
    }

    // The depth in steps of a quarter of a degree for each eye, + is farther;
    // the number itself is in half turns
    static let depthSteps = -8...24
    static let nearest = depth(steps: depthSteps.lowerBound), farthest = depth(steps: depthSteps.upperBound)
    static func depth(steps: Int) -> Float { Float(steps) / 720 }
    static func steps(_ depth: Float) -> Int { Int((depth * 720).rounded()) }
}

// MARK: - On-screen keyboard

enum KeyCodes {
    // US layout: the key, and whether Shift goes with it
    private static let plain: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, " ": 49, "`": 50,
    ]
    private static let shifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]

    static func key(for character: Character) -> (code: UInt16, shift: Bool)? {
        if let code = plain[character] { return (code, false) }
        if let base = shifted[character], let code = plain[base] { return (code, true) }
        let lower = Character(character.lowercased())
        if lower != character, let code = plain[lower] { return (code, true) }
        return nil
    }

    static let letters = ["1234567890-", "qwertyuiop@", "asdfghjkl'", "zxcvbnm,.?"]
    static let symbols = ["!@#$%^&*()_", "+=/\\|~`{}[]", "-:;\"'<>^*", "#&%$,.?!"]
}
