// Websites and home servers that offer their videos to VR players as an open
// list, in the format documented at https://deovr.com/app/doc: one JSON file
// (by default <site>/deovr) naming the videos, and for each video its files and
// picture format. Only addresses a site publishes there are ever used.
// Foundation only — also built by `make test`
import Foundation

// MARK: - Addresses

enum SiteAddress {
    // What was typed → the address of the site's list; a bare name means its
    // /deovr file. nil — not a usable address
    static func listURL(from raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("deovr://") {
            text = String(text.dropFirst("deovr://".count))
        }
        guard !text.isEmpty else { return nil }
        if !text.contains("://") {
            text = (isHomeNetwork(text) ? "http://" : "https://") + text
        }
        guard var parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty else { return nil }
        if parts.path.isEmpty || parts.path == "/" {
            parts.path = "/deovr"
        }
        parts.fragment = nil
        return parts.url
    }

    // A server at home (nas:9999, 192.168.1.5, box.local) rarely has https
    static func isHomeNetwork(_ address: String) -> Bool {
        let host = address.split(whereSeparator: { $0 == "/" || $0 == ":" }).first.map(String.init) ?? ""
        if !host.contains(".") || host.lowercased().hasSuffix(".local") { return true }
        let numbers = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        return numbers.count == 4 && !numbers.contains(nil)
    }

    static func name(of url: URL) -> String {
        let host = url.host ?? url.absoluteString
        let short = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return url.port.map { "\(short):\($0)" } ?? short
    }
}

// The addresses added by the user, in the order they were added
struct SiteStore {
    private static let key = "sites"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var all: [URL] {
        (defaults.stringArray(forKey: Self.key) ?? []).compactMap { URL(string: $0) }
    }

    // False if it was there already
    @discardableResult
    func add(_ url: URL) -> Bool {
        var list = all
        guard !list.contains(url) else { return false }
        list.append(url)
        defaults.set(list.map(\.absoluteString), forKey: Self.key)
        return true
    }

    func remove(_ url: URL) {
        defaults.set(all.filter { $0 != url }.map(\.absoluteString), forKey: Self.key)
    }
}

// MARK: - Models

struct SiteFile: Equatable {
    let codec: String   // lower case: h265, h264, av1…
    let resolution: Int // as the site names it, usually the frame height
    let url: URL
}

struct SiteFormat: Equatable {
    let screen: String?  // flat, dome, sphere, fisheye, mkx200, rf52…
    let stereo: String?  // sbs, tb, off…
    let is3D: Bool?

    // As a file name PlaybackConfig.detect understands; nil — the site didn't say
    var formatName: String? {
        let screenTag: String?
        switch screen?.lowercased() {
        case "flat": screenTag = "FLATSCREEN"
        case "dome", "180": screenTag = "180"
        case "sphere", "360": screenTag = "360"
        case "fisheye", "fisheye180": screenTag = "FISHEYE180"
        case "fisheye190", "rf52": screenTag = "RF52"
        case "mkx200": screenTag = "MKX200"
        case "mkx220": screenTag = "MKX220"
        case "vrca220": screenTag = "VRCA220"
        default: screenTag = nil
        }
        let stereoTag: String?
        if is3D == false {
            stereoTag = "MONO"
        } else {
            switch stereo?.lowercased() {
            case "sbs": stereoTag = "SBS"
            case "tb": stereoTag = "TB"
            case "off", "mono": stereoTag = "MONO"
            default: stereoTag = nil
            }
        }
        let tags = [screenTag, stereoTag].compactMap { $0 }
        return tags.isEmpty ? nil : (["site"] + tags).joined(separator: "_") + ".mp4"
    }
}

struct SiteStream: Equatable {
    let files: [SiteFile]
    let format: SiteFormat

    // The sharpest file, or the sharpest within the limit (the smallest there
    // is if all are over it). Same size: the codec that holds up best
    func best(maxResolution: Int?) -> SiteFile? {
        func rank(_ file: SiteFile) -> Int {
            switch file.codec {
            case "h265", "hevc": return 3
            case "av1": return 2
            case "h264", "avc": return 1
            default: return 0
            }
        }
        let sharpest: (SiteFile, SiteFile) -> Bool = {
            ($0.resolution, rank($0)) < ($1.resolution, rank($1))
        }
        guard let limit = maxResolution else { return files.max(by: sharpest) }
        let within = files.filter { $0.resolution <= limit }
        if let file = within.max(by: sharpest) { return file }
        return files.min { ($0.resolution, -rank($0)) < ($1.resolution, -rank($1)) }
    }
}

