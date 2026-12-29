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
