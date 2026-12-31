// A small web browser seen in the headset: DeoVR, YouTube and any other page on
// a big screen, and "Watch in VR", which wraps the page's playing video around
// the viewer.
//
// The browser is an ordinary window on the monitor, invisible while the headset
// is worn (it shows itself when the headset comes off, for signing in and the
// like). The headset sees it without any screen capture: Core Animation draws
// the window's own layers into a Metal texture (LayerPicture), and the renderer
// shows that texture like a frame of video. The one thing missing from those
// layers is video, which macOS draws in another process: agent.js, running in
// the page, paints it into a canvas there.
//
// For "Watch in VR" that canvas covers the page at the video's own size, the
// texture holds just that, and the shader projects it. Head tracking therefore
// runs at the headset's full rate whatever the page does.
//
// Pages are only shown and clicked: the player never takes the address of a
// video, saves one, skips an ad or fills in a password.
//
// Everything here runs on the main thread.
import AppKit
import Metal
import QuartzCore
import WebKit

// MARK: - Layers into a texture

// The way Core Animation is made to do this comes from Halliday's PagePicture
// (MIT, see THIRD-PARTY.md)
private final class LayerPicture {
    let texture: MTLTexture
    private let layer: CALayer
    private let renderer: CARenderer
    private let born = CACurrentMediaTime()
    var age: Double { CACurrentMediaTime() - born }
    private var mipmapsAreOld = true
    private(set) var isReady = false
    private(set) var drawn = 0

    // part: what of the layer to show, in its own coordinates (origin bottom-left)
    init?(layer: CALayer, part: CGRect, width: Int, height: Int, device: MTLDevice, queue: MTLCommandQueue) {
        let description = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: true)
        description.usage = [.renderTarget, .shaderRead]
        description.storageMode = .private
        guard let texture = device.makeTexture(descriptor: description) else { return nil }
        self.texture = texture
        self.layer = layer
        // On the frames' own queue: drawn before the frame that reads it
        renderer = CARenderer(mtlTexture: texture, options: [kCARendererMetalCommandQueue: queue])
        renderer.layer = layer
        renderer.bounds = CGRect(x: 0, y: 0, width: width, height: height)

        // The renderer draws one point per pixel and its rows upwards: scale and
        // turn over everything below the layer, about its anchor point. The
        // window itself looks wrong meanwhile, which is why it is invisible
        let sx = CGFloat(width) / part.width, sy = CGFloat(height) / part.height
        let ax = layer.bounds.width * layer.anchorPoint.x, ay = layer.bounds.height * layer.anchorPoint.y
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.sublayerTransform = CATransform3DConcat(
            CATransform3DMakeScale(sx, -sy, 1),
            CATransform3DMakeTranslation((sx - 1) * ax - sx * part.minX, sy * part.maxY - (1 + sy) * ay, 0))
        CATransaction.commit()
    }

    // Once a frame. Draws only when something changed
    func update() {
        // A renderer draws nothing of a layer it was only just given
        guard renderer.layer != nil, age > 0.15 else { return }
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        if !isReady { renderer.addUpdate(renderer.bounds) }
        if !renderer.updateBounds().isEmpty {
            renderer.render()
            isReady = true
            mipmapsAreOld = true
            drawn += 1
        }
        renderer.endFrame()
    }

    func makeMipmaps(_ commands: MTLCommandBuffer) {
        guard mipmapsAreOld, let blit = commands.makeBlitCommandEncoder() else { return }
        mipmapsAreOld = false
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
    }

    // The texture keeps its last picture
    func detach() { renderer.layer = nil }

    static func restore(_ layer: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.sublayerTransform = CATransform3DIdentity
        CATransaction.commit()
    }
}

// MARK: - The bar above the page

private final class WebBar: NSView, NSTextFieldDelegate {
    enum Item: String, CaseIterable { case close, back, forward, reload, home, address, keyboard, smaller, larger, settings, watch }

    // On the monitor the address is an ordinary text field. In the headset its
    // editor must never open: from the moment it joins the window's layers, the
    // renderer that draws them for the headset shows no change to the bar or the
    // keyboard any more. There the bar shows the text and the typing itself
    let field = NSTextField()
    var inHeadset = false {
        didSet {
            typed = nil
            field.isHidden = inHeadset
            needsDisplay = true
        }
    }
    // The address while it is being typed in the headset
    var typed: TypedText? { didSet { if typed != oldValue { needsDisplay = true } } }
    var address = "" {
        didSet {
            if field.stringValue != address { field.stringValue = address }
            if address != oldValue { needsDisplay = true }
        }
    }
    var onItem: ((Item) -> Void)?
    var onAddress: ((String) -> Void)?
    var progress = 1.0 { didSet { if progress != oldValue { needsDisplay = true } } }
    var enabled: Set<Item> = [] { didSet { if enabled != oldValue { needsDisplay = true } } }
    var hovered: Item? { didSet { if hovered != oldValue { needsDisplay = true } } }

    private static let symbols: [Item: String] = [
        .close: "xmark", .back: "chevron.left", .forward: "chevron.right", .reload: "arrow.clockwise",
        .home: "house", .smaller: "minus.magnifyingglass", .larger: "plus.magnifyingglass",
        .keyboard: "keyboard", .settings: "gearshape.fill",
    ]
    private var rects: [Item: CGRect] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let height = frame.height, y = 6.0, h = height - 12
        var x = 8.0
        for item in [Item.close, .back, .forward, .reload, .home] {
            rects[item] = CGRect(x: x, y: y, width: 48, height: h)
            x += 54
        }
        let watch = 176.0
        rects[.watch] = CGRect(x: frame.width - 8 - watch, y: y, width: watch, height: h)
        for (i, item) in [Item.settings, .larger, .smaller, .keyboard].enumerated() {
            rects[item] = CGRect(x: frame.width - 8 - watch - 54 * Double(i + 1), y: y, width: 48, height: h)
        }
        let address = CGRect(x: x, y: y, width: rects[.keyboard]!.minX - 6 - x, height: h)
        rects[.address] = address