struct SiteVideo: Equatable {
    enum Details: Equatable {
        case link(URL)          // JSON with the files, asked for when it is opened
        case ready(SiteStream)  // the list had them already
    }

    let title: String
    let length: Double // seconds; 0 — not given
    let thumbnail: URL?
    let details: Details

    // Tells videos apart, and names this one in the per-video stores. Media
    // addresses are often signed and change every time, so the title is used
    // where the site gives no page for the video
    var key: String {
        switch details {
        case .link(let url): return url.absoluteString
        case .ready: return title
        }
    }
}

struct SiteCategory: Equatable {
    let name: String
    let videos: [SiteVideo]
}

enum SiteError: Error, Equatable {
    case unreachable(String)
    case refused(Int)
    case needsLogin
    case notAList
    case nothingPlayable

    var message: String {
        switch self {
        case .unreachable(let why): return why
        case .refused(401), .refused(403): return "The site refused — it may need a login"
        case .refused(404), .refused(410): return "This site doesn't offer its videos to other players"
        case .refused(let code): return "The site answered with error \(code)"
        case .needsLogin: return "This site needs a login"
        case .notAList: return "This site has no video list this player can read"
        case .nothingPlayable: return "No file of this video can be played here"
        }
    }
}

// MARK: - Replies

enum SiteParse {
    static func library(_ data: Data, from base: URL) throws -> [SiteCategory] {
        guard let root = object(data), let scenes = root["scenes"] as? [Any] else { throw SiteError.notAList }
        let categories = scenes.compactMap { raw -> SiteCategory? in
            guard let scene = raw as? [String: Any], let list = scene["list"] as? [Any] else { return nil }
            let videos = list.compactMap { ($0 as? [String: Any]).flatMap { video($0, base: base) } }
            return videos.isEmpty ? nil : SiteCategory(name: text(scene["name"]) ?? "Videos", videos: videos)
        }
        if categories.isEmpty, number(root["authorized"]) == -1 { throw SiteError.needsLogin }
        return categories
    }

    // The JSON behind a video's link
    static func stream(_ data: Data, from base: URL) throws -> SiteStream {
        guard let root = object(data) else { throw SiteError.notAList }
        let found = stream(root, base: base)
        guard !found.files.isEmpty else {
            throw number(root["authorized"]) == -1 ? SiteError.needsLogin : SiteError.nothingPlayable
        }
        return found
    }

    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func video(_ raw: [String: Any], base: URL) -> SiteVideo? {
        let details: SiteVideo.Details
        if let link = address(raw["video_url"], base: base) {
            details = .link(link)
        } else {
            let ready = stream(raw, base: base)
            guard !ready.files.isEmpty else { return nil }
            details = .ready(ready)
        }
        return SiteVideo(title: text(raw["title"]) ?? "Untitled",
                         length: max(0, number(raw["videoLength"]) ?? 0),
                         thumbnail: address(raw["thumbnailUrl"], base: base), details: details)
    }

    private static func stream(_ raw: [String: Any], base: URL) -> SiteStream {
        var files: [SiteFile] = []
        for encoding in raw["encodings"] as? [[String: Any]] ?? [] {
            let codec = (text(encoding["name"]) ?? "").lowercased()
            for source in encoding["videoSources"] as? [[String: Any]] ?? [] {
                guard let url = address(source["url"], base: base), playable(url) else { continue }
                files.append(SiteFile(codec: codec, resolution: resolution(source["resolution"]), url: url))
            }
        }
        return SiteStream(files: files, format: SiteFormat(
            screen: text(raw["screenType"]), stereo: text(raw["stereoMode"]), is3D: flag(raw["is3d"])))
    }

    // Containers macOS can't open are left out; an address without a known
    // ending may still be an MP4
    private static func playable(_ url: URL) -> Bool {
        !["mkv", "webm", "avi", "wmv", "flv"].contains(url.pathExtension.lowercased())
    }

