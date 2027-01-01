// Video file metadata for the picker list: thumbnail, duration, resolution.
// Loaded in the background one file at a time (an 8K HEVC frame takes a
// noticeable time to decode); results are cached for the session.
//
// ResumeStore — per-file playback position memory (UserDefaults).
// FormatStore — per-file memory of a manually chosen format.

import AVFoundation

final class VideoMetaCache {
    struct Meta {
        var thumb: CGImage?
        var durationS: Double?
        var dims: CGSize?
        var hdr = false
    }

    private var cache: [String: Meta] = [:]
    private var queued = Set<String>()
    private var queue: [URL] = []
    private var busy = false
    var onUpdate: (() -> Void)?

    func meta(for url: URL) -> Meta? { cache[url.path] }

    // Queue a file for loading (repeated calls are ignored)
    func request(_ url: URL) {
        let key = url.path
        guard cache[key] == nil, !queued.contains(key) else { return }
        queued.insert(key)
        queue.append(url)
        pump()
    }

    // Drop the queue (list closed / folder changed): thumbnail decoding must
    // not compete with playback. Visible rows will be queued again on the
    // next redraw
    func cancelPending() {
        for url in queue {
            queued.remove(url.path)
        }
        queue.removeAll()
    }

    private func pump() {
        guard !busy, !queue.isEmpty else { return }
        let url = queue.removeFirst()
        busy = true

        Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: url)
            let duration = (try? await asset.load(.duration))?.seconds
            var dims: CGSize?
            var hdr = false
            if let track = try? await asset.loadTracks(withMediaType: .video).first {
                dims = try? await track.load(.naturalSize)
                let kind = (try? await track.load(.formatDescriptions))?.first
                    .flatMap { CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_TransferFunction) } as? String
                hdr = kind == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String
                    || kind == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String
            }

            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 960, height: 480)
            gen.requestedTimeToleranceBefore = .positiveInfinity
            gen.requestedTimeToleranceAfter = .positiveInfinity
            let t = CMTime(seconds: min(20, (duration ?? 20) * 0.15), preferredTimescale: 600)
            var thumb = try? await gen.image(at: t).image

            // One eye only, and of a 360° video the part that is straight ahead
            if let frame = thumb, let dims, dims.height > 0 {
                var found = PlaybackConfig.detect(from: url.lastPathComponent)
                _ = found.apply(projectionKind: nil, viewPacking: nil, multiview: false, width: Int(dims.width), height: Int(dims.height))
                var part = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
                if found.config.stereo == .sbs { part.size.width /= 2 }
                if found.config.stereo == .tb { part.size.height /= 2 }
                switch found.config.projection {
                case .equirect360: part = part.insetBy(dx: part.width * 0.3, dy: part.height * 0.28)
                case .equirect180, .fisheye: part = part.insetBy(dx: part.width * 0.14, dy: part.height * 0.25)
                case .flat, .cube: break
                }
                thumb = frame.cropping(to: part) ?? frame
            }

            let meta = Meta(thumb: thumb, durationS: duration, dims: dims, hdr: hdr)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.cache[url.path] = meta
                self.busy = false
                self.onUpdate?()
                self.pump()
            }
        }
    }
}

// MARK: - Playback position memory

enum ResumeStore {
    private static var store = KeyedStore<Double>(name: "resumePositions")

    // video: MediaSource.persistenceKey (the path for a local file)
    static func position(for video: String) -> Double? {
        store[video]
    }

    // nil — remove the entry (file watched to the end)
    static func set(_ pos: Double?, for video: String) {
        store[video] = pos
    }
}

// MARK: - Manual format memory

// The format the user picked by hand for a file (projection, stereo layout,
// fisheye FOV, flip, depth). Takes priority over PlaybackConfig.detect the
// next time the file is opened
enum FormatStore {
    private static var store = KeyedStore<[String: Double]>(name: "fileFormats")

    static func config(for video: String) -> PlaybackConfig? {
        guard let e = store[video],
              let projection = e["projection"].flatMap({ Projection(rawValue: Int32($0)) }),
              let stereo = e["stereo"].flatMap({ StereoLayout(rawValue: Int32($0)) }) else { return nil }
        var cfg = PlaybackConfig()
        cfg.projection = projection
        cfg.stereo = stereo
        cfg.fisheyeFovDeg = Float(e["fov"] ?? 190)
        cfg.flipV = (e["flip"] ?? 1) < 0 ? -1 : 1
        cfg.depth = Float(e["depth"] ?? 0)
        cfg.zoom = Float(e["zoom"] ?? 1)
        cfg.zoomUp = Float(e["zoomUp"] ?? 0)
        cfg.zoomLeft = Float(e["zoomLeft"] ?? 0)
        return cfg
    }

    // nil — forget the entry (the format is back to what detection gives)
    static func set(_ cfg: PlaybackConfig?, for video: String) {
        if let cfg {
            let entry: [String: Double] = [
                "projection": Double(cfg.projection.rawValue),
                "stereo": Double(cfg.stereo.rawValue),
                "fov": Double(cfg.fisheyeFovDeg),
                "flip": Double(cfg.flipV),
                "depth": Double(cfg.depth),
                "zoom": Double(cfg.zoom),
                "zoomUp": Double(cfg.zoomUp),
                "zoomLeft": Double(cfg.zoomLeft),
            ]
            store[video] = entry
        } else {
            store[video] = nil
        }
    }
}
