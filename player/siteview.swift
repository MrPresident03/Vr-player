// The Sites page of the headset panel: the list of sites, a site's categories
// and a grid of its videos. Drawn with CoreGraphics into the panel's texture
// (UIOverlay owns the cursor and tells which element it is over).
// Main thread only
import AppKit
import ImageIO

// Pictures, a few at a time, scaled down off the main thread
private final class SiteThumbnails {
    private let cache = NSCache<NSString, CGImage>()
    private var queue: [URL] = []
    private var running: [URL: URLSessionTask] = [:]
    private var failed = Set<URL>()
    var onUpdate: (() -> Void)?

    init() {
        cache.countLimit = 200
    }

    // nil while it is loading (or if it can't be)
    func image(_ url: URL) -> CGImage? {
        if let image = cache.object(forKey: url.absoluteString as NSString) { return image }
        if running[url] == nil, !failed.contains(url), !queue.contains(url) {
            queue.append(url)
            pump()
        }
        return nil
    }

    // Leaving a page: its pictures must not compete with playback
    func cancel() {
        queue.removeAll()
        running.values.forEach { $0.cancel() }
        running.removeAll()
        failed.removeAll()
    }

    private func pump() {
        while running.count < 4, !queue.isEmpty {
            let url = queue.removeFirst()
            let task = URLSession.shared.dataTask(with: url) { [weak self] data, _, error in
                let image = data.flatMap(Self.decode)
                DispatchQueue.main.async {
                    guard let self, (error as? URLError)?.code != .cancelled else { return }
                    self.running[url] = nil
                    if let image {
                        self.cache.setObject(image, forKey: url.absoluteString as NSString)
                    } else {
                        self.failed.insert(url)
                    }
                    self.onUpdate?()
                    self.pump()
                }
            }
            running[url] = task
            task.resume()
        }
    }

    private static func decode(_ data: Data) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 480,
        ]
        return CGImageSourceCreateWithData(data as CFData, nil)
            .flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
    }
}

final class SiteView {
    private enum Action {
        case sites, categories, search, site(URL), category(Int), video(SiteVideo)
        case files, web, quality, prev, next, close, retry
    }

    var onChange: (() -> Void)?
    var onOpenVideo: ((URL, SiteVideo) -> Void)? // site, video
    var onFiles: (() -> Void)?
    var onWeb: (() -> Void)?
    var onClose: (() -> Void)?

    private let client = SiteClient()
    private let store = SiteStore()
    private let thumbnails = SiteThumbnails()
    private var browser = SiteBrowser()
    private var request: URLSessionTask?
    private var loading = false
    private var failure: String?
    // The search field has the keyboard
    private(set) var typing = false
    private var draft = ""

    init() {
        thumbnails.onUpdate = { [weak self] in self?.onChange?() }
    }

    // MARK: - Lifecycle

    func appear() {
        // The site may have been removed on the monitor meanwhile
        if let site = browser.site, !store.all.contains(site) {
            browser.showSites()
        }
        onChange?()
    }

    func disappear() {
        typing = false
        request?.cancel()
        request = nil
        loading = false
        thumbnails.cancel()
    }

    // Straight to a site (just added on the monitor)
    func open(_ site: URL) {
        let same = browser.site == site && !browser.categories.isEmpty
        browser.open(site: site)
        typing = false
        failure = nil
        if same {
            onChange?()
        } else {
            load()
        }
    }

    private func load() {
        guard let site = browser.site else { return }
        request?.cancel()
        loading = true
        failure = nil
        request = client.library(site) { [weak self] result in
            guard let self, self.browser.site == site else { return }
            self.loading = false
            switch result {
            case .success(let categories):
                self.browser.show(categories)
                print("[sites] \(SiteAddress.name(of: site)): \(categories.count) categories, "
                    + "\(categories.reduce(0) { $0 + $1.videos.count }) entries")
            case .failure(let error):
                self.failure = error.message
                print("[sites] \(SiteAddress.name(of: site)): \(error)")
            }
            self.onChange?()
        }
        onChange?()
    }

    // The first video of the page (`--play-first`, automated checks)
    var firstVideo: SiteVideo? { browser.results.first }
    var openSite: URL? { browser.site }

    // MARK: - Search

