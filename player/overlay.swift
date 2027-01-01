// The player's panel inside the headset: what is on it, and the mouse that works it.
//
// Two forms. With nothing playing it is a window, with a rail for videos, web,
// sites, the Mac's screens, places and settings. Over a video or the Mac's
// screens it is a bar with a few controls, low enough to leave the picture free;
// its buttons open a small window above it. pages.swift lays all of it out,
// canvas.swift draws it, and the shader puts it into the scene with the cursor.
//
// It appears when the mouse moves (over the Mac's screens: with the headset's
// button or ⌃⌥V). As long as the headset is worn the real cursor is captured
// (hidden and frozen over the headset's window, see updateMouse) and only its
// movements count. The bar goes away after 3 s.

import AppKit
import AVFoundation
import Metal

enum UIAction {
    case playPause, seekBack, seekFwd, recenter
    case seekFraction(Double) // seek to a fraction of the duration (timeline)
}

final class UIOverlay {
    // How far past its edge the cursor can go, in parts of the panel; the same
    // in the shader
    static let marginU = 0.05, marginV = 0.07

    enum Page {
        case videos, sites, places, settings // the window
        case player, desktop, web // the bar over a video, the Mac's screens, and a web page's settings
        var isWindow: Bool { [.videos, .sites, .places, .settings].contains(self) }
    }
    // What is open above the bar
    enum Extra { case picture, format, place }

    struct Entry {
        let url: URL
        let isDir: Bool
        let name: String
        let changed: Date
    }

    private(set) var active = false
    var page = Page.videos { didSet { if page != oldValue { extra = nil } } }
    var extra: Extra?

    // The virtual cursor, in points from the panel's top left corner
    private(set) var pointer = CGPoint(x: 640, y: 430)
    var cursorU: Double { pointer.x / Canvas.size.width }
    var cursorV: Double { pointer.y / Canvas.size.height }

    // Headset display in CG coordinates, nil in preview mode (no mouse capture).
    // Capture teleports the real cursor to its center; with the panel closed
    // the system cursor is hidden while over it (nothing to click, and it
    // shows in the headset as a stray arrow)
    var vrFrameCG: CGRect?
    private var cursorHidden = false

    weak var renderer: Renderer?
    var onAction: ((UIAction) -> Void)?
    var onOpenFile: ((URL) -> Void)?
    var onOpenSiteVideo: ((URL, SiteVideo) -> Void)? // site, video
    var onOpenWeb: (() -> Void)?
    var onOpenDesktop: (() -> Void)?
    var onCloseDesktop: (() -> Void)?
    // Takes the mouse for the panel while it is up over the Mac's screens
    var catcher: MenuCatcher?
    // macOS may be about to ask for access, is asking, or has its answer
    var onAccess: ((DiskAccess) -> Void)?

    // MARK: The list of videos