        field.font = .systemFont(ofSize: 18)
        field.textColor = .white
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.appearance = NSAppearance(named: .darkAqua)
        field.placeholderString = "Search or type an address"
        field.delegate = self
        let textHeight = 24.0
        field.frame = CGRect(x: address.minX + 14, y: address.midY - textHeight / 2,
                             width: address.width - 28, height: textHeight)
        addSubview(field)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp,
                                                             .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { nil }

    // For the automated checks
    func middle(of item: Item) -> CGPoint? { rects[item].map { CGPoint(x: $0.midX, y: $0.midY) } }

    func item(at point: CGPoint) -> Item? {
        rects.first { $0.value.contains(point) }?.key
    }

    var isTyping: Bool { typed != nil || field.currentEditor() != nil }

    func startTyping() {
        if inHeadset {
            typed = TypedText(address)
        } else {
            if !isTyping { window?.makeFirstResponder(field) }
            field.currentEditor()?.selectAll(nil)
        }
    }

    func click(at point: CGPoint) {
        guard let item = item(at: point) else { return }
        let works = item == .address || enabled.contains(item)
        print("[web] bar: \(item.rawValue)\(works ? "" : ", nothing to do")")
        if item == .address {
            // By hand rather than by passing the click on: a text field follows
            // the real mouse until it is released
            if let now = typed {
                let (area, scrolled) = textPlace
                typed?.put(at: now.index(at: Double(point.x - area.minX) + scrolled, width: Self.width))
            } else {
                startTyping()
            }
        } else if works {
            onItem?(item)
        }
    }

    // On the monitor
    override func mouseDown(with event: NSEvent) { click(at: convert(event.locationInWindow, from: nil)) }
    override func mouseMoved(with event: NSEvent) { hovered = item(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { hovered = nil }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        onAddress?(field.stringValue)
        return true
    }

    // MARK: The address in the headset

    private static let font = NSFont.systemFont(ofSize: 18)
    private static func width(_ text: String) -> Double {
        text.isEmpty ? 0 : Double(NSAttributedString(string: text, attributes: [.font: font]).size().width)
    }

    // Where the text goes, and how far a long one has moved to the left to keep
    // the place of typing in view
    private var textPlace: (area: CGRect, scrolled: Double) {
        let area = field.frame
        return (area, max(0, typed.map { Self.width($0.before) - Double(area.width) + 4 } ?? 0))
    }

    private func drawAddress() {
        let (area, scrolled) = textPlace
        let height = ceil(Self.font.ascender - Self.font.descender)
        var line = CGRect(x: area.minX - scrolled, y: area.midY - height / 2, width: area.width, height: height)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        var text = typed?.text ?? address
        var color = NSColor.white
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        area.insetBy(dx: -4, dy: -4).clip()
        if let typed {
            style.lineBreakMode = .byClipping
            line.size.width = max(area.width, Self.width(text) + 20)
            if typed.isAllSelected {
                NSColor(red: 0.30, green: 0.38, blue: 0.85, alpha: 1).setFill()
                CGRect(x: line.minX - 2, y: line.minY - 1, width: Self.width(text) + 4, height: height + 2).fill()
            } else {
                NSColor(red: 0.62, green: 0.68, blue: 1, alpha: 1).setFill()
                CGRect(x: line.minX + Self.width(typed.before), y: line.minY - 1, width: 2.5, height: height + 2).fill()
            }
        }
        if text.isEmpty {
            text = field.placeholderString ?? ""
            color = NSColor(white: 1, alpha: 0.45)
            line.origin.x += typed == nil ? 0 : 7
        }
        NSAttributedString(string: text, attributes: [.font: Self.font, .foregroundColor: color, .paragraphStyle: style])
            .draw(in: line)
    }

    override func draw(_ dirtyRect: NSRect) {
        defer { if inHeadset { drawAddress() } }
        NSColor(white: 0.11, alpha: 1).setFill()
        bounds.fill()
        for (item, rect) in rects {
            let on = item == .address || enabled.contains(item)
            let fill: NSColor
            switch item {
            case .address: fill = NSColor(white: typed != nil ? 0.3 : hovered == item ? 0.26 : 0.2, alpha: 1)
            case .watch where on: fill = NSColor(red: 0.36, green: 0.42, blue: 0.95, alpha: 1)
            default: fill = NSColor(white: 0.17, alpha: 1)
            }
            (on && hovered == item && item != .address ? fill.blended(withFraction: 0.3, of: .white) ?? fill : fill).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9).fill()

            let color = NSColor(white: 1, alpha: on ? 1 : 0.3)
            if let name = Self.symbols[item] {
                let look = NSImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
                if let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(look) {
                    let size = image.size
                    image.draw(in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                                          width: size.width, height: size.height))
                }
            } else if item == .watch {
                let text = NSAttributedString(string: "Watch in VR", attributes: [
                    .font: NSFont.systemFont(ofSize: 19, weight: .semibold), .foregroundColor: color])
                let size = text.size()
                text.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
            }
        }
        if progress < 1 {
            NSColor(red: 0.36, green: 0.42, blue: 0.95, alpha: 1).setFill()
            CGRect(x: 0, y: 0, width: bounds.width * max(0.05, progress), height: 3).fill()
        }
    }
}

// MARK: - The browser

private final class WebWindow: NSWindow {
    var onShortcut: ((String) -> Bool)?

    override var canBecomeKey: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .option, .control]) == .command,
           let key = event.charactersIgnoringModifiers, onShortcut?(key) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