    // Sites write numbers and flags as either JSON type
    private static func text(_ raw: Any?) -> String? {
        if let string = raw as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return (raw as? NSNumber)?.stringValue
    }

    private static func number(_ raw: Any?) -> Double? {
        let value = (raw as? NSNumber)?.doubleValue
            ?? (raw as? String).flatMap { Double($0.trimmingCharacters(in: .letters)) }
        return value.flatMap { $0.isFinite && abs($0) < 1e9 ? $0 : nil }
    }

    // 2160, "2160", "2160p" or "4K"
    private static func resolution(_ raw: Any?) -> Int {
        let value = number(raw) ?? 0
        guard let string = raw as? String, string.uppercased().hasSuffix("K") else { return Int(value) }
        return Int(min(value, 32) * 512)
    }

    private static func flag(_ raw: Any?) -> Bool? {
        if let number = raw as? NSNumber { return number.boolValue }
        switch (raw as? String)?.lowercased() {
        case "true", "1": return true
        case "false", "0": return false
        default: return nil
        }
    }

    // Only web addresses: a list must not make the player open local files
    private static func address(_ raw: Any?, base: URL) -> URL? {
        guard var string = text(raw) else { return nil }
        if string.lowercased().hasPrefix("deovr://") {
            string = String(string.dropFirst("deovr://".count))
        }
        guard let url = URL(string: string, relativeTo: base)?.absoluteURL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }
}

// MARK: - Client

// Completions arrive on the main queue; parsing runs off it (lists can be
// several megabytes)
final class SiteClient {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    @discardableResult
    func library(_ url: URL, completion: @escaping (Result<[SiteCategory], SiteError>) -> Void) -> URLSessionTask {
        get(url, parse: { try SiteParse.library($0, from: url) }, completion: completion)
    }

    @discardableResult
    func stream(_ url: URL, completion: @escaping (Result<SiteStream, SiteError>) -> Void) -> URLSessionTask {
        get(url, parse: { try SiteParse.stream($0, from: url) }, completion: completion)
    }

    // A cancelled request reports nothing
    private func get<T>(_ url: URL, parse: @escaping (Data) throws -> T,
                        completion: @escaping (Result<T, SiteError>) -> Void) -> URLSessionTask {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let task = session.dataTask(with: request) { data, response, error in
            if (error as? URLError)?.code == .cancelled { return }
            let result: Result<T, SiteError>
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let error {
                result = .failure(.unreachable(error.localizedDescription))
            } else if !(200..<300).contains(status) {
                result = .failure(.refused(status))
            } else {
                do {
                    result = .success(try parse(data ?? Data()))
                } catch {
                    result = .failure(error as? SiteError ?? .notAList)
                }
            }
            DispatchQueue.main.async { completion(result) }
        }
        task.resume()
        return task
    }
}

// MARK: - Browser state

// What the Sites page shows. Kept while a video plays, so Stop comes back to it
struct SiteBrowser {
    enum Screen: Equatable { case sites, categories, videos }

    static let namesPerPage = 18
    static let videosPerPage = 8

    private(set) var screen = Screen.sites
    private(set) var site: URL?
    private(set) var categories: [SiteCategory] = []
    private(set) var category = 0
    private(set) var query = ""
    // What the grid pages through: the category, or what the search found
    private(set) var results: [SiteVideo] = []
    private var pages: [Int] = [0, 0, 0] // per screen

    private var slot: Int {
        switch screen {
        case .sites: return 0
        case .categories: return 1
        case .videos: return 2
        }
    }

    var page: Int { pages[slot] }

    var categoryName: String {
        categories.indices.contains(category) ? categories[category].name : "Videos"
    }

    func pageCount(sites: Int) -> Int {
        let (total, size): (Int, Int)
        switch screen {
        case .sites: (total, size) = (sites, Self.namesPerPage)
        case .categories: (total, size) = (categories.count, Self.namesPerPage)
        case .videos: (total, size) = (results.count, Self.videosPerPage)
        }
        return max(1, (total + size - 1) / size)
    }

    // The part of a list the current page shows
    func visible<T>(_ list: [T]) -> ArraySlice<T> {
        let size = screen == .videos ? Self.videosPerPage : Self.namesPerPage
        let from = min(page * size, list.count)
        return list[from..<min(from + size, list.count)]
    }