    private(set) var folder = FileManager.default.homeDirectoryForCurrentUser
    private(set) var entries: [Entry] = []
    // mkv is remuxed to an MP4 next to it on open (see Remuxer)
    private let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "mkv"]
    // Thumbnails and metadata of video files for the list
    let metaCache = VideoMetaCache()
    // Last opened file — highlighted in the list
    private(set) var currentFile: URL?
    var newestFirst = UserDefaults.standard.bool(forKey: "newestFirst") {
        didSet {
            UserDefaults.standard.set(newestFirst, forKey: "newestFirst")
            entries = Self.sorted(entries, newestFirst: newestFirst)
            scrollTo(0)
        }
    }
    // How far it is scrolled, in points: where it is going, and where it is
    private var scrollGoal = 0.0
    private(set) var scroll = 0.0
    // Set by the page: how far it can go
    var scrollRange = 0.0
    // Per-folder scroll position, to come back to the same spot
    private var scrollMemory: [String: Double] = [:]
    // Bring the open file into view once the page knows where it is
    var seeksCurrent = false

    // Directory reading runs in the background: on external/network volumes
    // it can block (disk spin-up, macOS access prompt)
    private(set) var loading = false
    private var loadStarted = 0.0
    private var loadToken = 0
    private var mouseCaptured = false
    // Whether macOS is asking (or may be about to ask) if we can read a folder
    private var access = DiskAccess.none
    private var hinted = false // the window about it is on the monitor
    private var readable: Set<String> = [] // the folders it has let us read
    // `--slow-list <seconds>` (automated checks): as if macOS was asking
    static var slowList = 0.0
    // Headset on the head (proximity sensor): headset off means normal work
    // at the Mac — don't touch the mouse and don't wake the panel
    private var hmdWorn = true

    // The Sites page. Lives as long as the panel, so its place in a site
    // survives playback
    private(set) lazy var siteView: SiteView = {
        let view = SiteView()
        view.onChange = { [weak self] in
            if self?.page == .sites { self?.redrawSoon() }
        }
        view.onOpenVideo = { [weak self] site, video in
            // The page stays up until the video is ready (or turns out unplayable)
            self?.showOSD("Opening…", duration: 2)
            self?.onOpenSiteVideo?(site, video)
        }
        return view
    }()

    // MARK: Drawing

    private let painter: Painter
    var texture: MTLTexture? { painter.texture }
    private var canvas = Canvas(pointer: nil)
    private var hot = -1 // what the cursor is over
    private var drawnAt = 0.0
    private var dirty = true

    private var lastActivity = CACurrentMediaTime()
    // Motion accumulator for waking the panel: filters out mouse jitter
    private var wakeAccum = 0.0
    private var lastWakeMove = 0.0
    private var lastButtonHeld = 0.0
    private var savedMousePos: CGPoint?

    // Timeline knob dragging: while LMB is held, the cursor position sets
    // the target fraction; the seek itself runs on release
    private(set) var scrubbing: Double?
    var volumeBefore: Float = 0 // the speaker was clicked
    // The slider being dragged
    private(set) var sliding: (slider: Canvas.Slider, track: CGRect)?

    // MARK: Notices
    //
    // A plate that is shown even without the panel (e.g. the volume)
    private var osdText: String?
    private var osdUntil = 0.0
    private var osdShown = false
    // Long-running status (MKV remux progress): shown whenever no transient
    // plate is up, so a passing notice can't wipe it
    private var stickyText: String?
    private var transientActive: Bool { osdUntil > CACurrentMediaTime() }
    private var osdActive: Bool { transientActive || stickyText != nil || (paused && !active) }
    // The lowest plate of all: the video stands still
    private var paused = false

    var notice: (text: String, symbol: String?)? {
        guard osdActive else { return nil }
        if transientActive, let osdText { return (osdText, nil) }
        if let stickyText { return (stickyText, nil) }
        return ("Paused — click to play", "pause.fill")
    }

    func showPause() {
        guard !paused else { return }
        paused = true
        dirty = true
    }

    func clearPause() {
        guard paused else { return }
        paused = false
        dirty = true
    }

    // What the shader should show: the panel and/or the plate
    // (not the picture from before the panel came or went)
    var displayVisible: Bool { (active || osdActive) && painter.showsPanel == active }

    // Remove the plate immediately (entering camera mode — image without UI)
    func clearOSD() {
        osdUntil = 0
        osdText = nil
        dirty = true
    }

    func setStickyOSD(_ text: String?) {
        stickyText = text
        dirty = true
    }

    func showOSD(_ text: String, duration: Double = 1.5) {
        osdText = text
        osdUntil = CACurrentMediaTime() + duration
        dirty = true
    }

    init(device: MTLDevice) {
        painter = Painter(device: device)
        metaCache.onUpdate = { [weak self] in self?.redrawSoon() }
    }

    func redrawSoon() { dirty = true }

    private func draw() {
        drawnAt = CACurrentMediaTime()
        dirty = false
        osdShown = osdActive
        canvas = Canvas(pointer: active && !rightHeld ? pointer : nil)
        if active { layOut(canvas) }
        layOutNotice(canvas)
        hot = hitIndex()
        painter.paint(canvas.shapes, panel: active)
    }

    // `--panel <page> <file>` (automated checks): a page of the panel, and its
    // picture in a file
    func showForCheck(_ name: String, to file: URL) {
        switch name {
        case "screen", "picture", "format", "place": page = renderer?.playing == nil ? .places : .player
        case "desktop": page = .desktop
        case "web": page = .web
        case "settings": page = .settings
        case "places": page = .places
        case "sites": page = .sites
        case "videos": page = .videos
        default: page = .player
        }
        if page == .player {
            extra = name == "screen" || name == "picture" ? .picture : name == "format" ? .format : name == "place" ? .place : nil
        }
        show()
        lastActivity = CACurrentMediaTime() + 60
        let c = Canvas(pointer: pointer)
        c.add(.fill(CGRect(origin: .zero, size: Canvas.size), radius: 0, CGColor(red: 0.22, green: 0.27, blue: 0.36, alpha: 1)))
        layOut(c)
        layOutNotice(c)
        var times: [Double] = []
        var made: CGImage?
        for _ in 0..<4 { // the first time, glass and symbols are new
            let asked = CACurrentMediaTime()
            made = painter.image(of: c.shapes)
            times.append((CACurrentMediaTime() - asked) * 1000)
        }
        let asked = CACurrentMediaTime()
        layOut(Canvas(pointer: pointer))
        print(String(format: "[panel] %@: laid out in %.2f ms, %d shapes drawn in %.1f ms, then %.1f", name,
                     (CACurrentMediaTime() - asked) * 1000, c.shapes.count, times[0], times[3]))
        guard let image = made else { return }
        // Nothing to click may lie over something else, or off the panel
        for (i, hit) in c.hits.enumerated() {
            if !CGRect(origin: .zero, size: Canvas.size).contains(hit.rect) { print("[panel] off the panel: \(hit.rect)") }
            for other in c.hits.dropFirst(i + 1) where hit.rect.insetBy(dx: 1, dy: 1).intersects(other.rect) {
                print("[panel] overlap: \(hit.rect) and \(other.rect)")
            }
        }
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: file)
    }

    // `--panel-do "<steps>"` (automated checks): wait <s>, click <x> <y>,
    // drag <x> <y> <x> <y>, wheel <steps>, say; in the panel's points
    func perform(script: String) {
        var steps = script.split(separator: ";").map { $0.split(separator: " ").map(String.init) }
        func next() {
            guard !steps.isEmpty else { return }
            let step = steps.removeFirst(), numbers = step.dropFirst().compactMap(Double.init)
            var pause = 0.3
            switch (step.first, numbers.count) {
            case ("wait", 1): pause = numbers[0]
            case ("click", 2), ("drag", 4):
                if !active { show() }
                pointer = CGPoint(x: numbers[0], y: numbers[1])
                draw()
                click()
                if numbers.count == 4 {
                    pointer = CGPoint(x: numbers[2], y: numbers[3])
                    if let sliding { slide(sliding.slider, along: sliding.track) }
                    if let track = scrubbing.flatMap({ _ in timelineTrack }) { scrubbing = fraction(on: track) }
                }
                mouseUp()
            case ("wheel", 1): scrollList(steps: Int(numbers[0]))
            case ("say", 0):
                let r = renderer, playing = r?.playing
                print("[check] panel \(active ? "up" : "away"), \(page)\(extra.map { " + \($0)" } ?? ""), \(folder.lastPathComponent), scrolled \(Int(scrollGoal)); "
                    + (playing.map { "\(r!.nowPlaying) \($0.isPaused ? "paused" : "playing") at \(Int($0.position.rounded())) s, \(r!.playbackRate)×, \(r!.formatSummary)" } ?? "nothing playing")
                    + "; screen \(Int(r?.screenWidthDeg ?? 0))°, volume \(Int(((r?.volume ?? 0) * 100).rounded()))%, \(r?.room.wanted.name ?? "")")
            default: print("[check] what is “\(step.joined(separator: " "))”?")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + pause, execute: next)
        }
        next()
    }

    // MARK: - Which page

    // The web page, while the mouse is for it
    var pageWithMouse: WebBrowser? {
        guard let web = renderer?.web, web.hasPointer, !(active && page == .web) else { return nil }
        return web
    }

    // The gear above a web page
    func openSettings() {
        page = .web
        show()
    }

    // A photograph arrived, or a bit more of it
    func roomChanged() { redrawSoon() }

    // The Mac's screens are up: the mouse and the keyboard are the Mac's until
    // the panel is called
    func desktopOpened() {
        leaveLists()
        hide()
        page = .desktop
    }

    func desktopClosed() { openBrowser() }

    // The button on the headset, or ⌃⌥V
    func togglePanel() {
        guard hmdWorn, renderer?.passthrough?.active != true, pageWithMouse == nil else { return }
        if active {
            guard renderer?.desktop != nil || renderer?.playing != nil else { return }
            hide()
        } else {
            if renderer?.desktop != nil {
                page = .desktop
            } else if !NSApp.isActive {
                NSApp.activate(ignoringOtherApps: true)
            }
            show()
            print("[player] panel called up")
        }
    }

    // What is playing now (picked here or opened from outside). Only a local
    // file moves the list's highlight and start folder
    func setCurrentSource(_ source: MediaSource) {
        if source.isLocal { currentFile = source.url }
        // Opened from outside (Finder, Dock) while a list was showing
        if page.isWindow { showControls() }
    }

    private func showControls() {
        leaveLists()
        page = .player
        redrawSoon()
    }

    // Pictures for the lists must not compete with playback
    private func leaveLists() {
        siteView.disappear()
        metaCache.cancelPending()
    }

    // Back to the bar, if there is a video to control
    func closeWindow() {
        if renderer?.playing != nil { showControls() }
    }

    // The page has the headset's view and the mouse to itself; the panel comes
    // back as the controls of a video watched in VR
    func webOpened() {
        hide()
        showControls()
    }

    func webClosed() { openBrowser() }

    var isWorn: Bool { hmdWorn }

    // Whichever list was used last
    func openBrowser() {
        if UserDefaults.standard.string(forKey: "lastBrowser") == "sites" {
            openSites()
        } else {
            openPicker()
        }
    }

    // at: straight to that site
    func openSites(at site: URL? = nil) {
        UserDefaults.standard.set("sites", forKey: "lastBrowser")
        metaCache.cancelPending()
        page = .sites
        siteView.appear()
        if let site { siteView.open(site) }
        if !active { show() }
        redrawSoon()
    }

    // A site was added or removed on the monitor
    func sitesChanged() {
        if page == .sites { siteView.appear() }
    }

    // `--play-first` (automated checks): play the first video once the list is in
    func playFirstWhenListed() {
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self, let video = self.siteView.firstVideo, let site = self.siteView.openSite else { return }
            timer.invalidate()
            self.onOpenSiteVideo?(site, video)
        }
    }

    // A key for the Sites page's search field; false — not taken
    func typeKey(_ event: NSEvent) -> Bool {
        guard active, page == .sites, siteView.typeKey(event) else { return false }
        markActivity()
        return true
    }

    func open(_ other: Page) {
        switch other {
        case .videos: openPicker()
        case .sites: openSites()
        default:
            leaveLists()
            page = other
            redrawSoon()
        }
    }

    // MARK: - The list of videos

    func openPicker(startDir: URL? = nil) {
        UserDefaults.standard.set("files", forKey: "lastBrowser")
        siteView.disappear()
        page = .videos
        var dir = startDir
        if dir == nil, let current = currentFile {
            dir = current.deletingLastPathComponent()
        }
        if dir == nil, let saved = UserDefaults.standard.string(forKey: "lastFile") {
            currentFile = URL(fileURLWithPath: saved)
        }
        if dir == nil, let saved = UserDefaults.standard.string(forKey: "lastDir") {
            let url = URL(fileURLWithPath: saved)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                dir = url
            }
        }
        if dir == nil {
            let movies = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
            dir = FileManager.default.fileExists(atPath: movies.path)
                ? movies : FileManager.default.homeDirectoryForCurrentUser
        }
        load(dir!)
        if !active { show() }
        redrawSoon()
    }

    func open(_ entry: Entry) {
        if entry.isDir {
            load(entry.url)
            return
        }
        UserDefaults.standard.set(entry.url.deletingLastPathComponent().path, forKey: "lastDir")
        UserDefaults.standard.set(entry.url.path, forKey: "lastFile")
        currentFile = entry.url
        scrollMemory[folder.path] = scrollGoal
        // The list stays up until the video is there: an MKV takes a while
        metaCache.cancelPending()
        onOpenFile?(entry.url)
        redrawSoon()
    }

    // The folder this one is in; above the disk itself are the drives
    var parent: URL? {
        folder.path == "/Volumes" ? nil : folder.path == "/" ? URL(fileURLWithPath: "/Volumes") : folder.deletingLastPathComponent()
    }

    func load(_ dir: URL) {
        // Remember where we stopped in the folder we are leaving
        if !entries.isEmpty { scrollMemory[folder.path] = scrollGoal }
        folder = dir
        (scroll, scrollGoal) = (0, 0)
        entries = []
        metaCache.cancelPending() // thumbnails of the folder we left are no longer needed
        loading = true
        loadStarted = CACurrentMediaTime()
        loadToken += 1
        let token = loadToken
        redrawSoon()

        // The question comes up where the mouse and the active window are: both
        // have to be on the monitor by then
        let resolved = dir.resolvingSymlinksInPath().path
        let guarded = DiskAccess.guarded(resolved, home: FileManager.default.homeDirectoryForCurrentUser.path)
        let mayAsk = guarded.map { !readable.contains($0) } ?? false || Self.slowList > 0
        if mayAsk {
            access = .mayAsk
            updateMouse(moved: false)
            onAccess?(.mayAsk)
        } else if access == .mayAsk {
            access = .none
        }

        let exts = videoExtensions
        let slow = Self.slowList
        Self.slowList = 0
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + (mayAsk ? 0.3 : 0)) {
            if slow > 0 { Thread.sleep(forTimeInterval: slow) }
            var denied = false
            // Resolve symlinks: /Volumes/Macintosh HD points to /
            let target = dir.resolvingSymlinksInPath()
            var contents: [URL] = []
            do {
                contents = try FileManager.default.contentsOfDirectory(
                    at: target, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey], options: [.skipsHiddenFiles])
            } catch {
                denied = (error as? CocoaError)?.code == .fileReadNoPermission
                print("[player] can't read \(target.path): \(error.localizedDescription)")
            }

            var found: [Entry] = []
            for url in contents {
                // fileExists follows symlinks — important for /Volumes/Macintosh HD
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
                      isDir.boolValue || exts.contains(url.pathExtension.lowercased()) else { continue }
                let changed = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                found.append(Entry(url: url, isDir: isDir.boolValue, name: url.lastPathComponent, changed: changed ?? .distantPast))
            }
            // An MKV already remuxed is played through its MP4 next to it:
            // list only that one
            let paths = Set(found.map(\.url.path))
            found.removeAll {
                !$0.isDir && Remuxer.handles($0.url) && paths.contains(Remuxer.remuxURL(for: $0.url).path)
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let guarded, !denied { self.readable.insert(guarded) }
                guard self.loadToken == token else { return }
                self.entries = Self.sorted(found, newestFirst: self.newestFirst)
                self.loading = false
                self.seeksCurrent = self.currentFile?.deletingLastPathComponent().path == dir.path
                self.scrollTo(self.scrollMemory[dir.path] ?? 0)
                self.scroll = self.scrollGoal
                self.settleAccess()
                if denied {
                    self.showOSD("macOS doesn't let VR Player read this folder. See the window on your monitor", duration: 10)
                    self.hinted = true // goes with the next folder that can be read
                    self.onAccess?(.asking)
                }
                self.redrawSoon()
            }
        }
    }

    // Folders first
    private static func sorted(_ list: [Entry], newestFirst: Bool) -> [Entry] {
        list.sorted {
            if $0.isDir != $1.isDir { return $0.isDir }
            if newestFirst, $0.changed != $1.changed { return $0.changed > $1.changed }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    // Answered, or another folder was opened meanwhile
    private func settleAccess() {
        access = .none
        guard hinted else { return }
        hinted = false
        print("[player] macOS has its answer")
        clearOSD()
        onAccess?(.none)
    }

    private func scrollTo(_ wanted: Double) { scrollGoal = max(0, wanted) }

    // To where the page says something is, at once
    func jump(to place: Double) {
        scrollGoal = max(0, min(scrollRange, place))
        scroll = scrollGoal
    }

    // Steps of the wheel, + is down
    func scrollList(steps: Int) {
        markActivity()
        if page == .sites {
            siteView.scroll(steps > 0 ? 1 : -1)
        } else if page == .videos {
            scrollGoal = max(0, min(scrollRange, scrollGoal + Double(steps) * 130))
            scrollMemory[folder.path] = scrollGoal
        }
    }

    // The panel is up with something to scroll
    var showsList: Bool { active && (page == .videos || page == .sites) }

    // MARK: - Every frame

    private var rightHeld: Bool { NSEvent.pressedMouseButtons & 0x2 != 0 }

    func tick() {
        let now = CACurrentMediaTime()
        let (dx, dy) = mouseMovement()
        let moved = dx != 0 || dy != 0
        updateMouse(moved: moved)
        updateStrayCursor()
        // While the right button is held, the mouse moves the screen or tilts
        // the scene: don't move the panel cursor and don't show the panel
        let rightHeld = rightHeld

        // Over the Mac's screens the panel doesn't come by itself
        if renderer?.desktop != nil, !active {
            keepMouseOnScreens()
            drawNotice()
            return
        }

        // A web page takes the mouse instead of the panel
        if let web = pageWithMouse {
            hide()
            if NSApp.isActive, moved, !rightHeld { web.moveCursor(dx: dx, dy: dy) }
            drawNotice()
            return
        }

        // Any mouse button: while pressed and for half a second after,
        // movement doesn't wake the panel — a click always nudges the mouse
        if NSEvent.pressedMouseButtons != 0 { lastButtonHeld = now }

        if moved && hasInput {
            lastActivity = max(lastActivity, now)
            if active && !rightHeld {
                let size = Canvas.size, edgeX = size.width * Self.marginU, edgeY = size.height * Self.marginV
                pointer.x = min(size.width + edgeX, max(-edgeX, pointer.x + dx * 1.1))
                pointer.y = min(size.height + edgeY, max(-edgeY, pointer.y + dy * 1.1))
            } else if !active && !rightHeld && hmdWorn && renderer?.passthrough?.active != true {
                // In camera mode there is no UI at all: the panel doesn't
                // appear and the mouse isn't captured — you can just look
                // around. A micro-shift from pressing/releasing a button
                // doesn't wake the panel: movement near a press is ignored
                // entirely; otherwise require a noticeable accumulated path
                // without long pauses
                if now - lastButtonHeld < 0.5 {
                    wakeAccum = 0
                } else {
                    if now - lastWakeMove > 0.3 { wakeAccum = 0 }
                    lastWakeMove = now
                    wakeAccum += abs(dx) + abs(dy)
                    if wakeAccum > 15 { show() }
                }
            }
        }

        // Reading takes long: macOS is asking on the monitor. That takes the focus
        // from the app, so this comes before everything that depends on it
        if loading && access != .asking && now - loadStarted > 2 {
            access = .asking
            hinted = true
            print("[player] reading a folder takes long: macOS is probably asking for access")
            // Stays until it is answered
            showOSD("macOS asks about your videos. Take the headset off and click Allow", duration: 3600)
            onAccess?(.asking)
        }

        // Without an open video the hidden panel means an empty scene: whoever
        // puts on the headset won't guess to move the mouse, so keep it up
        if !active && hmdWorn && NSApp.isActive && renderer?.video == nil && renderer?.web == nil
            && renderer?.desktop == nil && renderer?.passthrough?.active != true {
            if page.isWindow { show() } else { openBrowser() }
        }

        guard active else {
            drawNotice()
            return
        }

        // Another app is in front (and not just still giving way)
        if !hasInput, now - shownAt > 1 {
            hide()
            return
        }

        if let sliding {
            if moved { slide(sliding.slider, along: sliding.track) }
            lastActivity = max(lastActivity, now)
        }
        // Only the bar goes away by itself, and not while it is in use
        if rightHeld || page != .player || extra != nil || scrubbing != nil { lastActivity = max(lastActivity, now) }
        if rightHeld { return }
        if now - lastActivity > 3 {
            hide()
            return
        }

        // The list glides to where the wheel sent it
        var gliding = false
        if page == .videos, abs(scrollGoal - scroll) > 0.3 {
            scroll += (scrollGoal - scroll) * 0.16
            if abs(scrollGoal - scroll) <= 0.3 { scroll = scrollGoal }
            gliding = true
        }

        // Anew when something changed, often while something moves
        let over = hitIndex()
        var age = page == .player ? 0.5 : 2
        if sliding != nil || scrubbing != nil || gliding {
            age = 0
        } else if over >= 0, case .timeline = canvas.hits[over].action, moved {
            age = 0 // the time under the cursor
        }
        if let track = scrubbing.flatMap({ _ in timelineTrack }) { scrubbing = fraction(on: track) }
        // (two frames apart at least: Painter needs some of the processor as well)
        if (dirty || over != hot || osdShown != osdActive || now - drawnAt > age), now - drawnAt > 0.015 { draw() }
    }

    // The panel is away, but a plate may have come or gone
    private func drawNotice() {
        if dirty || osdShown != osdActive { draw() }
    }

    // Proximity sensor state change (already debounced in Renderer)
    func setWorn(_ worn: Bool) {
        guard worn != hmdWorn else { return }
        hmdWorn = worn
        if !worn {
            hide()
        } else if !NSApp.isActive, renderer?.desktop == nil {
            comeToFront()
        }
        updateMouse(moved: false)
    }

    // The mouse belongs to the headset for as long as it is worn. Letting go of
    // it whenever the panel hid put it back on the monitor: the wheel then went
    // to the window under it, and a click brought another app to the front,
    // after which the panel no longer came up
    private func updateMouse(moved: Bool) {
        // The Mac's screens are up: the mouse is the Mac's, and the panel's only
        // while that is there
        if renderer?.desktop != nil {
            behindSince = nil
            if mouseCaptured { releaseMouse() }
            guard let catcher, let frame = vrFrameCG else { return }
            if active, !catcher.isVisible {
                caughtFrom = CGEvent(source: nil)?.location
                catcher.raise(over: NSRect(x: frame.minX, y: NSScreen.screens[0].frame.height - frame.maxY,
                                           width: frame.width, height: frame.height))
                park(at: CGPoint(x: frame.midX, y: frame.midY))
            } else if !active, catcher.isVisible {
                dropCatcher()
            } else if active, let at = CGEvent(source: nil)?.location,
                      !frame.insetBy(dx: frame.width / 4, dy: frame.height / 4).contains(at) {
                park(at: CGPoint(x: frame.midX, y: frame.midY)) // room to move in every direction
            }
            return
        }
        dropCatcher()
        // Free for the monitor: headset off, no headset, a dialog there, or the
        // cameras are on to look at the room (and perhaps the Mac)
        let ours = DiskAccess.mouseInHeadset(worn: hmdWorn, hasHeadset: vrFrameCG != nil, dialog: NSApp.modalWindow != nil,
                                             cameras: renderer?.passthrough?.active == true, access: access)
        if NSApp.isActive {
            behindSince = nil
            comebacks = 0
        } else if ours {
            let since = behindSince ?? CACurrentMediaTime()
            behindSince = since
            // By itself a few times, then whenever the mouse is moved
            if moved || (comebacks < 3 && CACurrentMediaTime() - since > 1.5) { comeToFront() }
        }
        if ours && NSApp.isActive {
            captureMouse()
        } else {
            releaseMouse()
        }
    }

    // Where the mouse was when the panel took it from the Mac
    private var caughtFrom: CGPoint?

    private func dropCatcher() {
        guard let catcher, catcher.isVisible else { return }
        catcher.orderOut(nil)
        if let caughtFrom { park(at: caughtFrom) }
        caughtFrom = nil
    }

    // Without the second call macOS holds the mouse still for a moment
    private func park(at point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    // The mouse and the keys are ours
    private var hasInput: Bool { NSApp.isActive || catcher?.isVisible == true }

    private func mouseMovement() -> (Double, Double) {
        if let catcher, catcher.isVisible { return catcher.takeMovement() }
        let (dx, dy) = CGGetLastMouseDelta()
        return (Double(dx), Double(dy))
    }

    // The headset's display lies next to the others, and there the arrow would be lost
    private func keepMouseOnScreens() {
        guard hmdWorn, let frame = vrFrameCG, let at = CGEvent(source: nil)?.location, frame.contains(at),
              let back = DeskLayout.nearest(at, on: renderer?.desktop?.layout.screens.map(\.frame) ?? []) else { return }
        park(at: back)
    }

    // Something else came to the front while the headset is on, where it can't
    // be seen: take the mouse and the keyboard back
    private var behindSince: Double?
    private var comebacks = 0
    private var lastComeToFront = 0.0
    private func comeToFront() {
        let now = CACurrentMediaTime()
        guard now - lastComeToFront > 1, let frame = vrFrameCG else { return }
        lastComeToFront = now
        comebacks += 1
        print("[player] another app was in front (\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")) — back to the player")
        NSApp.activate(ignoringOtherApps: true)
        // macOS may refuse. Then the next click settles it: put it on our window
        if let at = CGEvent(source: nil)?.location, !frame.contains(at) {
            savedMousePos = at
            CGWarpMouseCursorPosition(CGPoint(x: frame.midX, y: frame.midY))
        }
    }

    private func updateStrayCursor() {
        // While captured the cursor stays hidden
        guard !mouseCaptured else { return }
        var wantHidden = false
        if hmdWorn, NSApp.isActive, renderer?.desktop == nil,
           let frame = vrFrameCG, let pos = CGEvent(source: nil)?.location {
            wantHidden = frame.contains(pos)
        }
        setCursorHidden(wantHidden)
    }

    // NSCursor hide/unhide calls are counted: only act on a change
    private func setCursorHidden(_ hidden: Bool) {
        guard hidden != cursorHidden else { return }
        cursorHidden = hidden
        if hidden { NSCursor.hide() } else { NSCursor.unhide() }
    }

    private func captureMouse() {
        guard let frame = vrFrameCG, hmdWorn, !mouseCaptured else { return }
        mouseCaptured = true
        if let at = CGEvent(source: nil)?.location, !frame.contains(at) { savedMousePos = at }
        CGWarpMouseCursorPosition(CGPoint(x: frame.midX, y: frame.midY))
        CGAssociateMouseAndMouseCursorPosition(0)
        setCursorHidden(true)
    }

    private func releaseMouse() {
        // macOS puts its question where the mouse is: never on the headset's display
        let stranded = access == .mayAsk && vrFrameCG.map { $0.contains(CGEvent(source: nil)?.location ?? .zero) } == true
        guard mouseCaptured || stranded else { return }
        mouseCaptured = false
        CGAssociateMouseAndMouseCursorPosition(1)
        setCursorHidden(false)
        if let pos = savedMousePos ?? monitorCentre {
            CGWarpMouseCursorPosition(pos)
        }
    }

    private var monitorCentre: CGPoint? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8), count: UInt32 = 0
        guard CGGetActiveDisplayList(8, &ids, &count) == .success else { return nil }
        let frames = ids.prefix(Int(count)).map { CGDisplayBounds($0) }
        return frames.first { $0 != vrFrameCG }.map { CGPoint(x: $0.midX, y: $0.midY) }
    }

    private var shownAt = 0.0

    private func show() {
        active = true
        shownAt = CACurrentMediaTime()
        lastActivity = max(lastActivity, shownAt)
        // Where a click is most likely wanted
        switch page {
        case .player: pointer = CGPoint(x: 640, y: 786)
        case .desktop, .web: pointer = CGPoint(x: 640, y: 640)
        default: pointer = CGPoint(x: 702, y: 470)
        }
        renderer?.anchorPanel() // pin the panel in front of the current gaze
        draw()
    }

    // 0…1 while it comes up
    var arrival: Float { active ? Float(min(1, (CACurrentMediaTime() - shownAt) / 0.16)) : 1 }

    func hide() {
        guard active else { return }
        active = false
        sliding = nil
        scrubbing = nil
        extra = nil
        dirty = true
        if page == .web { page = .player }
        // Called up again over a video, it is the controls
        if page.isWindow, renderer?.playing != nil { showControls() }
        if renderer?.desktop != nil { updateMouse(moved: false) } // gives it back at once
    }

    // Esc; false — there was nothing to close
    func escape() -> Bool {
        guard active else { return false }
        if extra != nil {
            extra = nil
            redrawSoon()
        } else if renderer?.playing != nil || !page.isWindow {
            hide()
        } else {
            return false
        }
        return true
    }

    // The wheel nudges the mouse too: that must not bring up the panel
    func markWheel() {
        lastButtonHeld = CACurrentMediaTime()
        lastActivity = max(lastActivity, lastButtonHeld)
    }

    func markActivity() { lastActivity = max(lastActivity, CACurrentMediaTime()) }

    // MARK: - Clicks

    private func hitIndex() -> Int { canvas.hits.lastIndex { $0.rect.contains(pointer) } ?? -1 }

    func click() {
        markActivity()
        let index = hitIndex()
        guard index >= 0 else {
            // Beside the panel: it goes, unless there is nothing behind it
            guard !canvas.windows.contains(where: { $0.contains(pointer) }) else { return }
            if extra != nil {
                extra = nil
            } else if renderer?.playing != nil || !page.isWindow {
                hide()
            }
            redrawSoon()
            return
        }
        switch canvas.hits[index].action {
        case .press(let action): action()
        case .slide(let slider, let track):
            sliding = (slider, track)
            slide(slider, along: track)
        case .timeline(let track):
            if renderer?.playing?.length != nil { scrubbing = fraction(on: track) }
        }
        redrawSoon()
    }

    func mouseUp() {
        if let sliding {
            self.sliding = nil
            print("[player] \(sliding.slider): \(reading(sliding.slider).text)")
        } else if let target = scrubbing {
            scrubbing = nil
            onAction?(.seekFraction(target))
        } else {
            return
        }
        markActivity()
        redrawSoon()
    }

    private var timelineTrack: CGRect? {
        for hit in canvas.hits {
            if case .timeline(let track) = hit.action { return track }
        }
        return nil
    }

    // Where the cursor is along it
    func fraction(on track: CGRect) -> Double { max(0, min(1, (pointer.x - track.minX) / track.width)) }
}