    // A key typed while the search field has the keyboard; false — not taken
    func typeKey(_ event: NSEvent) -> Bool {
        guard typing else { return false }
        switch event.keyCode {
        case 36, 76: // Return, Enter
            typing = false
        case 53: // Esc
            typing = false
            draft = ""
        case 51: // Backspace
            if !draft.isEmpty { draft.removeLast() }
        default:
            let typed = (event.characters ?? "").filter {
                !$0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0)
                    || (0xF700...0xF8FF).contains($0.value) } // arrows and function keys
            }
            guard !typed.isEmpty, draft.count + typed.count <= 60 else { return true }
            draft += typed
        }
        browser.search(draft.trimmingCharacters(in: .whitespaces))
        onChange?()
        return true
    }

    // MARK: - Input

    private var elements: [(rect: CGRect, action: Action)] {
        var out: [(CGRect, Action)] = [(SiteLayout.files, .files), (SiteLayout.close, .close)]
        if browser.screen != .sites {
            out.append((SiteLayout.sites, .sites))
        }
        if browser.screen != .sites, failure != nil {
            out.append((SiteLayout.retry, .retry))
            return out
        }
        out.append((SiteLayout.prev, .prev))
        out.append((SiteLayout.next, .next))
        switch browser.screen {
        case .sites:
            out.append((SiteLayout.quality, .web))
            out += zip(SiteLayout.names, browser.visible(store.all)).map { ($0, .site($1)) }
        case .categories:
            // An ArraySlice keeps the indices of the whole list
            out += zip(SiteLayout.names, browser.visible(browser.categories).indices).map { ($0, .category($1)) }
        case .videos:
            out.append((SiteLayout.quality, .quality))
            if !browser.categories.isEmpty {
                out.append((SiteLayout.category, .categories))
                out.append((SiteLayout.search, .search))
            }
            for (i, video) in browser.visible(browser.results).enumerated() {
                out.append((SiteLayout.tiles[i].union(SiteLayout.titles[i]), .video(video)))
            }
        }
        return out
    }

    var rects: [CGRect] { elements.map(\.rect) }

    func click(_ index: Int) {
        let current = elements
        guard current.indices.contains(index) else { return }
        if case .search = current[index].action {} else { typing = false }
        switch current[index].action {
        case .sites:
            failure = nil
            browser.showSites()
        case .categories:
            browser.showCategories()
        case .search:
            draft = browser.query
            typing = true
        case .site(let url):
            open(url)
        case .category(let i):
            draft = ""
            browser.open(category: i)
        case .video(let video):
            if let site = browser.site { onOpenVideo?(site, video) }
        case .quality:
            SiteQuality.current = SiteQuality.current.next
        case .prev:
            scroll(-1)
        case .next:
            scroll(1)
        case .retry:
            load()
        case .files:
            onFiles?()
            return
        case .web:
            onWeb?()
            return
        case .close:
            onClose?()
            return
        }
        onChange?()
    }

    func scroll(_ delta: Int) {
        guard failure == nil || browser.screen == .sites else { return }
        if browser.page(by: delta, sites: store.all.count) {
            thumbnails.cancel()
            onChange?()
        }
    }

    // MARK: - Drawing

    private static let blue = CGColor(red: 0.36, green: 0.42, blue: 0.95, alpha: 0.95)
    private static let dim = NSColor(white: 0.7, alpha: 1)

    // The current NSGraphicsContext must be ctx
    func draw(_ ctx: CGContext, hovered: Int) {
        for (i, element) in elements.enumerated() {
            let hover = i == hovered
            switch element.action {
            case .sites: button(ctx, element.rect, "‹ Sites", hover: hover)
            case .categories:
                button(ctx, element.rect, browser.query.isEmpty ? browser.categoryName + "  ▾" : "Search results  ▾",
                       hover: hover, highlighted: true)
            case .search:
                let label = typing ? draft + "▏" : (browser.query.isEmpty ? "Search…" : "“\(browser.query)”")
                button(ctx, element.rect, label, hover: hover, highlighted: typing)
            case .site(let url):
                button(ctx, element.rect, SiteAddress.name(of: url), hover: hover)
            case .category(let index):
                let item = browser.categories[index]
                button(ctx, element.rect, "", hover: hover, highlighted: index == browser.category)
                text(item.name, in: CGRect(x: element.rect.minX + 14, y: element.rect.minY,
                                           width: element.rect.width - 100, height: element.rect.height),
                     size: 22, alignment: .left)
                text("\(item.videos.count)", in: CGRect(x: element.rect.maxX - 82, y: element.rect.minY,
                                                        width: 70, height: element.rect.height),
                     size: 20, color: Self.dim, alignment: .right)
            case .video(let video):
                if let slot = SiteLayout.tiles.firstIndex(where: { element.rect.contains($0) }) {
                    drawTile(ctx, video, slot: slot, hover: hover)
                }
            case .files: button(ctx, element.rect, "Files", hover: hover)
            case .web: button(ctx, element.rect, "🌐 Web", hover: hover)
            case .quality: button(ctx, element.rect, "Quality: \(SiteQuality.current.label)", hover: hover)
            case .close: button(ctx, element.rect, "Close", hover: hover)
            case .prev: button(ctx, element.rect, "◀", hover: hover)
            case .next: button(ctx, element.rect, "▶", hover: hover)
            case .retry: button(ctx, element.rect, "Try again", hover: hover)
            }
        }

        let middle = CGRect(x: 40, y: 300, width: 944, height: 44)
        let below = CGRect(x: 40, y: 256, width: 944, height: 32)
        let sites = store.all
        if browser.screen == .sites {
            text("Sites", in: CGRect(x: 20, y: 444, width: 984, height: 52), size: 28)
            if sites.isEmpty {
                text("No sites yet", in: middle, size: 32)
                text("Click “Add site…” in the VR Player window on your monitor", in: below, size: 22, color: Self.dim)
            }
        } else if let failure {
            text(failure, in: CGRect(x: 40, y: 340, width: 944, height: 44), size: 28)
            return
        } else if loading, browser.results.isEmpty {
            text("Loading…", in: middle, size: 28, color: Self.dim)
        } else if browser.screen == .videos, browser.results.isEmpty {
            text(browser.query.isEmpty ? "No videos here" : "Nothing found", in: middle, size: 28, color: Self.dim)
        }
        text("\(browser.page + 1) / \(browser.pageCount(sites: sites.count))",
             in: SiteLayout.pageLabel, size: 24, color: NSColor(white: 0.8, alpha: 1))
    }

    private func drawTile(_ ctx: CGContext, _ video: SiteVideo, slot: Int, hover: Bool) {
        let tile = SiteLayout.tiles[slot]
        let outline = CGPath(roundedRect: tile, cornerWidth: 10, cornerHeight: 10, transform: nil)
        ctx.saveGState()
        ctx.addPath(outline)
        ctx.clip()
        ctx.setFillColor(CGColor(gray: 0.12, alpha: 1))
        ctx.fill(tile)
        if let image = video.thumbnail.flatMap(thumbnails.image), image.width > 0, image.height > 0 {
            // Covers the tile, cropping what sticks out
            let scale = max(tile.width / CGFloat(image.width), tile.height / CGFloat(image.height))
            let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: tile.midX - w / 2, y: tile.midY - h / 2, width: w, height: h))
        }
        if let site = browser.site, video.length > 0,
           let watched = ResumeStore.position(for: "site:" + SiteAddress.name(of: site) + "|" + video.key) {
            ctx.setFillColor(Self.blue)
            ctx.fill(CGRect(x: tile.minX, y: tile.minY, width: tile.width * min(1, watched / video.length), height: 6))
        }
        ctx.restoreGState()

        if video.length > 0 {
            let s = Int(video.length.rounded())
            let time = s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
                : String(format: "%d:%02d", s / 60, s % 60)
            badge(ctx, time, right: tile.maxX - 6, y: tile.minY + 10)
        }
        if hover {
            ctx.addPath(outline)
            ctx.setStrokeColor(Self.blue)
            ctx.setLineWidth(5)
            ctx.strokePath()
        }
        text(video.title, in: SiteLayout.titles[slot], size: 18,
             color: hover ? .white : NSColor(white: 0.8, alpha: 1), alignment: .left)
    }

    private func button(_ ctx: CGContext, _ rect: CGRect, _ label: String, hover: Bool,
                        highlighted: Bool = false) {
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 12, cornerHeight: 12, transform: nil))
        if hover {
            ctx.setFillColor(Self.blue)
        } else if highlighted {
            ctx.setFillColor(CGColor(red: 0.24, green: 0.33, blue: 0.52, alpha: 0.95))
        } else {
            ctx.setFillColor(CGColor(red: 0.20, green: 0.22, blue: 0.27, alpha: 0.95))
        }
        ctx.fillPath()
        if !label.isEmpty {
            text(label, in: rect.insetBy(dx: 8, dy: 0), size: 24)
        }
    }

    private func badge(_ ctx: CGContext, _ label: String, right: CGFloat, y: CGFloat) {
        let width = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: 16, weight: .semibold)]).size().width + 12
        let rect = CGRect(x: right - width, y: y, width: width, height: 24)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil))
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.75))
        ctx.fillPath()
        text(label, in: rect, size: 16)
    }

    // One line, vertically centred, cut with an ellipsis
    private func text(_ string: String, in rect: CGRect, size: CGFloat, color: NSColor = .white,
                      alignment: NSTextAlignment = .center) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        let attributed = NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .semibold),
            .foregroundColor: color, .paragraphStyle: style,
        ])
        let height = ceil(attributed.size().height)
        attributed.draw(in: CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height))
    }
}