@preconcurrency @MainActor
final class WebBrowser: NSObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate,
                        @preconcurrency PlaybackControls {
    enum State { case page, watching }

    nonisolated static let pageSize = CGSize(width: 1280, height: 720)
    nonisolated static let barHeight: CGFloat = 52
    nonisolated static let size = CGSize(width: pageSize.width, height: pageSize.height + barHeight)

    // What the headset shows
    private(set) var state = State.page
    // The page's main video, as last reported
    private(set) var video: PageVideo?

    // The watched video is in the picture, or turned out to be another one
    var onWatch: (() -> Void)?
    var onPage: (() -> Void)?
    var onClosed: (() -> Void)?
    var onMessage: ((String, Double) -> Void)?
    var onScreenSize: ((Float) -> Void)?
    var onSettings: (() -> Void)?
    // The watched video is waiting for data
    var onBusy: ((Bool) -> Void)?

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let window: WebWindow
    private var host = NSView(frame: CGRect(origin: .zero, size: WebBrowser.size))
    private let bar = WebBar(frame: CGRect(x: 0, y: WebBrowser.pageSize.height, width: WebBrowser.pageSize.width,
                                         height: WebBrowser.barHeight))
    private let keyboard = WebKeyboard(frame: CGRect(x: 0, y: 0, width: WebBrowser.pageSize.width, height: WebKeyboard.height))
    private let configuration = WKWebViewConfiguration()
    // The last one is in front: a page's pop-up windows open over it
    private var pages: [WKWebView] = []
    private var observers: [NSKeyValueObservation] = []
    private var inHeadset = false
    private var closed = false
    private var activity: NSObjectProtocol?

    // The page and the frames inside it that have announced themselves
    private struct Frame {
        let info: WKFrameInfo
        let isTop: Bool
        var video: PageVideo?
    }
    private var frames: [String: Frame] = [:]
    private var watchedFrame: String?
    private var watchAfterAd = false
    private var shownFormat = ""

    private var page: WKWebView { pages[pages.count - 1] }
    private var pageRect: CGRect { CGRect(origin: .zero, size: Self.pageSize) }

    init(device: MTLDevice, queue: MTLCommandQueue, screen: NSScreen?) {
        self.device = device
        self.queue = queue
        let area = (screen ?? NSScreen.screens[0]).visibleFrame
        let size = Self.size
        window = WebWindow(
            contentRect: CGRect(x: max(area.minX, area.midX - size.width / 2),
                                y: max(area.minY, area.midY - size.height / 2), width: size.width, height: size.height),
            styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        super.init()

        window.title = "VR Player — web"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.onShortcut = { [weak self] in self?.shortcut($0) ?? false }
        host.wantsLayer = true
        host.addSubview(bar)
        keyboard.isHidden = true
        keyboard.onKey = { [weak self] in self?.typeKey($0) }
        host.addSubview(keyboard)
        window.contentView = host

        configuration.preferences.isElementFullscreenEnabled = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsAirPlayForMediaPlayback = false
        // Sites look for the browser they were tested with; the player's own
        // name goes last
        configuration.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15 VRPlayer/1.0"
        if let url = Bundle.main.url(forResource: "agent", withExtension: "js"),
           let source = try? String(contentsOf: url, encoding: .utf8) {
            configuration.userContentController.addUserScript(
                WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        } else {
            print("[web] !!! agent.js is missing from the app: videos won't show")
        }
        // Weak: the controller would otherwise keep the browser forever
        configuration.userContentController.add(MessagePort(self), contentWorld: .page, name: "vrplayer")

        bar.onItem = { [weak self] in self?.perform($0) }
        bar.onAddress = { [weak self] in self?.go(to: $0) }
        addPage(configuration)
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled], reason: "Browsing in the headset")
    }

    // MARK: Pages

    // What was typed into the address field
    private func go(to text: String) {
        guard let url = WebAddress.destination(for: text) else { return }
        open(url)
    }

    private func stopTyping() {
        guard bar.typed != nil else { return }
        bar.typed = nil
        showKeyboard(false)
        updateBar()
    }

    // nil — the start page
    func open(_ url: URL?) {
        stopTyping()
        window.makeFirstResponder(page)
        if let url {
            print("[web] opening \(SiteAddress.name(of: url))")
            page.load(URLRequest(url: url))
        } else {
            page.loadHTMLString(Self.startPage, baseURL: nil)
        }
    }

    private static let startPage = """
        <!doctype html><html><head><meta charset="utf-8"><title>Start</title><style>
        body { margin: 0; height: 100vh; background: #14161c; color: #fff; display: flex; flex-direction: column;
               align-items: center; justify-content: center; gap: 44px; font: 24px -apple-system, sans-serif; }
        div { display: flex; gap: 32px; }
        a { width: 340px; padding: 62px 0; border-radius: 22px; background: #2a2f3d; color: #fff; text-align: center;
            text-decoration: none; font-size: 38px; font-weight: 600; }
        a:hover { background: #5c6bf2; }
        p { margin: 0; color: #a9afbf; text-align: center; line-height: 1.6; }
        </style></head><body>
        <div><a href="https://deovr.com/">DeoVR</a><a href="https://www.youtube.com/">YouTube</a></div>
        <p>For any other site, click the address field above and type.<br>
        Start a video, then click <b>Watch in VR</b> or the site’s own full-screen button.</p>
        </body></html>
        """

    private var isOnStartPage: Bool { page.url.map(WebAddress.isWeb) != true }

    @discardableResult
    private func addPage(_ configuration: WKWebViewConfiguration) -> WKWebView {
        let view = WKWebView(frame: pageRect, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        // The window counts as covered while it is invisible, and WebKit stops
        // pages nobody can see. Twice the pixels keeps text sharp from any monitor
        view.setPrivate("_setWindowOcclusionDetectionEnabled:", to: false)
        view.setPrivate("_setOverrideDeviceScaleFactor:", to: 2)
        pages.last?.isHidden = true
        pages.append(view)
        host.addSubview(view, positioned: .below, relativeTo: bar)
        pageChanged()
        return view
    }

    private func dropPage(_ view: WKWebView) {
        guard pages.count > 1, let index = pages.firstIndex(of: view) else { return }
        view.stopLoading()
        view.removeFromSuperview()
        pages.remove(at: index)
        page.isHidden = false
        pageChanged()
        // It announced itself long ago: have it report again
        page.evaluateJavaScript("__vrplayer.mode(\(inHeadset))", in: nil, in: .page)
    }

    // Another page is in front, or the page went somewhere else
    private func pageChanged() {
        frames.removeAll()
        video = nil
        watchAfterAd = false
        if target == .watching { showPage() }
        observers = [
            page.observe(\.title) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateBar() } },
            page.observe(\.url) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateBar() } },
            page.observe(\.canGoBack) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateBar() } },
            page.observe(\.canGoForward) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateBar() } },
            page.observe(\.estimatedProgress) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateBar() } },
        ]
        // Not out of the hands of someone typing the next address
        if inHeadset, !bar.isTyping { window.makeFirstResponder(page) }
        updateBar()
    }

    private func updateBar() {
        guard !closed else { return }
        var enabled: Set<WebBar.Item> = [.close, .address]
        if inHeadset { enabled.formUnion([.smaller, .larger, .keyboard, .settings]) }
        if page.canGoBack || pages.count > 1 || !isOnStartPage { enabled.insert(.back) }
        if page.canGoForward { enabled.insert(.forward) }
        if !isOnStartPage { enabled.formUnion([.reload, .home]) }
        if inHeadset, video != nil { enabled.insert(.watch) }
        bar.enabled = enabled
        bar.progress = page.isLoading ? page.estimatedProgress : 1
        if !bar.isTyping { bar.address = isOnStartPage ? "" : page.url?.absoluteString ?? "" }
    }

    private func perform(_ item: WebBar.Item) {
        if ![.keyboard, .smaller, .larger].contains(item) { stopTyping() }
        switch item {
        case .close: close()
        case .back: goBack()
        case .forward: page.goForward()
        case .reload: page.reload()
        case .home: open(nil)
        case .smaller: onScreenSize?(-5)
        case .larger: onScreenSize?(5)
        case .keyboard: showKeyboard(keyboard.isHidden)
        case .settings: onSettings?()
        case .watch: watch()
        case .address: break
        }
    }

    func goForward() {
        if page.canGoForward { page.goForward() }
    }

    func goBack() {
        if page.canGoBack {
            page.goBack()
        } else if pages.count > 1 {
            dropPage(page)
        } else {
            open(nil)
        }
    }

    // With ⌘
    private func shortcut(_ key: String) -> Bool {
        switch key {
        case "a" where bar.typed != nil: bar.typed?.selectAll()
        case "v" where bar.typed != nil: bar.typed?.insert(NSPasteboard.general.string(forType: .string) ?? "")
        case "l": bar.startTyping()
        case "r": page.reload()
        case "[": goBack()
        case "]": page.goForward()
        case "w": close()
        default: return false
        }
        return true
    }

    func close() {
        guard !closed else { return }
        closed = true
        observers.removeAll()
        current?.detach()
        pending?.detach()
        configuration.userContentController.removeAllScriptMessageHandlers()
        for view in pages {
            view.navigationDelegate = nil
            view.uiDelegate = nil
            view.stopLoading()
            view.loadHTMLString("", baseURL: nil) // the sound stops now, not when it is freed
            view.removeFromSuperview()
        }
        window.delegate = nil
        window.close()
        HeadsetAudio.giveBackOutput()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        print("[web] closed")
        onClosed?()
    }

    func comeForward() { window.makeKeyAndOrderFront(nil) }

    func windowWillClose(_ notification: Notification) { close() }

    // MARK: Headset or monitor

    // In the headset the window is invisible and drawn from its layers. With the
    // headset off it is a normal window on the monitor
    func setInHeadset(_ on: Bool) {
        guard !closed else { return }
        let first = current == nil && pending == nil
        guard on != inHeadset || first else { return }
        // Taken off in the middle of a film: nothing to see on the monitor
        if !on, target == .watching { return }
        inHeadset = on
        bar.inHeadset = on
        // As sharp as the page, whatever the monitor's pixels
        for view in [bar, keyboard] as [NSView] { view.layer?.contentsScale = on ? 2 : window.backingScaleFactor }
        window.alphaValue = on ? 0 : 1
        window.ignoresMouseEvents = on
        window.makeKeyAndOrderFront(nil)
        if on {
            window.makeFirstResponder(page)
            cursor = CGPoint(x: Self.size.width / 2, y: Self.size.height / 2)
            HeadsetAudio.takeOverOutput()
            startPicture(.page)
        } else {
            current?.detach()
            pending?.detach()
            current = nil
            pending = nil
            renewHost()
            HeadsetAudio.giveBackOutput()
        }
        bar.hovered = nil
        showKeyboard(false)
        tellFrames("__vrplayer.mode(\(on))")
        updateBar()
    }

    // Once a renderer has had the window's layers, the window itself stays blank.
    // Below a new parent view it shows them again
    private func renewHost() {
        // Out of its window for a moment, a page may pause its video
        let wasPlaying = video.map { !$0.paused && !$0.ended } ?? false
        defer {
            if wasPlaying {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    MainActor.assumeIsolated { self?.control("play") }
                }
            }
        }
        host.layer.map(LayerPicture.restore)
        let new = NSView(frame: host.frame)
        new.wantsLayer = true
        for view in host.subviews {
            view.removeFromSuperview()
            new.addSubview(view)
        }
        host = new
        window.contentView = new
        window.makeFirstResponder(page)
    }

    // MARK: The picture

    private var current: LayerPicture?
    // Takes over once it has drawn something; until then the old picture stays
    private var pending: LayerPicture?
    private var pendingState = State.page
    private var target: State { pending == nil ? state : pendingState }

    var texture: MTLTexture? { current?.isReady == true ? current?.texture : nil }

    private func startPicture(_ wanted: State, width: Int = Int(WebBrowser.size.width) * 2,
                              height: Int = Int(WebBrowser.size.height) * 2) {
        guard let layer = host.layer else { return }
        current?.detach()
        pending?.detach()
        pending = LayerPicture(layer: layer, part: wanted == .page ? host.bounds : pageRect,
                               width: width, height: height, device: device, queue: queue)
        pendingState = wanted
        if pending == nil { print("[web] !!! no texture of \(width)×\(height)") }
    }

    // Once a frame, before the frame is encoded
    func update() {
        guard !closed else { return }
        keyboard.update()
        noteWaiting()
        guard let next = pending else {
            current?.update()
            return
        }
        next.update()
        guard next.isReady else {
            // Handed over before the window was properly up, it stays empty
            if next.age > 0.5 { startPicture(pendingState, width: next.texture.width, height: next.texture.height) }
            return
        }
        current = next
        pending = nil
        let changed = state != pendingState
        state = pendingState
        if state == .watching {
            shownFormat = ""
            noteFormat()
        } else if changed {
            window.makeKey()
            onPage?()
        }
    }

    // The picture standing still for want of data says so
    private var waitingSince: Double?
    private var saysBusy = false
    private func noteWaiting() {
        let now = CACurrentMediaTime()
        if state == .watching, video?.waiting == true, video?.paused == false {
            waitingSince = waitingSince ?? now
        } else {
            waitingSince = nil
        }
        let busy = waitingSince.map { now - $0 > 0.8 } ?? false
        if busy != saysBusy {
            saysBusy = busy
            onBusy?(busy)
        }
    }

    func makeMipmaps(_ commands: MTLCommandBuffer) { current?.makeMipmaps(commands) }

    // MARK: Watching

    var title: String { page.title ?? "" }
    var videoKey: String { page.url.map(WebAddress.key(for:)) ?? "web:" }
    var formatName: String { video.map { WebFormat.formatName(title: title, video: $0) } ?? "" }

    private func noteFormat() {
        let format = videoKey + " " + formatName
        guard state == .watching, format != shownFormat else { return }
        shownFormat = format
        onWatch?()
    }

    func watch() {
        guard inHeadset, target == .page else { return }
        guard let (name, frame) = mainFrame, let video = frame.video, video.pixels > 0 else {
            print("[web] nothing to watch: \(frames.count) frames, \(frames.values.filter { $0.video != nil }.count) with a video")
            onMessage?("Start a video on the page first", 3)
            return
        }
        if video.locked {
            onMessage?("This video is copy-protected and can’t be shown here", 5)
            return
        }
        // An ad has its own buttons, and those are on the page
        if video.ad {
            watchAfterAd = true
            onMessage?("VR starts after the ad", 3)
            return
        }
        watchAfterAd = false
        watchedFrame = name
        if !frame.isTop { page.evaluateJavaScript("__vrplayer.arm()", in: nil, in: .page) }
        tell(frame, "__vrplayer.watch(\(video.id), 8192)")
    }

    func showPage() {
        guard target == .watching else { return }
        watchedFrame.flatMap { frames[$0] }.map { tell($0, "__vrplayer.unwatch()") }
        watchedFrame = nil
        startPicture(.page)
    }

    // The frame with the video to act on
    private var mainFrame: (String, Frame)? {
        if let watchedFrame, let frame = frames[watchedFrame] { return (watchedFrame, frame) }
        func weight(_ frame: Frame) -> Int {
            guard let video = frame.video else { return -1 }
            return video.pixels * (video.paused ? 1 : 10)
        }
        return frames.filter { $0.value.video != nil }.max { weight($0.value) < weight($1.value) }
            .map { ($0.key, $0.value) }
    }

    private func tell(_ frame: Frame, _ script: String) {
        page.evaluateJavaScript(script.replacingOccurrences(of: "__vrplayer.", with: "window.__vrplayer?."),
                                in: frame.info, in: .page) { [weak self] result in
            // The frame has gone from the page
            guard case .failure = result else { return }
            MainActor.assumeIsolated {
                guard let self, let name = self.frames.first(where: { $0.value.info === frame.info })?.key,
                      name != self.watchedFrame, !frame.isTop else { return }
                self.frames[name] = nil
            }
        }
    }

    private func tellFrames(_ script: String) {
        for frame in frames.values { tell(frame, script) }
    }

    // Weak link from the page's message port
    private final class MessagePort: NSObject, WKScriptMessageHandler {
        weak var browser: WebBrowser?
        init(_ browser: WebBrowser) { self.browser = browser }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            browser?.receive(message)
        }
    }

    // From agent.js; but any script of the page could send the same, so nothing
    // here does more than a click on the page's own button would
    private func receive(_ message: WKScriptMessage) {
        guard !closed, message.webView === page, let body = message.body as? [String: Any],
              let type = body["type"] as? String, let name = body["frame"] as? String, name.count < 20 else { return }
        if frames[name] == nil {
            guard frames.count < 80 else { return }
            let frame = Frame(info: message.frameInfo, isTop: message.frameInfo.isMainFrame, video: nil)
            frames[name] = frame
            tell(frame, "__vrplayer.mode(\(inHeadset))")
        }
        switch type {
        case "video":
            frames[name]?.video = PageVideo(body)
            videoChanged()
        case "watching":
            guard name == watchedFrame, let width = body["width"] as? Int, let height = body["height"] as? Int,
                  (2...8192).contains(width), (2...8192).contains(height) else { return }
            print("[web] video in the page: \(width)×\(height), \(body["kind"] as? String ?? "")")
            showKeyboard(false)
            // It was asked for: a video that stands still looks like a fault
            if video?.paused == true, target == .page { play(rate: 1) }
            startPicture(.watching, width: width, height: height)
        case "fullscreen":
            watch()
        case "stuck":
            print("[web] the picture stood still while the video played on: started it again")
        case "typing":
            // Only after a click: pages put the cursor in fields by themselves
            let wanted = body["on"] as? Bool ?? false
            if wanted, CACurrentMediaTime() - lastClick.time < 1.5 {
                showKeyboard(true)
            } else if !wanted, !bar.isTyping {
                showKeyboard(false)
            }
        case "failed":
            guard name == watchedFrame else { return }
            print("[web] can't paint the video: \((body["why"] as? String ?? "").prefix(200))")
            showPage()
            onMessage?("This video can’t be shown here", 5)
        case "rate":
            guard name == watchedFrame, let rate = body["pictures"] as? Double else { return }
            print(String(format: "[web] %.1f pictures/s from the page (%@), %d drawn", rate,
                         body["kind"] as? String ?? "", current?.drawn ?? 0))
        default:
            break
        }
    }

    private func videoChanged() {
        let before = video
        video = mainFrame?.1.video
        if let before, let video, before.id == video.id,
           before.muted != video.muted || abs(before.volume - video.volume) > 0.01 {
            print("[web] page volume \(Int(video.volume * 100))%\(video.muted ? ", muted" : "")")
        }
        if (before == nil) != (video == nil) { updateBar() }
        if let video, before.map({ ($0.id, $0.width, $0.shape, $0.half) != (video.id, video.width, video.shape, video.half) }) ?? true {
            print("[web] video \(video.width)×\(video.height)"
                + (video.shape.isEmpty ? "" : ", \(video.shape)\(video.half ? " 180°" : "") \(video.eyes)")
                + (video.locked ? ", copy-protected" : ""))
        }
        if target == .watching {
            if video == nil || video?.ended == true {
                showPage()
            } else if video?.ad == true {
                watchAfterAd = true
                showPage()
                onMessage?("An ad — VR comes back after it", 3)
            } else {
                noteFormat()
            }
        } else if watchAfterAd, let video, !video.ad, !video.ended, video.pixels > 0 {
            watch()
        }
    }

    // MARK: Playback (PlaybackControls)

    var isPaused: Bool { video?.paused ?? true }
    var position: Double { video?.time ?? 0 }
    var length: Double? { video.flatMap { $0.length > 0 ? $0.length : nil } }

    private func control(_ what: String, _ value: Double = 0) {
        guard let (_, frame) = mainFrame, let video = frame.video else { return }
        tell(frame, "__vrplayer.control(\(video.id), '\(what)', \(value))")
    }

    func pause() {
        control("pause")
        video?.paused = true
    }

    func play(rate: Float) {
        control("rate", Double(rate))
        control("play")
        video?.paused = false
    }

    func seek(toSeconds seconds: Double) {
        let to = max(0, min(seconds, length ?? seconds))
        control("seek", to)
        video?.time = to // the page's own answer comes a moment later
    }

    func seek(bySeconds seconds: Double) { seek(toSeconds: position + seconds) }

    // The page's own volume, 0…1. Used only where the headset has none itself
    var pageVolume: Double { video.map { $0.muted ? 0 : $0.volume } ?? 1 }

    func setPageVolume(_ volume: Double) {
        control("volume", max(0, min(1, volume)))
        video?.volume = volume
        video?.muted = false
    }

    // A page that is muted or turned all the way down gets its sound back
    func makeAudible() {
        guard let video, video.muted || video.volume < 0.05 else { return }
        print("[web] the page was silent: volume back up")
        setPageVolume(1)
    }

    // MARK: Mouse and keyboard in the headset

    // In points from the top left of the picture
    private var cursor = CGPoint(x: WebBrowser.size.width / 2, y: WebBrowser.size.height / 2)
    private var pressedPage = false
    private var lastClick = (time: 0.0, at: CGPoint.zero, count: 0)

    // Where the page takes the mouse from the panel
    var hasPointer: Bool { !closed && inHeadset && target == .page }
    var cursorUV: SIMD2<Float> {
        SIMD2(Float(cursor.x / Self.size.width), Float(cursor.y / Self.size.height))
    }

    private var windowPoint: CGPoint { CGPoint(x: cursor.x, y: Self.size.height - cursor.y) }

    private func mouseEvent(_ type: NSEvent.EventType, clicks: Int = 0) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: windowPoint, modifierFlags: NSEvent.modifierFlags,
                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                           context: nil, eventNumber: 0, clickCount: clicks, pressure: type == .leftMouseUp ? 0 : 1)
    }

    func moveCursor(dx: Double, dy: Double) {
        cursor.x = max(0, min(Self.size.width - 1, cursor.x + dx))
        cursor.y = max(0, min(Self.size.height - 1, cursor.y + dy))
        if pressedPage {
            // A release that got lost would leave the page dragging, a volume
            // slider for instance, wherever the mouse goes next
            if NSEvent.pressedMouseButtons & 0x1 == 0 {
                _ = mouseUp()
            } else {
                mouseEvent(.leftMouseDragged).map(page.mouseDragged(with:))
                return
            }
        }
        if overKeyboard {
            keyboard.hover(keyboard.convert(windowPoint, from: nil))
            bar.hovered = nil
            return
        }
        keyboard.hover(nil)
        let overBar = cursor.y < Self.barHeight
        bar.hovered = overBar ? bar.item(at: bar.convert(windowPoint, from: nil)) : nil
        guard !overBar, let event = mouseEvent(.mouseMoved) else { return }
        // WebKit takes mouse moves from an object of its own, not from the view
        let move = #selector(NSResponder.mouseMoved(with:))
        for area in page.trackingAreas where area.owner !== page {
            if let owner = area.owner as? NSObject, owner.responds(to: move) {
                owner.perform(move, with: event)
                return
            }
        }
    }

    func mouseDown() {
        if NSApp.keyWindow !== window { window.makeKeyAndOrderFront(nil) }
        if overKeyboard {
            keyboard.press()
            return
        }
        guard cursor.y >= Self.barHeight else {
            bar.click(at: bar.convert(windowPoint, from: nil))
            if bar.isTyping, inHeadset { showKeyboard(true) }
            return
        }
        let now = CACurrentMediaTime()
        let again = now - lastClick.time < NSEvent.doubleClickInterval
            && hypot(cursor.x - lastClick.at.x, cursor.y - lastClick.at.y) < 6
        lastClick = (now, cursor, again ? lastClick.count + 1 : 1)
        stopTyping()
        window.makeFirstResponder(page)
        pressedPage = true
        mouseEvent(.leftMouseDown, clicks: lastClick.count).map(page.mouseDown(with:))
    }

    // false — the button didn't go down on the page. The release belongs to the
    // page even if the press has already put its video in VR
    func mouseUp() -> Bool {
        keyboard.release()
        guard pressedPage else { return false }
        pressedPage = false
        mouseEvent(.leftMouseUp, clicks: lastClick.count).map(page.mouseUp(with:))
        return true
    }

    // The same scroll, but at the cursor. An event without a window carries its
    // place on the screen, which WebKit reads as the place in the window
    func scroll(_ event: NSEvent) {
        guard cursor.y >= Self.barHeight, !overKeyboard, let copy = event.cgEvent?.copy() else { return }
        copy.location = CGPoint(x: windowPoint.x, y: NSScreen.screens[0].frame.height - windowPoint.y)
        NSEvent(cgEvent: copy).map(page.scrollWheel(with:))
    }

    // MARK: The keyboard for the mouse

    private var overKeyboard: Bool { !keyboard.isHidden && windowPoint.y < WebKeyboard.height }

    private func showKeyboard(_ on: Bool) {
        guard keyboard.isHidden == on else { return }
        keyboard.isHidden = !on
        keyboard.reset()
        guard on else {
            page.evaluateJavaScript("window.__vrplayer?.settle()", in: nil, in: .page)
            return
        }
        host.addSubview(keyboard) // over a page opened since
        // The field may be under it
        let free = Self.pageSize.height - WebKeyboard.height
        page.evaluateJavaScript("window.__vrplayer?.reveal(\(free))", in: nil, in: .page)
    }

    private func typeKey(_ key: WebKeyboard.Key) {
        if bar.typed != nil {
            switch key {
            case .hide: showKeyboard(false)
            case .text(let character): bar.typed?.insert(String(character))
            case .space: bar.typed?.insert(" ")
            case .word(let word): bar.typed?.insert(word)
            case .delete: bar.typed?.delete()
            case .left: bar.typed?.move(by: -1)
            case .right: bar.typed?.move(by: 1)
            case .enter: go(to: bar.typed?.text ?? "")
            case .shift, .symbols: break
            }
            return
        }
        switch key {
        case .hide: showKeyboard(false)
        case .text(let character): press(character)
        case .space: press(" ")
        case .word(let word): word.forEach { press($0) }
        case .delete: press(code: 51, "\u{7F}")
        case .left: press(code: 123, "\u{F702}")
        case .right: press(code: 124, "\u{F703}")
        case .enter:
            press(code: 36, "\r")
            showKeyboard(false)
        case .shift, .symbols: break
        }
    }

    private func press(_ character: Character) {
        guard let key = KeyCodes.key(for: character) else { return }
        press(code: key.code, String(character), shift: key.shift)
    }

    private func press(code: UInt16, _ text: String, shift: Bool = false) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: shift ? .shift : [],
                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                             context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false,
                             keyCode: code).map { window.sendEvent($0) }
        }
    }

    func ownsKeys(_ event: NSEvent) -> Bool {
        !closed && target == .page && (inHeadset || event.window === window)
    }

    // A key pressed while the page is up: true — taken care of
    func takeKey(_ event: NSEvent) -> Bool {
        showKeyboard(false) // the real one is at hand
        if let answer = pendingQuestion {
            guard event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 53 else { return true }
            pendingQuestion = nil
            onMessage?(event.keyCode == 53 ? "Cancelled" : "OK", 1)
            answer(event.keyCode != 53)
            return true
        }
        if bar.typed != nil {
            typeAddress(event)
            return true
        }
        guard event.window !== window || NSApp.keyWindow !== window else { return false }
        // Another of the player's windows had the keyboard
        window.makeKeyAndOrderFront(nil)
        if let own = NSEvent.keyEvent(
            with: event.type, location: .zero, modifierFlags: event.modifierFlags, timestamp: event.timestamp,
            windowNumber: window.windowNumber, context: nil, characters: event.characters ?? "",
            charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "", isARepeat: event.isARepeat,
            keyCode: event.keyCode) {
            window.sendEvent(own)
        }
        return true
    }

    // The real keyboard, while the address is typed in the headset
    private func typeAddress(_ event: NSEvent) {
        switch event.keyCode {
        case 36, 76: go(to: bar.typed?.text ?? "")
        case 53: stopTyping()
        case 51: bar.typed?.delete()
        case 117: bar.typed?.deleteForward()
        case 123: bar.typed?.move(by: -1)
        case 124: bar.typed?.move(by: 1)
        case 115, 126: bar.typed?.put(at: 0)
        case 119, 125: bar.typed?.put(at: Int.max)
        default: bar.typed?.insert(event.characters ?? "")
        }
    }

    // MARK: Questions from the page

    private var pendingQuestion: ((Bool) -> Void)?

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        onMessage?(String(message.prefix(90)), 5)
        completionHandler()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        pendingQuestion?(false)
        pendingQuestion = nil
        if inHeadset {
            onMessage?(String(message.prefix(60)) + " — Enter: OK, Esc: Cancel", 20)
            pendingQuestion = { answer in MainActor.assumeIsolated { completionHandler(answer) } }
        } else {
            let alert = NSAlert()
            alert.messageText = String(message.prefix(400))
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { answer in completionHandler(answer == .alertFirstButtonReturn) }
        }
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        decisionHandler(.deny) // no site needs the Mac's camera or microphone here
    }

    // A link or script that wants a new window
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard webView === page, pages.count < 6 else { return nil }
        return addPage(configuration)
    }

    func webViewDidClose(_ webView: WKWebView) { dropPage(webView) }

    // MARK: Loading

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let scheme = action.request.url?.scheme?.lowercased() ?? ""
        // Links into other apps lead out of the headset
        decisionHandler(["http", "https", "about", "blob", "data"].contains(scheme) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        if !response.canShowMIMEType, response.isForMainFrame { onMessage?("Downloads aren’t supported", 3) }
        decisionHandler(response.canShowMIMEType ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard webView === page else { return }
        pageChanged()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { updateBar() }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        updateBar()
        let code = (error as NSError).code
        guard code != NSURLErrorCancelled, code != 102 else { return } // 102: stopped by decidePolicyFor
        print("[web] can't open the page: \(error.localizedDescription)")
        onMessage?("Can’t open this page", 4)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        print("[web] the page crashed, loading it again")
        guard webView === page else { return }
        pageChanged()
        webView.reload()
    }

    // MARK: Automated checks

    // `--web-do "wait 3; move 200 300; click; type hello; watch; key 3"`. Keys go
    // through the app like pressed ones; the rest is what the mouse would do
    func perform(script: String) {
        let codes = Dictionary(uniqueKeysWithValues: zip("asdfhgzxcv", 0...9)).merging(
            ["b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35,
             "l": 37, "j": 38, "k": 40, "n": 45, "m": 46, " ": 49]) { a, _ in a }
        Task { @MainActor in
            for step in script.split(separator: ";") {
                let words = step.split(separator: " ").map(String.init)
                let numbers = words.dropFirst().compactMap(Double.init)
                switch words.first {
                case "wait": try? await Task.sleep(nanoseconds: UInt64((numbers.first ?? 1) * 1e9))
                case "move": moveCursor(dx: (numbers.first ?? 0) - cursor.x, dy: (numbers.last ?? 0) - cursor.y)
                case "click": mouseDown(); _ = mouseUp()
                case "watch": watch()
                case "bar": // one of the bar's items by name: the mouse goes there and clicks
                    guard let item = words.last.flatMap(WebBar.Item.init), let at = bar.middle(of: item) else { break }
                    let inWindow = bar.convert(at, to: nil)
                    moveCursor(dx: inWindow.x - cursor.x, dy: Self.size.height - inWindow.y - cursor.y)
                    if words.count > 2 { break } // "bar over home": only there
                    mouseDown()
                    _ = mouseUp()
                case "tap": // keys on the headset's keyboard: letters, or its special keys by name
                    let special: [String: WebKeyboard.Key] = ["enter": .enter, "shift": .shift, "delete": .delete,
                                                              "hide": .hide, "space": .space, "symbols": .symbols]
                    let taps: [WebKeyboard.Key] = words.dropFirst().flatMap { word -> [WebKeyboard.Key] in
                        if let key = special[word] { return [key] }
                        return word.map { .text($0) }
                    }
                    for key in taps {
                        guard let at = keyboard.middle(of: key) else { print("[check] no key \(key)"); continue }
                        let inWindow = keyboard.convert(at, to: nil)
                        moveCursor(dx: inWindow.x - cursor.x, dy: Self.size.height - inWindow.y - cursor.y)
                        mouseDown()
                        _ = mouseUp()
                    }
                case "settings": onSettings?()
                case "off", "on": setInHeadset(words[0] == "on")
                case "type", "key":
                    for (code, text) in words[0] == "key" ? [(UInt16(numbers.first ?? 0), "")]
                        : words.dropFirst().joined(separator: " ").map({ (UInt16(codes[$0] ?? 0), String($0)) }) {
                        for type in [NSEvent.EventType.keyDown, .keyUp] {
                            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: NSApp.keyWindow?.windowNumber ?? 0, context: nil,
                                             characters: text, charactersIgnoringModifiers: text, isARepeat: false,
                                             keyCode: code).map { NSApp.postEvent($0, atStart: false) }
                        }
                    }
                case "say":
                    print("[check] address “\(bar.typed?.text ?? bar.address)”\(bar.typed == nil ? "" : " being typed")"
                        + (keyboard.isHidden ? "" : ", keyboard"))
                    print("[check] bar drawn at \(bar.layer?.contentsScale ?? 0)×, monitor \(window.backingScaleFactor)×")
                    print("[check] \(state) “\(title)” time \(String(format: "%.1f", position)) "
                        + "\(isPaused ? "paused" : "playing") picture \(texture?.width ?? 0)×\(texture?.height ?? 0)")
                default: break
                }
                print("[check] \(step)")
            }
        }
    }
}

private extension WKWebView {
    // Switches without public names; skipped if a future macOS drops them
    func setPrivate(_ name: String, to value: Bool) {
        let selector = NSSelectorFromString(name)
        guard responds(to: selector) else { print("[web] no \(name)"); return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method(for: selector), to: Setter.self)(self, selector, value)
    }

    func setPrivate(_ name: String, to value: CGFloat) {
        let selector = NSSelectorFromString(name)
        guard responds(to: selector) else { print("[web] no \(name)"); return }
        typealias Setter = @convention(c) (AnyObject, Selector, CGFloat) -> Void
        unsafeBitCast(method(for: selector), to: Setter.self)(self, selector, value)
    }
}
