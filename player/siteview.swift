// The Sites page of the headset panel: the list of sites, a site's categories
// and a grid of its videos. Main thread only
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
    var onChange: (() -> Void)?
    var onOpenVideo: ((URL, SiteVideo) -> Void)? // site, video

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

    func scroll(_ delta: Int) {
        guard failure == nil || browser.screen == .sites else { return }
        if browser.page(by: delta, sites: store.all.count) {
            thumbnails.cancel()
            onChange?()
        }
    }

    // Everything but the search field takes the keyboard from it
    private func act(_ change: @escaping (SiteView) -> Void) -> () -> Void {
        { [weak self] in
            guard let self else { return }
            self.typing = false
            change(self)
            self.onChange?()
        }
    }

    // MARK: - The page

    // title: the page's heading (canvas, name, the line below it, where it ends, what the back button does)
    func layOut(_ c: Canvas, in area: CGRect, title: (Canvas, String, String, CGFloat, (() -> Void)?) -> Void) {
        let sites = store.all
        let pages = browser.pageCount(sites: sites.count)
        switch browser.screen {
        case .sites:
            title(c, "Sites", "Sites with a list of VR videos", area.maxX, nil)
            if sites.isEmpty {
                message(c, area, "No sites yet", "Click “Add site…” in the VR Player window on your monitor")
            }
            for (i, url) in browser.visible(sites).enumerated() {
                name(c, slot(i, in: area), symbol: "globe", SiteAddress.name(of: url), count: nil, chosen: false, act { $0.open(url) })
            }

        case .categories:
            title(c, browser.site.map { SiteAddress.name(of: $0) } ?? "", "\(browser.categories.count) lists", area.maxX,
                  act { view in if let site = view.browser.site { view.browser.open(site: site) } })
            // An ArraySlice keeps the indices of the whole list
            for (i, index) in browser.visible(browser.categories).indices.enumerated() {
                let item = browser.categories[index]
                name(c, slot(i, in: area), symbol: nil, item.name, count: item.videos.count, chosen: index == browser.category, act {
                    $0.draft = ""
                    $0.browser.open(category: index)
                })
            }

        case .videos:
            var right = area.maxX
            if !browser.categories.isEmpty {
                let field = CGRect(x: right - 236, y: 70, width: 236, height: 50)
                c.add(.fill(field, radius: 25, typing ? Ink.white(0.22) : c.isOver(field) ? Ink.hover : Ink.rest))
                if typing { c.add(.ring(field.insetBy(dx: 2, dy: 2), radius: 23, width: 2, Ink.accent)) }
                c.symbol("magnifyingglass", at: CGPoint(x: field.minX + 27, y: field.midY), size: 18, color: Ink.dim)
                let words = typing ? draft + "▏" : browser.query
                c.text(words.isEmpty ? "Search" : words, CGRect(x: field.minX + 48, y: field.minY, width: field.width - 62, height: field.height),
                       size: 18, color: words.isEmpty ? Ink.dim : Ink.text)
                c.press(field) { [weak self] in
                    guard let self else { return }
                    self.draft = self.browser.query
                    self.typing = true
                    self.onChange?()
                }
                right = c.pill(right: field.minX - 12, y: 70, symbol: "list.bullet", "Lists", action: act { $0.browser.showCategories() }).minX - 12
            }
            title(c, browser.site.map { SiteAddress.name(of: $0) } ?? "", browser.query.isEmpty ? browser.categoryName : "Found: “\(browser.query)”",
                  right, act {
                      $0.failure = nil
                      $0.browser.showSites()
                  })
            if let failure {
                message(c, area, "This site doesn't open", failure)
                c.button(CGRect(x: area.midX - 90, y: 500, width: 180, height: 54), symbol: "arrow.clockwise", "Try again", look: .main, action: act { $0.load() })
                return
            }
            if browser.results.isEmpty {
                message(c, area, loading ? "Loading…" : browser.query.isEmpty ? "No videos here" : "Nothing found", "")
            }
            let gap: CGFloat = 20, width = (area.width - 3 * gap) / 4, picture = (width * 9 / 16).rounded()
            for (i, video) in browser.visible(browser.results).enumerated() {
                let card = CGRect(x: area.minX + CGFloat(i % 4) * (width + gap), y: area.minY + 10 + CGFloat(i / 4) * (picture + 54),
                                  width: width, height: picture + 36)
                let key = browser.site.map { "site:" + SiteAddress.name(of: $0) + "|" + video.key }
                let watched = video.length > 0 ? key.flatMap { ResumeStore.position(for: $0) }.map { $0 / video.length } : nil
                videoCard(c, card, picture: picture, image: video.thumbnail.flatMap(thumbnails.image), name: video.title, below: "",
                          length: video.length, watched: watched, badges: [], action: act { view in
                    if let site = view.browser.site { view.onOpenVideo?(site, video) }
                })
            }
        }

        if pages > 1 {
            let y = area.maxY - 46
            c.round("chevron.left", at: CGPoint(x: area.midX - 92, y: y), look: .plain, enabled: browser.page > 0, action: act { $0.scroll(-1) })
            c.text("\(browser.page + 1) of \(pages)", CGRect(x: area.midX - 60, y: y - 20, width: 120, height: 40), size: 18, color: Ink.dim, align: .center)
            c.round("chevron.right", at: CGPoint(x: area.midX + 92, y: y), look: .plain, enabled: browser.page + 1 < pages, action: act { $0.scroll(1) })
        }
    }

    private func slot(_ i: Int, in area: CGRect) -> CGRect {
        let width = (area.width - 36) / 3
        return CGRect(x: area.minX + CGFloat(i % 3) * (width + 18), y: area.minY + 8 + CGFloat(i / 3) * 92, width: width, height: 76)
    }

    private func name(_ c: Canvas, _ rect: CGRect, symbol: String?, _ name: String, count: Int?, chosen: Bool, _ action: @escaping () -> Void) {
        c.add(.fill(rect, radius: 24, c.isOver(rect) ? Ink.white(0.19) : chosen ? Ink.white(0.15) : Ink.white(0.085)))
        if let symbol { c.symbol(symbol, at: CGPoint(x: rect.minX + 38, y: rect.midY), size: 23, color: Ink.accent) }
        let x = rect.minX + (symbol == nil ? 24 : 68)
        c.text(name, CGRect(x: x, y: rect.minY, width: rect.maxX - x - (count == nil ? 20 : 78), height: rect.height), size: 19, weight: .semibold)
        if let count {
            c.text("\(count)", CGRect(x: rect.maxX - 82, y: rect.minY, width: 60, height: rect.height), size: 17, color: Ink.dim, align: .right)
        }
        c.press(rect, action)
    }

    private func message(_ c: Canvas, _ area: CGRect, _ text: String, _ below: String) {
        c.text(text, CGRect(x: area.minX, y: 380, width: area.width, height: 40), size: 26, weight: .semibold, align: .center)
        c.text(below, CGRect(x: area.minX, y: 424, width: area.width, height: 34), size: 18, color: Ink.dim, align: .center)
    }
}