    // False if there was nowhere to go
    @discardableResult
    mutating func page(by delta: Int, sites: Int) -> Bool {
        let target = min(max(0, page + delta), pageCount(sites: sites) - 1)
        guard target != page else { return false }
        pages[slot] = target
        return true
    }

    mutating func open(site url: URL) {
        if site != url {
            categories = []
            category = 0
            query = ""
            results = []
            pages[1] = 0
            pages[2] = 0
        }
        site = url
        screen = .videos
    }

    // A fresh copy of the open site's list: stay in the same place
    mutating func show(_ list: [SiteCategory]) {
        let name = categories.isEmpty ? nil : categoryName
        categories = list
        category = name.flatMap { name in list.firstIndex { $0.name == name } } ?? 0
        refresh()
        pages[2] = min(pages[2], max(0, (results.count - 1) / Self.videosPerPage))
    }

    mutating func showSites() { screen = .sites }
    mutating func showCategories() { screen = .categories }

    mutating func open(category index: Int) {
        guard categories.indices.contains(index) else { return }
        category = index
        query = ""
        screen = .videos
        pages[2] = 0
        refresh()
    }

    mutating func search(_ text: String) {
        guard text != query else { return }
        query = text
        screen = .videos
        pages[2] = 0
        refresh()
    }

    // Every word must be in the title; the whole site is searched, and a video
    // listed under several categories is found once
    private mutating func refresh() {
        let words = query.split(separator: " ").map { Self.plain(String($0)) }
        guard !words.isEmpty else {
            results = categories.indices.contains(category) ? categories[category].videos : []
            return
        }
        var seen = Set<String>()
        results = categories.flatMap(\.videos).filter { video in
            let title = Self.plain(video.title)
            return words.allSatisfy(title.contains) && seen.insert(video.key).inserted
        }
    }

    private static func plain(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

// Streaming quality, one choice for all sites
enum SiteQuality: String, CaseIterable {
    case best, medium, low
    private static let key = "siteQuality"

    var maxResolution: Int? {
        switch self {
        case .best: return nil
        case .medium: return 2900 // up to about 5.7K wide
        case .low: return 2160    // up to about 4K wide
        }
    }

    var label: String {
        switch self {
        case .best: return "Best"
        case .medium: return "5K"
        case .low: return "4K"
        }
    }

    static var current: SiteQuality {
        get { UserDefaults.standard.string(forKey: key).flatMap(SiteQuality.init) ?? .best }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    var next: SiteQuality {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

// MARK: - Panel layout

// CG coordinates (origin bottom-left) in the 1024×512 panel texture
enum SiteLayout {
    // Given from the top, as drawn
    private static func rect(_ x: Double, _ top: Double, _ width: Double, _ height: Double) -> CGRect {
        CGRect(x: x, y: 512 - top - height, width: width, height: height)
    }

    static let sites = rect(20, 16, 190, 52)
    static let category = rect(218, 16, 388, 52)
    static let search = rect(614, 16, 390, 52)
    static let tiles = (0..<8).map { rect(20 + Double($0 % 4) * 248, 84 + Double($0 / 4) * 180, 240, 136) }
    static let titles = (0..<8).map { rect(20 + Double($0 % 4) * 248, 222 + Double($0 / 4) * 180, 240, 28) }
    static let names = (0..<18).map { rect(20 + Double($0 % 3) * 332, 84 + Double($0 / 3) * 58, 320, 52) }
    static let files = rect(20, 446, 200, 50)
    static let quality = rect(232, 446, 190, 50)
    static let prev = rect(434, 446, 70, 50)
    static let pageLabel = rect(512, 446, 164, 50)
    static let next = rect(684, 446, 70, 50)
    static let close = rect(804, 446, 200, 50)
    static let retry = rect(412, 260, 200, 56)
}

// MARK: - Buffering

// "Buffering…" appears only when a wait has lasted a second
struct BufferingNotice {
    private var waitingSince: Double?
    private var shown = false

    // true — show it, false — take it down, nil — no change
    mutating func sample(waiting: Bool, now: Double) -> Bool? {
        if !waiting {
            waitingSince = nil
        } else if waitingSince == nil {
            waitingSince = now
        }
        let wanted = waitingSince.map { now - $0 > 1 } ?? false
        guard wanted != shown else { return nil }
        shown = wanted
        return wanted
    }
}
