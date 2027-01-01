// What is being played. Name, storage key and file-only behaviour come from
// here, not from the URL: a site's address says little and may change each time
import Foundation

struct MediaSource: Equatable {
    enum Origin: Equatable {
        case local
        case site(key: String) // the site's name and the video's own key
    }

    let url: URL            // file URL, or the video's http address
    let displayName: String // UI and log
    let formatName: String  // format detection
    let origin: Origin

    static func local(_ url: URL) -> MediaSource {
        MediaSource(url: url, displayName: url.lastPathComponent,
                    formatName: url.lastPathComponent, origin: .local)
    }

    static func site(_ site: URL, video: SiteVideo, stream: SiteStream, file: SiteFile) -> MediaSource {
        MediaSource(url: file.url, displayName: video.title,
                    formatName: stream.format.formatName ?? file.url.lastPathComponent,
                    origin: .site(key: SiteAddress.name(of: site) + "|" + video.key))
    }

    var isLocal: Bool { origin == .local }

    // Key of the per-video stores
    var persistenceKey: String {
        switch origin {
        case .local: return url.path
        case .site(let key): return "site:" + key
        }
    }
}

// A dictionary kept under one UserDefaults key, one entry per video
// (MediaSource.persistenceKey). Cached: the picker reads it on every redraw
struct KeyedStore<Value> {
    private let name: String
    private let defaults: UserDefaults
    private var cache: [String: Value]

    init(name: String, defaults: UserDefaults = .standard) {
        self.name = name
        self.defaults = defaults
        cache = defaults.dictionary(forKey: name) as? [String: Value] ?? [:]
    }

    subscript(video: String) -> Value? {
        get { cache[video] }
        set {
            cache[video] = newValue
            defaults.set(cache, forKey: name)
        }
    }
}

// A video output that delivers nothing is replaced after a couple of seconds
// (see VideoSource). A stream that is still buffering is not that
enum FrameWatchdog {
    static func waitingForData(isStream: Bool, isPlaying: Bool) -> Bool {
        isStream && !isPlaying
    }
}

// A file's name as one reads it: without the tags at its end that tell players
// its format (the list says that in words)
enum VideoName {
    private static let tags: Set<String> = [
        "180", "360", "180X180", "360X180", "VR", "VR180", "VR360", "SBS", "HSBS", "FSBS", "LR", "RL", "TB", "BT", "OU", "HOU", "HTB",
        "3D", "3DH", "3DV", "MONO", "STEREO", "ABL", "FISHEYE", "FISHEYE190", "MKX200", "MKX220", "RF52", "VRCA220", "ORIGINAL",
        "4K", "5K", "6K", "7K", "8K", "12K", "UHD", "720P", "1080P", "1440P", "1920P", "2160P", "2880P", "3840P", "4096P",
        "24FPS", "30FPS", "50FPS", "60FPS", "H264", "H265", "X264", "X265", "HEVC", "AV1", "HDR",
    ]

    static func plain(_ file: String) -> String {
        let name = (file as NSString).deletingPathExtension
        var words = name.split { "_ .-".contains($0) }.map(String.init)
        let all = words.count
        while let last = words.last, tags.contains(last.uppercased()) { words.removeLast() }
        // "Route 360" is a name, and so is one made of nothing else
        if words.isEmpty || (all - words.count == 1 && !name.contains("_")) { return name }
        let short = words.count == all ? name : String(name[..<name.range(of: words.last!, options: .backwards)!.upperBound])
        return short.replacingOccurrences(of: "_", with: " ")
    }
}
