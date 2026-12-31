// The parts of the web browser that are plain rules: addresses, what a page
// says about its video, and the picture format that follows from it.
// Foundation only — also built by `make test`
import Foundation

// MARK: - Addresses

enum WebAddress {
    // What was typed into the address field → where to go: an address, or else a
    // search. nil — nothing typed, or something a browser shouldn't open
    static func destination(for raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*://"#, options: .regularExpression) != nil {
            guard let url = URL(string: text), isWeb(url), url.host?.isEmpty == false else { return nil }
            return url
        }
        let host = text.split(whereSeparator: { "/?#".contains($0) }).first.map(String.init) ?? ""
        let name = host.split(separator: ":").first.map(String.init) ?? ""
        let hasPort = host.range(of: #"^[^:]+:\d+$"#, options: .regularExpression) != nil
        let looksLikeHost = !text.contains(" ")
            && name.range(of: #"^[\p{L}\p{N}.-]+$"#, options: .regularExpression) != nil
            && (hasPort || name == "localhost" || (name.contains(".") && SiteAddress.isHomeNetwork(name))
                || name.range(of: #"\.\p{L}{2,}$"#, options: .regularExpression) != nil)
        if looksLikeHost, let url = URL(string: (SiteAddress.isHomeNetwork(text) ? "http://" : "https://") + text) {
            return url
        }
        var search = URLComponents(string: "https://duckduckgo.com/")!
        search.queryItems = [URLQueryItem(name: "q", value: text)]
        return search.url
    }

    static func isWeb(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased())
    }

    // The same video under the same key next time, whatever else is in its
    // address (start time, playlist, where it was clicked)
    static func key(for url: URL) -> String {
        let site = SiteAddress.name(of: url)
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let items = parts?.queryItems ?? []
        if site == "youtube.com" || site == "m.youtube.com", let id = items.first(where: { $0.name == "v" })?.value {
            return "web:youtube.com/" + id
        }
        let passing: Set<String> = ["t", "time", "start", "ref", "source", "from", "autoplay"]
        let kept = items.filter { !passing.contains($0.name) && !$0.name.hasPrefix("utm_") }
            .map { "\($0.name)=\($0.value ?? "")" }.sorted().joined(separator: "&")
        return "web:" + site + (parts?.path ?? "") + (kept.isEmpty ? "" : "?" + kept)
    }
}

// MARK: - What the page reports (agent.js)

struct PageVideo: Equatable {
    var id = 0
    var width = 0, height = 0
    var time = 0.0
    var length = 0.0 // 0 — unknown or live
    var paused = true, ended = false
    var volume = 1.0
    var muted = false
    var waiting = false // for data
    var locked = false // copy-protected: its picture can't be drawn
    // YouTube only
    var ad = false
    var shape = ""     // RECTANGULAR, EQUIRECTANGULAR, MESH
    var eyes = ""      // STEREO_LAYOUT_…
    var half = false   // 180°

    // nil — the page has no video
    init?(_ raw: [String: Any]) {
        func number(_ key: String) -> Double? {
            (raw[key] as? NSNumber)?.doubleValue.nonNegative
        }
        func flag(_ key: String) -> Bool { (raw[key] as? NSNumber)?.boolValue ?? false }
        guard let id = number("id"), id > 0, id < 1e9 else { return nil }
        self.id = Int(id)
        width = Int(min(number("width") ?? 0, 32768))
        height = Int(min(number("height") ?? 0, 32768))
        time = number("time") ?? 0
        length = number("length") ?? 0
        paused = flag("paused")
        ended = flag("ended")
        volume = min(number("volume") ?? 1, 1)
        muted = flag("muted")
        waiting = flag("waiting")
        locked = flag("locked")
        ad = flag("ad")
        shape = String((raw["shape"] as? String ?? "").prefix(80))
        eyes = String((raw["eyes"] as? String ?? "").prefix(80))
        half = flag("half")
    }

    var pixels: Int { width * height }
}

private extension Double {
    var nonNegative: Double? { isFinite && self >= 0 ? self : nil }
}

// MARK: - Picture format

enum WebFormat {
    // As a file name PlaybackConfig.detect understands, like SiteFormat.formatName
    static func formatName(title: String, video: PageVideo) -> String {
        let aspect = video.height > 0 ? Double(video.width) / Double(video.height) : 16.0 / 9
        func near(_ value: Double, _ tolerance: Double = 0.03) -> Bool { abs(aspect / value - 1) < tolerance }

        if !video.shape.isEmpty {
            let twoEyes = video.eyes.contains("LEFT_RIGHT") || video.eyes.contains("TOP_BOTTOM")
            if video.shape.contains("MESH") || video.shape.contains("EQUIRECTANGULAR") {
                if video.half {
                    return "180_" + (twoEyes || near(2, 0.1) ? "SBS" : "MONO")
                }
                if video.shape.contains("MESH") {
                    // Its cube of six faces; with two eyes each is turned on its side,
                    // which makes the frame 4:3
                    return "360_EAC_" + (twoEyes || near(4.0 / 3) ? "SBS" : "MONO")
                }
                return "360_" + (near(1) || video.eyes.contains("TOP_BOTTOM") ? "TB" : "MONO")
            }
            // An ordinary video: 3D only if its title says how
            return "FLATSCREEN_" + stereoTag(title)
        }
        // Elsewhere the frame says whether it is VR at all (numbers in a title
        // alone mean nothing), and the title may name the kind
        guard near(2) || near(1) || near(0.5) || near(4) else { return "FLATSCREEN_" + stereoTag(title) }
        let named = title.range(of: #"(?<![0-9])(180|360)(?![0-9P])"#, options: .regularExpression) != nil
        return near(1) && !named ? "360_TB" : plain(title)
    }

    // The words of the title without what could pass for a file ending
    private static func plain(_ title: String) -> String {
        title.uppercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: "_") + "_"
    }

    private static func stereoTag(_ title: String) -> String {
        let words = Set(plain(title).split(separator: "_").map(String.init))
        if !words.isDisjoint(with: ["SBS", "HSBS", "FSBS"]) || plain(title).contains("SIDE_BY_SIDE") { return "SBS" }
        if !words.isDisjoint(with: ["HOU", "HTAB", "OU", "TAB"]) || plain(title).contains("TOP_BOTTOM")
            || plain(title).contains("OVER_UNDER") { return "TB" }
        return "MONO"
    }

    // Worth telling: stretched around the viewer, this will look coarse
    static func isCoarse(_ video: PageVideo, wrapped: Bool) -> Bool {
        wrapped && video.width > 0 && video.width < 2500
    }
}

// One line of text being typed: the address field in the headset
struct TypedText: Equatable {
    private(set) var text: String
    // Characters before the place of typing
    private(set) var place: Int
    // As after the first click: whatever is typed replaces it all
    private(set) var isAllSelected: Bool

    static let limit = 4000

    init(_ text: String) {
        self.text = text
        place = text.count
        isAllSelected = !text.isEmpty
    }

    var before: String { String(text.prefix(place)) }

    // Line breaks and the codes of function keys are not text
    mutating func insert(_ raw: String) {
        let new = String(String.UnicodeScalarView(raw.unicodeScalars.filter {
            !($0.properties.generalCategory == .control || (0xF700...0xF8FF).contains($0.value))
        }))
        guard !new.isEmpty else { return }
        clearSelected()
        guard text.count + new.count <= Self.limit else { return }
        let head = before + new
        text = head + text.dropFirst(place)
        place = head.count // an accent joins the letter before it
    }

    mutating func delete() {
        if clearSelected() { return }
        guard place > 0 else { return }
        text = String(text.prefix(place - 1)) + text.dropFirst(place)
        place -= 1
    }

    mutating func deleteForward() {
        if clearSelected() { return }
        text = before + text.dropFirst(place + 1)
    }

    mutating func put(at index: Int) {
        isAllSelected = false
        place = max(0, min(text.count, index))
    }

    // From a selection, to that end of it
    mutating func move(by step: Int) {
        put(at: isAllSelected ? (step < 0 ? 0 : text.count) : place + step)
    }

    mutating func selectAll() {
        isAllSelected = !text.isEmpty
        place = text.count
    }

    // The place nearest to x, given how wide a piece of text is
    func index(at x: Double, width: (String) -> Double) -> Int {
        var low = 0, high = text.count
        while low < high {
            let middle = (low + high) / 2
            let left = width(String(text.prefix(middle))), right = width(String(text.prefix(middle + 1)))
            if x > (left + right) / 2 { low = middle + 1 } else { high = middle }
        }
        return low
    }

    @discardableResult
    private mutating func clearSelected() -> Bool {
        guard isAllSelected else { return false }
        text = ""
        place = 0
        isAllSelected = false
        return true
    }
}
