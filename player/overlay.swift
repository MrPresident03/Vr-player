// Floating control panel and file picker shown inside the headset.
//
// Appears on mouse movement. As long as the headset is worn, the real cursor is
// captured (hidden and frozen over the headset window, see updateMouse) and its
// deltas move a virtual cursor over the panel. After 3 s of inactivity the panel
// hides. The panel is drawn with CoreGraphics into a texture; the cursor is
// drawn in the shader.
//
// Two pages of settings, "Screen…" and "Place…", with sliders; they also open
// over a web page.
//
// File picker mode: scrollable list of folders and video files; opens
// automatically when started without an argument, or via the "File…" button.
//
// Timeline: progress bar with click and drag seeking; on hover it shows the
// time at the cursor position.

import AppKit
import AVFoundation
import Metal

enum UIAction {
    case playPause, seekBack, seekFwd, seekBack30, seekFwd30,
         volDown, volUp, recenter, cycleProjection, cycleStereo
    case seekFraction(Double) // seek to a fraction of the duration (timeline)
}

final class UIOverlay {
    static let texW = 1024
    static let texH = 512

    // Margin around the panel reachable by the cursor (texture fractions; the
    // same values are hard-coded in the shader) — clicking it hides the panel
    static let marginU = 0.05
    static let marginV = 0.10

    private enum PanelMode { case controls, picker, format, sites, screen, place, desktop }

    private enum ButtonAction {
        case ui(UIAction)
        case pickerEntry(Int)
        case pickerUp, pickerDown, pickerCancel, pickerDrives
        case showSites
        case showWeb
        case showDesktop, closeDesktop, deskSound
        case site(Int) // element of SiteView
        case stopVideo // close the file and return to the list
        case timeline
        // "Format" submenu: explicit selection instead of cycling
        case showFormat, formatDone, formatReset
        case setProjection(Projection), setStereo(StereoLayout), setSpeed(Float)
        case toggleFlip, fovDown, fovUp
        case cycleSpeed
        case slider(Slider)
        case showScreen, showPlace, settingsDone, screenReset, toggleLeaning
        case choosePlace(Place), setClock(ClockPlace)
    }

    private enum Slider { case volume, size, distance, height, side, zoom, depth, sharpness, brightness, light,
                               deskSize, deskDistance, deskHeight, deskBend }

    private struct Button {
        let rect: CGRect // CG texture coordinates (origin bottom-left)
        let label: () -> String
        let action: ButtonAction
        var highlighted = false // currently open file
    }

    private struct PickerEntry {
        let url: URL
        let isDir: Bool
        let name: String
    }

    private(set) var texture: MTLTexture
    private(set) var active = false

    // Virtual cursor in panel texture coordinates: u right, v down, 0..1
    private(set) var cursorU: Double = 0.5
    private(set) var cursorV: Double = 0.5

    // Headset display in CG coordinates, nil in preview mode (no mouse capture).
    // Capture teleports the real cursor to its center; with the panel closed
    // the system cursor is hidden while over it (nothing to click, and it
    // shows in the headset as a stray arrow)
    var vrFrameCG: CGRect?
    private var cursorHidden = false

    weak var renderer: Renderer?
    var onOpenFile: ((URL) -> Void)?
    var onOpenSiteVideo: ((URL, SiteVideo) -> Void)? // site, video
    var onOpenWeb: (() -> Void)?
    var onOpenDesktop: (() -> Void)?
    var onCloseDesktop: (() -> Void)?
    // Takes the mouse for the panel while it is up over the Mac's screens
    var catcher: MenuCatcher?
    // macOS may be about to ask for access, is asking, or has its answer
    var onAccess: ((DiskAccess) -> Void)?

    private var mode = PanelMode.controls
    private var buttons: [Button] = []
    private var pickerDir = FileManager.default.homeDirectoryForCurrentUser
    private var pickerEntries: [PickerEntry] = []
    private var pickerScroll = 0
    private let pickerRows = 6
    // mkv is remuxed to an MP4 next to it on open (see Remuxer)
    private let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "mkv"]

    // The Sites page. Lives as long as the panel, so its place in a site
    // survives playback
    private lazy var siteView: SiteView = {
        let view = SiteView()
        view.onChange = { [weak self] in
            guard let self, self.mode == .sites else { return }
            self.buildSiteButtons()
            self.redrawSoon()
        }
        view.onOpenVideo = { [weak self] site, video in
            // The page stays up until the video is ready (or turns out unplayable)
            self?.showOSD("Opening…", duration: 2)
            self?.onOpenSiteVideo?(site, video)
        }
        view.onWeb = { [weak self] in self?.onOpenWeb?() }
        view.onFiles = { [weak self] in
            self?.siteView.disappear()
            self?.openPicker()
        }
        view.onClose = { [weak self] in self?.closeList() }
        return view
    }()

    // Thumbnails and metadata of video files for the list
    private let metaCache = VideoMetaCache()

    // Labels to the left of the "Format" submenu rows
    private var formatLabels: [(text: () -> String, rect: CGRect)] = []

    // Last opened file — highlighted in the list
    private var currentFile: URL?
    // Per-folder scroll position, to come back to the same spot
    private var scrollMemory: [String: Int] = [:]

    // Directory reading runs in the background: on external/network volumes
    // it can block (disk spin-up, macOS access prompt)
    private var loading = false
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

    private var lastActivity = CACurrentMediaTime()
    private var lastRedraw = 0.0
    // Motion accumulator for waking the panel: filters out mouse jitter
    private var wakeAccum = 0.0
    private var lastWakeMove = 0.0
    private var lastButtonHeld = 0.0
    private var savedMousePos: CGPoint?
    private var lastHovered: Int = -1

    // Timeline knob dragging: while LMB is held, the cursor position sets
    // the target fraction; the seek itself runs on release
    private var scrubbing = false
    private var scrubFraction = 0.0

    // The slider being dragged
    private var sliding: Slider?

    // Popup indicator (e.g. volume): shown even without the panel
    private var osdText: String?
    private var osdUntil = 0.0
    private var osdDirty = false
    private var osdShown = false

    // Long-running status (MKV remux progress): shown whenever no transient
    // plate is up, so a passing notice can't wipe it
    private var stickyText: String?
    private var transientActive: Bool { osdUntil > CACurrentMediaTime() }
    private var osdActive: Bool { transientActive || stickyText != nil || (paused && !active) }

    // The lowest plate of all: the video stands still
    private var paused = false
    func showPause() {
        guard !paused else { return }
        paused = true
        osdDirty = true
    }
    func clearPause() {
        guard paused else { return }
        paused = false
        osdDirty = true
    }

    // What the shader should show: the panel and/or the OSD plate
    var displayVisible: Bool { active || osdActive }

    // Remove the plate immediately (entering camera mode — image without UI)
    func clearOSD() {
        osdUntil = 0
        osdText = nil
        osdDirty = true
        redrawSoon()
    }

    func setStickyOSD(_ text: String?) {
        stickyText = text
        osdDirty = true
        redrawSoon()
    }

    func showOSD(_ text: String, duration: Double = 1.5) {
        osdText = text
        osdUntil = CACurrentMediaTime() + duration
        osdDirty = true
        redrawSoon()
    }

    init(device: MTLDevice) {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: Self.texW, height: Self.texH, mipmapped: false)
        desc.usage = [.shaderRead]
        texture = device.makeTexture(descriptor: desc)!
        metaCache.onUpdate = { [weak self] in self?.redrawSoon() }
        buildControlButtons()
    }

    // MARK: - Buttons: controls mode

    private func buildControlButtons() {
        let colW = 232.0, rowH = 76.0, gap = 16.0
        let x0 = 24.0
        func rect(_ col: Int, _ row: Int, span: Int = 1) -> CGRect {
            // row 0 — top button row; rows are pinned to the panel bottom,
            // with the volume and the timeline above them (CG y grows upward)
            let y = 20.0 + Double(2 - row) * (rowH + gap)
            return CGRect(
                x: x0 + Double(col) * (colW + gap), y: y,
                width: colW * Double(span) + gap * Double(span - 1), height: rowH)
        }

        buttons = [
            Button(rect: CGRect(x: x0, y: 372, width: Double(Self.texW) - 2 * x0, height: 64),
                   label: { "" }, action: .timeline),
            Button(rect: CGRect(x: x0, y: 302, width: Double(Self.texW) - 2 * x0, height: 56),
                   label: { "Volume" }, action: .slider(.volume)),
            Button(rect: rect(0, 0), label: { "−30 s" }, action: .ui(.seekBack30)),
            Button(rect: rect(1, 0), label: { "−15 s" }, action: .ui(.seekBack)),
            Button(rect: rect(2, 0), label: { "+15 s" }, action: .ui(.seekFwd)),
            Button(rect: rect(3, 0), label: { "+30 s" }, action: .ui(.seekFwd30)),
            Button(rect: rect(0, 1), label: { [weak self] in
                (self?.renderer?.playing?.isPaused ?? true) ? "▶ Play" : "❚❚ Pause"
            }, action: .ui(.playPause)),
            Button(rect: rect(1, 1), label: { "Recenter" }, action: .ui(.recenter)),
            Button(rect: rect(2, 1, span: 2), label: { [weak self] in
                guard let cfg = self?.renderer?.config else { return "Format…" }
                return "Format: \(cfg.projection.shortLabel) · \(cfg.stereo.shortLabel)"
            }, action: .showFormat),
            Button(rect: rect(0, 2), label: { [weak self] in
                self?.renderer?.web == nil ? "⏹ Stop" : "‹ Web page"
            }, action: .stopVideo),
            Button(rect: rect(1, 2), label: { [weak self] in self?.screenTitle ?? "" }, action: .showScreen),
            Button(rect: rect(2, 2), label: { "Place…" }, action: .showPlace),
            Button(rect: rect(3, 2), label: { [weak self] in
                String(format: "%g×", self?.renderer?.playbackRate ?? 1)
            }, action: .cycleSpeed),
        ]
    }

    // MARK: - Settings: "Screen…" and "Place…"

    // Open over a web page, which gets the mouse back afterwards
    private var settingsOverPage = false

    // The web page, while the mouse is for it
    var pageWithMouse: WebBrowser? {
        guard let web = renderer?.web, web.hasPointer, !settingsOverPage else { return nil }
        return web
    }

    // `--panel <page> <file>` (automated checks): a page of the panel, and its
    // picture in a file
    func showForCheck(_ page: String, to file: URL) {
        switch page {
        case "screen": mode = .screen; buildScreenButtons()
        case "place": mode = .place; buildPlaceButtons()
        case "desktop": mode = .desktop; buildDesktopButtons()
        case "format": mode = .format; buildFormatButtons()
        default: mode = .controls; buildControlButtons()
        }
        show()
        lastActivity = CACurrentMediaTime() + 60
        guard let image = drawContext?.makeImage() else { return }
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: file)
    }

    // The gear above a web page
    func openSettings() {
        settingsOverPage = true
        mode = .screen
        buildScreenButtons()
        show()
    }

    private func closeSettings() {
        if settingsOverPage {
            hide()
        } else if renderer?.desktop != nil {
            showDesktopPage()
        } else if renderer?.playing != nil {
            showControls()
        } else {
            openBrowser()
        }
    }

    // A photograph arrived, or a bit more of it
    func roomChanged() {
        guard mode == .place else { return }
        buildPlaceButtons()
        redrawSoon()
    }

    private func rowOfSettings(_ i: Int, of count: Int) -> CGRect {
        let pitch = min(68, 346 / Double(count))
        return CGRect(x: 24, y: Double(Self.texH) - 80 - Double(i + 1) * pitch + 10, width: Double(Self.texW) - 48, height: pitch - 10)
    }

    // A film has a screen; a 180°/360° video is all around
    private var screenTitle: String { renderer?.showsScreen ?? true ? "Screen…" : "Zoom…" }

    private func buildScreenButtons() {
        let flat = renderer?.showsScreen ?? true
        let sliders: [(String, Slider)] = flat
            ? [("Size", .size), ("Distance", .distance), ("Up / down", .height), ("Left / right", .side)]
            : [("Zoom", .zoom)] + (renderer?.config.stereo == .mono ? [] : [("3D distance", .depth)])
        // A page itself is not sharpened, only its videos
        let picture: [(String, Slider)] = (renderer?.web?.hasPointer == true ? [] : [("Sharpness", .sharpness)]) + [("Brightness", .brightness)]
        let rows = sliders + picture
        buttons = rows.enumerated().map { i, row in
            Button(rect: rowOfSettings(i, of: rows.count), label: { row.0 }, action: .slider(row.1))
        }
        var row: [(() -> String, ButtonAction)] = [({ "Reset" }, .screenReset), ({ "Place…" }, .showPlace), ({ "Done" }, .settingsDone)]
        if flat {
            // Does the screen stay in place when you lean?
            row.insert(({ [weak self] in self?.renderer?.tracker.leaning ?? true ? "Leaning: on" : "Leaning: off" }, .toggleLeaning), at: 1)
        }
        let w = (976.0 - 17 * Double(row.count - 1)) / Double(row.count)
        for (i, button) in row.enumerated() {
            buttons.append(Button(rect: CGRect(x: 24 + Double(i) * (w + 17), y: 14, width: w, height: 60),
                                  label: button.0, action: button.1))
        }
    }

    // MARK: The Mac's screens

    // They are up: the mouse and the keyboard are the Mac's until the panel comes
    func desktopOpened() {
        hide()
        siteView.disappear()
        metaCache.cancelPending()
        mode = .desktop
        buildDesktopButtons()
    }

    func desktopClosed() { openBrowser() }

    private func showDesktopPage() {
        mode = .desktop
        buildDesktopButtons()
        redrawSoon()
    }

    // The button on the headset, or ⌃⌥V
    func togglePanel() {
        guard hmdWorn, renderer?.passthrough?.active != true, pageWithMouse == nil else { return }
        if active {
            guard renderer?.desktop != nil || renderer?.playing != nil else { return }
            hide()
        } else {
            if renderer?.desktop != nil { showDesktopPage() } else if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
            show()
            print("[player] panel called up")
        }
    }

    private func buildDesktopButtons() {
        let rows: [(String, Slider)] = [("Size", .deskSize), ("Distance", .deskDistance), ("Up / down", .deskHeight),
                                        ("Curve", .deskBend), ("Brightness", .brightness)]
        buttons = rows.enumerated().map { i, row in
            Button(rect: rowOfSettings(i, of: rows.count), label: { row.0 }, action: .slider(row.1))
        }
        let row: [(String, ButtonAction)] = [
            ("Recenter", .ui(.recenter)), ("Reset", .screenReset), ("Place…", .showPlace),
            (DesktopSound.toHeadset ? "Sound: headset" : "Sound: Mac", .deskSound), ("Close", .closeDesktop)]
        let widths = [180.0, 130, 150, 290, 162]
        var x = 24.0
        for (button, w) in zip(row, widths) {
            buttons.append(Button(rect: CGRect(x: x, y: 14, width: w, height: 60), label: { button.0 }, action: button.1))
            x += w + 16
        }
    }

    private func buildPlaceButtons() {
        guard let room = renderer?.room else { return }
        let w = 184.0, h = 58.0 // three rows of five
        buttons = Place.all.enumerated().map { i, place in
            let fetching = room.fetching.flatMap { $0.place == place ? $0.progress : nil }
            let mark = fetching.map { " \(Int($0 * 100))%" } ?? (room.isHere(place) ? "" : " ↓")
            return Button(rect: CGRect(x: 24 + Double(i % 5) * (w + 14), y: Double(Self.texH) - 76 - h - Double(i / 5) * (h + 8),
                                       width: w, height: h),
                          label: { place.name + mark }, action: .choosePlace(place), highlighted: place == room.wanted)
        }
        buttons.append(Button(rect: CGRect(x: 24, y: 176, width: Double(Self.texW) - 48, height: 58),
                              label: { "Room light" }, action: .slider(.light)))
        formatLabels = [({ "Clock" }, CGRect(x: 24, y: 96, width: 150, height: 62))]
        for (i, clock) in ClockPlace.allCases.enumerated() {
            buttons.append(Button(rect: CGRect(x: 180 + Double(i) * 277, y: 96, width: 266, height: 62),
                                  label: { clock.label }, action: .setClock(clock), highlighted: room.clock == clock))
        }
        let last = (renderer?.desktop == nil ? [(screenTitle, ButtonAction.showScreen)] : []) + [("Done", .settingsDone)]
        for (i, button) in last.enumerated() {
            buttons.append(Button(rect: CGRect(x: 24 + Double(i) * 496, y: 14, width: last.count == 1 ? 976 : 480, height: 60),
                                  label: { button.0 }, action: button.1))
        }
    }

    // MARK: Sliders

    // The part of the row left of the track, and right of it
    private static let sliderLabel = 230.0, sliderValue = 130.0

    private func sliderTrack(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX + Self.sliderLabel, y: rect.midY - 6,
               width: rect.width - Self.sliderLabel - Self.sliderValue, height: 12)
    }

    // Where its knob is (0…1), and what it reads
    private func reading(_ slider: Slider) -> (Double, String) {
        guard let r = renderer else { return (0, "") }
        func part(_ value: Float, _ low: Float, _ high: Float) -> Double {
            Double(max(0, min(1, (value - low) / (high - low))))
        }
        switch slider {
        case .volume: return (Double(r.volume), "\(Int((r.volume * 100).rounded()))%")
        case .size:
            let size = r.web?.hasPointer == true ? r.pageWidthDeg : r.screenWidthDeg
            return (part(size, 20, 130), "\(Int(size))°")
        case .distance:
            // Even steps in proportion: 1 to 15 m
            return (Double(log(r.screenDistance) / log(ScreenGeometry.farthest)), String(format: "%.1f m", r.screenDistance))
        case .height: return (part(r.screenPitch, -0.7, 1.4), "\(Int((r.screenPitch * 180 / .pi).rounded()))°")
        case .side: return (part(-r.screenYaw, -1.6, 1.6), "\(Int((-r.screenYaw * 180 / .pi).rounded()))°")
        case .zoom:
            // Even steps in proportion
            let range = SphereView.range(whole: r.config.projection.isWhole)
            return (part(log(r.zoom), log(range.lowerBound), log(range.upperBound)), "\(Int((r.zoom * 100).rounded()))%")
        case .depth:
            let steps = SphereView.steps(r.config.depth), range = SphereView.depthSteps
            return (part(Float(steps), Float(range.lowerBound), Float(range.upperBound)), steps == 0 ? "0" : String(format: "%+d", steps))
        case .sharpness: return (Double(r.sharpness), "\(Int((r.sharpness * 100).rounded()))%")
        case .brightness: return (part(HeadsetBrightness.value, 0.1, 1), "\(Int((HeadsetBrightness.value * 100).rounded()))%")
        case .light: return (part(r.room.brightness, 0, 2), "\(Int((r.room.brightness * 100).rounded()))%")
        case .deskSize: return (part(r.deskDegrees, 40, 200), "\(Int(r.deskDegrees))°")
        case .deskDistance: return (Double(log(r.deskDistance) / log(6)), String(format: "%.1f m", r.deskDistance))
        case .deskHeight: return (part(r.deskPitch, -0.6, 0.6), "\(Int((r.deskPitch * 180 / .pi).rounded()))°")
        case .deskBend: return (Double(r.deskBend), r.deskBend == 0 ? "flat" : "\(Int((r.deskBend * 100).rounded()))%")
        }
    }

    private func slide(_ slider: Slider) {
        guard let r = renderer, let row = buttons.first(where: {
            if case .slider(let own) = $0.action { return own == slider }
            return false
        }) else { return }
        let track = sliderTrack(row.rect)
        let part = Float(max(0, min(1, (cursorU * Double(Self.texW) - track.minX) / track.width)))
        switch slider {
        case .volume: r.setVolume((part * 50).rounded() / 50)
        case .size:
            let size = (20 + part * 110).rounded()
            if r.web?.hasPointer == true { r.changePageSize(by: size - r.pageWidthDeg) } else { r.screenWidthDeg = size }
        case .distance: r.screenDistance = powf(ScreenGeometry.farthest, part)
        case .height: r.screenPitch = -0.7 + part * 2.1
        case .side:
            let side = -1.6 + part * 3.2
            r.screenYaw = abs(side) < 0.04 ? 0 : -side // catches on the middle
        case .zoom:
            let range = SphereView.range(whole: r.config.projection.isWhole)
            r.zoom = range.lowerBound * powf(range.upperBound / range.lowerBound, part)
        case .depth:
            let range = SphereView.depthSteps
            r.config.depth = SphereView.depth(steps: range.lowerBound + Int((part * Float(range.count - 1)).rounded()))
        case .sharpness: r.sharpness = (part * 20).rounded() / 20
        case .brightness:
            let value = 0.1 + part * 0.9
            if abs(value - HeadsetBrightness.value) >= 0.05 { _ = HeadsetBrightness.change(by: value - HeadsetBrightness.value) }
        case .light: r.room.brightness = part * 2
        case .deskSize: r.deskDegrees = (40 + part * 160).rounded()
        case .deskDistance: r.deskDistance = powf(6, part)
        case .deskHeight: r.deskPitch = -0.6 + part * 1.2
        case .deskBend: r.deskBend = (part * 20).rounded() / 20
        }
    }

    private func drawSlider(_ ctx: CGContext, _ button: Button, _ slider: Slider, hovered: Bool) {
        let rect = button.rect, track = sliderTrack(rect)
        let (part, text) = reading(slider)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 14, cornerHeight: 14, transform: nil))
        ctx.setFillColor(hovered ? CGColor(red: 0.18, green: 0.20, blue: 0.29, alpha: 0.95)
                                 : CGColor(red: 0.13, green: 0.14, blue: 0.18, alpha: 0.95))
        ctx.fillPath()
        drawText(button.label(), in: CGRect(x: rect.minX, y: rect.minY, width: Self.sliderLabel, height: rect.height),
                 size: 26, color: .white, centered: false)
        ctx.addPath(CGPath(roundedRect: track, cornerWidth: 6, cornerHeight: 6, transform: nil))
        ctx.setFillColor(CGColor(red: 0.30, green: 0.32, blue: 0.38, alpha: 1))
        ctx.fillPath()
        let x = track.minX + track.width * max(0, min(1, part))
        if x > track.minX + 12 {
            ctx.addPath(CGPath(roundedRect: CGRect(x: track.minX, y: track.minY, width: x - track.minX, height: track.height),
                               cornerWidth: 6, cornerHeight: 6, transform: nil))
            ctx.setFillColor(CGColor(red: 0.36, green: 0.42, blue: 0.95, alpha: 1))
            ctx.fillPath()
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: x - 14, y: track.midY - 14, width: 28, height: 28))
        drawText(text, in: CGRect(x: rect.maxX - Self.sliderValue, y: rect.minY, width: Self.sliderValue, height: rect.height),
                 size: 26, color: NSColor(white: 0.9, alpha: 1))
    }

    // MARK: - Buttons: "Format" submenu

    private static let speeds: [Float] = [0.5, 1.0, 1.25, 1.5, 2.0]

    private func buildFormatButtons() {
        buttons.removeAll()
        formatLabels.removeAll()
        let x0 = 24.0, labelW = 230.0, rowH = 64.0, gap = 16.0
        let optX = x0 + labelW + 16.0
        let optW = Double(Self.texW) - 24.0 - optX

        func rowRect(_ i: Int) -> Double { // CG y of the bottom edge of row i (from the top)
            Double(Self.texH) - 80.0 - Double(i) * (rowH + gap) - rowH
        }
        func addRow(_ i: Int, label: @escaping () -> String,
                    options: [(String, ButtonAction, Bool)]) {
            let y = rowRect(i)
            formatLabels.append((label, CGRect(x: x0, y: y, width: labelW, height: rowH)))
            let g = 12.0
            let w = (optW - Double(options.count - 1) * g) / Double(options.count)
            for (j, opt) in options.enumerated() {
                buttons.append(Button(
                    rect: CGRect(x: optX + Double(j) * (w + g), y: y, width: w, height: rowH),
                    label: { opt.0 }, action: opt.1, highlighted: opt.2))
            }
        }

        let cfg = renderer?.config
        addRow(0, label: { "Projection" }, options: Projection.allCases.map {
            ($0.shortLabel, .setProjection($0), cfg?.projection == $0)
        })
        addRow(1, label: { "Stereo" }, options: StereoLayout.allCases.map {
            ($0.shortLabel, .setStereo($0), cfg?.stereo == $0)
        })
        addRow(2, label: { "Speed" }, options: Self.speeds.map {
            (String(format: "%g×", $0), .setSpeed($0), renderer?.playbackRate == $0)
        })
        addRow(3, label: { [weak self] in
            guard let r = self?.renderer else { return "" }
            return r.config.projection == .flat
                ? "Screen \(Int(r.screenWidthDeg))°"
                : "Fisheye \(Int(r.config.fisheyeFovDeg))°"
        }, options: [
            ("−", .fovDown, false),
            ("+", .fovUp, false),
            (cfg?.flipV ?? 1 < 0 ? "Flip: on" : "Flip: off", .toggleFlip, cfg?.flipV ?? 1 < 0),
        ])

        buttons.append(Button(
            rect: CGRect(x: Double(Self.texW) / 2 - 308, y: 14, width: 300, height: 56),
            label: { "Reset picture" }, action: .formatReset))
        buttons.append(Button(
            rect: CGRect(x: Double(Self.texW) / 2 + 8, y: 14, width: 300, height: 56),
            label: { "Done" }, action: .formatDone))
    }

    // MARK: - Buttons: file picker mode

    // What is playing now (picked here or opened from outside). Only a local
    // file moves the list's highlight and start folder
    func setCurrentSource(_ source: MediaSource) {
        if source.isLocal {
            currentFile = source.url
        }
        // Opened from outside (Finder, Dock) while a list was showing
        if mode == .picker || mode == .sites {
            showControls()
        }
    }

    private func showControls() {
        if mode == .sites {
            siteView.disappear()
        }
        mode = .controls
        buildControlButtons()
        metaCache.cancelPending()
        redrawSoon()
    }

    // "Cancel"/"Close": back to the controls, if there is a video to control
    private func closeList() {
        if renderer?.playing != nil {
            showControls()
        }
    }

    // MARK: Web browser

    // The page has the headset's view and the mouse to itself; the panel comes
    // back as the controls of a video watched in VR
    func webOpened() {
        hide()
        showControls()
    }

    func webClosed() {
        settingsOverPage = false
        openBrowser()
    }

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
        mode = .sites
        metaCache.cancelPending()
        siteView.appear()
        if let site {
            siteView.open(site)
        }
        buildSiteButtons()
        if !active {
            show()
        }
        redrawSoon()
    }

    // A site was added or removed on the monitor
    func sitesChanged() {
        if mode == .sites {
            siteView.appear()
        }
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
        guard mode == .sites, siteView.typeKey(event) else { return false }
        markActivity()
        return true
    }

    private func buildSiteButtons() {
        buttons = siteView.rects.enumerated().map { i, rect in
            Button(rect: rect, label: { "" }, action: .site(i))
        }
    }

    func openPicker(startDir: URL? = nil) {
        UserDefaults.standard.set("files", forKey: "lastBrowser")
        mode = .picker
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
        loadDir(dir!)
        if !active {
            show()
        }
        redrawSoon()
    }

    private func loadDir(_ dir: URL) {
        // Remember where we stopped in the folder we are leaving
        if !pickerEntries.isEmpty {
            scrollMemory[pickerDir.path] = pickerScroll
        }
        pickerDir = dir
        pickerScroll = 0
        pickerEntries = []
        metaCache.cancelPending() // thumbnails of the folder we left are no longer needed
        loading = true
        loadStarted = CACurrentMediaTime()
        loadToken += 1
        let token = loadToken
        buildPickerButtons()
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
            var entries: [PickerEntry] = []
            if dir.path == "/" {
                // Above the root — list of mounted drives
                entries.append(PickerEntry(
                    url: URL(fileURLWithPath: "/Volumes"), isDir: true, name: ".."))
            } else if dir.path != "/Volumes" {
                entries.append(PickerEntry(
                    url: dir.deletingLastPathComponent(), isDir: true, name: ".."))
            }

            // Resolve symlinks: /Volumes/Macintosh HD points to /
            let target = dir.resolvingSymlinksInPath()
            var contents: [URL] = []
            do {
                contents = try FileManager.default.contentsOfDirectory(
                    at: target, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
            } catch {
                denied = (error as? CocoaError)?.code == .fileReadNoPermission
                print("[player] can't read \(target.path): \(error.localizedDescription)")
            }

            var dirs: [PickerEntry] = []
            var files: [PickerEntry] = []
            for url in contents {
                // fileExists follows symlinks — important for /Volumes/Macintosh HD
                var isDirObjC: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirObjC) else {
                    continue
                }
                if isDirObjC.boolValue {
                    dirs.append(PickerEntry(url: url, isDir: true, name: url.lastPathComponent))
                } else if exts.contains(url.pathExtension.lowercased()) {
                    files.append(PickerEntry(url: url, isDir: false, name: url.lastPathComponent))
                }
            }
            // An MKV already remuxed is played through its MP4 next to it:
            // list only that one
            let paths = Set(files.map { $0.url.path })
            files.removeAll {
                Remuxer.handles($0.url) && paths.contains(Remuxer.remuxURL(for: $0.url).path)
            }
            let byName: (PickerEntry, PickerEntry) -> Bool = {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            entries += dirs.sorted(by: byName) + files.sorted(by: byName)

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let guarded, !denied { self.readable.insert(guarded) }
                guard self.loadToken == token else { return }
                self.pickerEntries = entries
                self.loading = false
                self.restoreScroll()
                self.settleAccess()
                if denied {
                    self.showOSD("macOS doesn't let VR Player read this folder. See the window on your monitor", duration: 10)
                    self.hinted = true // goes with the next folder that can be read
                    self.onAccess?(.asking)
                }
                self.buildPickerButtons()
                self.redrawSoon()
            }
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

    private func buildPickerButtons() {
        buttons.removeAll()
        let x0 = 24.0, gap = 8.0
        let w = Double(Self.texW) - 48.0
        let rowH = 54.0

        for i in 0..<pickerRows {
            let idx = pickerScroll + i
            guard idx < pickerEntries.count else { break }
            let yTop = 76.0 + Double(i) * (rowH + gap)
            let entry = pickerEntries[idx]
            let inVolumes = pickerDir.path == "/Volumes"
            let isCurrent = !entry.isDir && entry.url.path == currentFile?.path
            buttons.append(Button(
                rect: CGRect(x: x0, y: Double(Self.texH) - yTop - rowH, width: w, height: rowH),
                label: {
                    let icon = entry.isDir
                        ? (inVolumes && entry.name != ".." ? "💾 " : "📁 ")
                        : (isCurrent ? "▶ " : "🎬 ")
                    return icon + String(entry.name.prefix(48))
                },
                action: .pickerEntry(idx),
                highlighted: isCurrent))
        }

        let by = 10.0, bh = 56.0
        let bottom: [(String, ButtonAction)] = [
            ("▲", .pickerUp),
            ("▼", .pickerDown),
            ("💾 Drives", .pickerDrives),
            ("Sites", .showSites),
            ("🌐 Web", .showWeb),
            ("🖥 Mac", .showDesktop),
            renderer?.playing == nil ? ("Place…", .showPlace) : ("Cancel", .pickerCancel),
        ]
        let bw = (w - Double(bottom.count - 1) * gap) / Double(bottom.count)
        for (i, item) in bottom.enumerated() {
            buttons.append(Button(
                rect: CGRect(x: x0 + Double(i) * (bw + gap), y: by, width: bw, height: bh),
                label: { item.0 }, action: item.1))
        }
    }

    // Return to the previous position; if the open file is in this folder — to it
    private func restoreScroll() {
        let maxScroll = max(0, pickerEntries.count - pickerRows)

        if let current = currentFile,
           current.deletingLastPathComponent().path == pickerDir.path,
           let idx = pickerEntries.firstIndex(where: { $0.url.path == current.path }) {
            // Put the file in the middle of the visible area
            pickerScroll = min(maxScroll, max(0, idx - pickerRows / 2))
            return
        }

        pickerScroll = min(maxScroll, scrollMemory[pickerDir.path] ?? 0)
    }

    func scrollPicker(rows: Int) {
        if mode == .sites {
            markActivity()
            siteView.scroll(rows > 0 ? 1 : -1)
            return
        }
        guard mode == .picker else { return }
        markActivity()
        pickerScroll = max(0, min(max(0, pickerEntries.count - pickerRows), pickerScroll + rows))
        scrollMemory[pickerDir.path] = pickerScroll
        buildPickerButtons()
        redrawSoon()
    }

    // The panel is up with something to scroll
    var showsList: Bool { active && (mode == .picker || mode == .sites) }

    // MARK: - Lifecycle

    // Called every frame from the render loop
    func tick() {
        let (dx, dy) = mouseMovement()
        let moved = dx != 0 || dy != 0
        updateMouse(moved: moved)
        updateStrayCursor()
        // While the right button is held, the mouse moves the screen or tilts
        // the scene: don't move the panel cursor and don't show the panel
        let rightHeld = NSEvent.pressedMouseButtons & 0x2 != 0

        // Over the Mac's screens the panel doesn't come by itself
        if renderer?.desktop != nil, !active {
            keepMouseOnScreens()
            if osdDirty || osdShown != osdActive {
                osdDirty = false
                osdShown = osdActive
                redraw()
            }
            return
        }

        // A web page takes the mouse instead of the panel
        if let web = pageWithMouse {
            hide()
            if NSApp.isActive, moved, !rightHeld { web.moveCursor(dx: Double(dx), dy: Double(dy)) }
            if osdDirty || osdShown != osdActive {
                osdDirty = false
                osdShown = osdActive
                redraw()
            }
            return
        }

        // Any mouse button: while pressed and for half a second after,
        // movement doesn't wake the panel — a click always nudges the mouse
        if NSEvent.pressedMouseButtons != 0 {
            lastButtonHeld = CACurrentMediaTime()
        }

        if moved && hasInput {
            lastActivity = CACurrentMediaTime()
            if active && !rightHeld {
                cursorU = min(1 + Self.marginU, max(-Self.marginU, cursorU + Double(dx) / 900.0))
                cursorV = min(1 + Self.marginV, max(-Self.marginV, cursorV + Double(dy) / 450.0))
            } else if !active && !rightHeld && hmdWorn
                        && renderer?.passthrough?.active != true {
                // In camera mode there is no UI at all: the panel doesn't
                // appear and the mouse isn't captured — you can just look
                // around. A micro-shift from pressing/releasing a button
                // doesn't wake the panel: movement near a press is ignored
                // entirely; otherwise require a noticeable accumulated path
                // without long pauses
                let now = CACurrentMediaTime()
                if now - lastButtonHeld < 0.5 {
                    wakeAccum = 0
                } else {
                    if now - lastWakeMove > 0.3 {
                        wakeAccum = 0
                    }
                    lastWakeMove = now
                    wakeAccum += Double(abs(dx) + abs(dy))
                    if wakeAccum > 15 {
                        show()
                    }
                }
            }
        }

        // Reading takes long: macOS is asking on the monitor. That takes the focus
        // from the app, so this comes before everything that depends on it
        if loading && access != .asking && CACurrentMediaTime() - loadStarted > 2 {
            access = .asking
            hinted = true
            print("[player] reading a folder takes long: macOS is probably asking for access")
            // Stays until it is answered
            showOSD("macOS asks about your videos. Take the headset off and click Allow", duration: 3600)
            onAccess?(.asking)
        }

        // Without an open video the hidden panel means an empty gray scene:
        // whoever puts on the headset won't guess to move the mouse, so keep
        // the file list on screen ourselves
        if !active && hmdWorn && NSApp.isActive && renderer?.video == nil && renderer?.web == nil
            && renderer?.desktop == nil && renderer?.passthrough?.active != true {
            if mode != .picker && mode != .sites {
                openBrowser()
            } else {
                show()
            }
        }

        guard active else {
            // Panel hidden, but the OSD plate may have updated — redraw the texture
            if osdDirty || osdShown != osdActive {
                osdDirty = false
                osdShown = osdActive
                redraw()
            }
            return
        }

        // Another app is in front (and not just still giving way)
        if !hasInput, CACurrentMediaTime() - shownAt > 1 {
            hide()
            return
        }

        if let sliding {
            if moved { slide(sliding) }
            lastActivity = CACurrentMediaTime()
        }

        // While RMB is held, the file picker is open or the timeline is being
        // dragged — auto-hide doesn't tick
        if rightHeld || mode == .picker || mode == .sites || mode == .screen || mode == .place || mode == .desktop || scrubbing {
            lastActivity = CACurrentMediaTime()
            if rightHeld {
                return
            }
        }

        if CACurrentMediaTime() - lastActivity > 3.0 {
            hide()
            return
        }

        // Redraw: hover change or progress tick; more often over the timeline
        // so the time plate follows the cursor
        let hovered = hitIndex()
        var maxAge = 0.5
        if sliding != nil {
            maxAge = 1.0 / 30
        } else if scrubbing {
            scrubFraction = timelineFraction()
            maxAge = 1.0 / 30
        } else if hovered >= 0, case .timeline = buttons[hovered].action {
            maxAge = 1.0 / 30
        }
        if hovered != lastHovered || CACurrentMediaTime() - lastRedraw > maxAge {
            redraw()
        }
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
        cursorU = 0.5
        cursorV = 0.5
        renderer?.anchorPanel() // pin the panel in front of the current gaze
        redraw()
    }

    func hide() {
        guard active else { return }
        active = false
        sliding = nil
        settingsOverPage = false
        osdDirty = true
        // The submenus don't survive hiding the panel
        if mode == .format || mode == .screen || mode == .place {
            mode = .controls
            buildControlButtons()
        }
        if renderer?.desktop != nil { updateMouse(moved: false) } // gives it back at once
    }

    // The wheel nudges the mouse too: that must not bring up the panel
    func markWheel() {
        lastButtonHeld = CACurrentMediaTime()
        lastActivity = lastButtonHeld
    }

    private func cursorCGPoint() -> CGPoint {
        // The cursor is stored with v down; CG texture coordinates have y up
        CGPoint(x: cursorU * Double(Self.texW), y: (1 - cursorV) * Double(Self.texH))
    }

    private func hitIndex() -> Int {
        let p = cursorCGPoint()
        return buttons.firstIndex { $0.rect.contains(p) } ?? -1
    }

    // Click on the panel; returns an action for the player if its button was hit
    func click() -> UIAction? {
        lastActivity = CACurrentMediaTime()
        let idx = hitIndex()
        guard idx >= 0 else {
            // Click outside buttons (or on the margin around the panel) hides
            // the panel. Without an open video keep the file list: behind it
            // is an empty scene
            if renderer?.desktop != nil {
                hide()
            } else if mode == .screen || mode == .place {
                closeSettings()
            } else if renderer?.playing != nil || (mode != .picker && mode != .sites) {
                hide()
            }
            return nil
        }

        switch buttons[idx].action {
        case .ui(let action):
            return action
        case .pickerEntry(let i):
            let entry = pickerEntries[i]
            if entry.isDir {
                loadDir(entry.url)
            } else {
                UserDefaults.standard.set(
                    entry.url.deletingLastPathComponent().path, forKey: "lastDir")
                UserDefaults.standard.set(entry.url.path, forKey: "lastFile")
                currentFile = entry.url
                scrollMemory[pickerDir.path] = pickerScroll
                mode = .controls
                buildControlButtons()
                // Don't compete with the decoder of the video being opened
                metaCache.cancelPending()
                onOpenFile?(entry.url)
            }
            redrawSoon()
        case .pickerUp:
            scrollPicker(rows: -pickerRows)
        case .pickerDown:
            scrollPicker(rows: pickerRows)
        case .pickerDrives:
            loadDir(URL(fileURLWithPath: "/Volumes"))
            redrawSoon()
        case .pickerCancel:
            closeList()
        case .showSites:
            openSites()
        case .showWeb:
            onOpenWeb?()
        case .showDesktop:
            onOpenDesktop?()
        case .closeDesktop:
            onCloseDesktop?()
        case .deskSound:
            DesktopSound.toHeadset.toggle()
            print("[desktop] sound: \(DesktopSound.toHeadset ? "headset" : "as the Mac is set")")
            showDesktopPage()
        case .site(let i):
            siteView.click(i)
            redrawSoon()
        case .stopVideo:
            renderer?.stopVideo() // opens the file list itself
        case .showFormat:
            mode = .format
            buildFormatButtons()
            redrawSoon()
        case .formatDone:
            mode = .controls
            buildControlButtons()
            redrawSoon()
        case .formatReset:
            renderer?.resetPicture()
            buildFormatButtons()
            redrawSoon()
        case .setProjection(let p):
            renderer?.config.projection = p
            print("[player] projection: \(p.label)")
            buildFormatButtons()
            redrawSoon()
        case .setStereo(let s):
            renderer?.config.stereo = s
            print("[player] stereo: \(s.label)")
            buildFormatButtons()
            redrawSoon()
        case .setSpeed(let v):
            renderer?.setPlaybackRate(v)
            buildFormatButtons()
            redrawSoon()
        case .toggleFlip:
            renderer?.config.flipV *= -1
            print("[player] vertical flip: \((renderer?.config.flipV ?? 1) < 0 ? "on" : "off")")
            buildFormatButtons()
            redrawSoon()
        case .fovDown:
            adjustSize(by: -5)
        case .fovUp:
            adjustSize(by: 5)
        case .cycleSpeed:
            let cur = renderer?.playbackRate ?? 1
            let idx = Self.speeds.firstIndex(of: cur) ?? 1
            renderer?.setPlaybackRate(Self.speeds[(idx + 1) % Self.speeds.count])
            redrawSoon()
        case .slider(let slider):
            sliding = slider
            slide(slider)
            redrawSoon()
        case .showScreen:
            mode = .screen
            buildScreenButtons()
            redrawSoon()
        case .showPlace:
            mode = .place
            buildPlaceButtons()
            redrawSoon()
        case .settingsDone:
            closeSettings()
        case .screenReset:
            renderer?.resetScreen()
            if renderer?.desktop != nil { renderer?.recenter() }
            redrawSoon()
        case .toggleLeaning:
            renderer?.tracker.leaning.toggle()
            print("[head] leaning: \(renderer?.tracker.leaning ?? true ? "on" : "off")")
            redrawSoon()
        case .choosePlace(let place):
            renderer?.room.choose(place)
        case .setClock(let clock):
            renderer?.room.clock = clock
            buildPlaceButtons()
            redrawSoon()
        case .timeline:
            guard durationSeconds() != nil else { return nil }
            scrubbing = true
            scrubFraction = timelineFraction()
            redrawSoon()
        }
        return nil
    }

    // Format submenu −/+: the screen size on the flat screen, the lens FOV otherwise
    private func adjustSize(by delta: Float) {
        guard let r = renderer else { return }
        if r.config.projection == .flat {
            r.changeScreenSize(by: delta)
        } else {
            r.config.fisheyeFovDeg += delta
        }
        redrawSoon()
    }

    // LMB release: finish timeline dragging
    func mouseUp() -> UIAction? {
        if let sliding {
            self.sliding = nil
            let (_, text) = reading(sliding)
            print("[player] \(sliding): \(text)")
            markActivity()
            redrawSoon()
            return nil
        }
        guard scrubbing else { return nil }
        scrubbing = false
        markActivity()
        redrawSoon()
        return .seekFraction(scrubFraction)
    }

    func markActivity() {
        lastActivity = CACurrentMediaTime()
    }

    func redrawSoon() {
        lastRedraw = 0
    }

    // MARK: - Drawing

    private func durationSeconds() -> Double? { renderer?.playing?.length }

    // Fraction of the duration under the cursor (along the timeline track)
    private func timelineFraction() -> Double {
        guard let b = buttons.first(where: { if case .timeline = $0.action { return true }
                                             return false }) else { return 0 }
        let track = trackRect(in: b.rect)
        let x = cursorU * Double(Self.texW)
        return max(0, min(1, (x - track.minX) / track.width))
    }

    private func trackRect(in rect: CGRect) -> CGRect {
        CGRect(x: rect.minX + 18, y: rect.minY + 12, width: rect.width - 36, height: 12)
    }

    private func timeString(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite else { return "--:--" }
        let s = Int(seconds.rounded())
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }

    // The panel is redrawn on the render thread's time budget (up to 30 times
    // a second over the timeline): the 2 MB bitmap and its graphics context
    // are created once
    private lazy var drawContext: CGContext? = CGContext(
        data: nil, width: Self.texW, height: Self.texH,
        bitsPerComponent: 8, bytesPerRow: Self.texW * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue)
    private lazy var drawGraphicsContext: NSGraphicsContext? =
        drawContext.map { NSGraphicsContext(cgContext: $0, flipped: false) }

    private func redraw() {
        lastRedraw = CACurrentMediaTime()
        lastHovered = hitIndex()

        guard let ctx = drawContext, let graphicsContext = drawGraphicsContext else { return }

        ctx.clear(CGRect(x: 0, y: 0, width: Self.texW, height: Self.texH))

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext

        // Panel hidden: draw only the OSD plate on a transparent background
        if !active {
            drawOSDIfNeeded(ctx)
            NSGraphicsContext.restoreGraphicsState()
            upload(ctx)
            return
        }

        let bgRect = CGRect(x: 4, y: 4, width: Self.texW - 8, height: Self.texH - 8)
        ctx.addPath(CGPath(roundedRect: bgRect, cornerWidth: 28, cornerHeight: 28, transform: nil))
        ctx.setFillColor(CGColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 0.85))
        ctx.fillPath()

        if mode == .sites {
            siteView.draw(ctx, hovered: lastHovered)
        }

        for (i, b) in buttons.enumerated() where mode != .sites {
            let hovered = i == lastHovered
            if case .timeline = b.action {
                drawTimeline(ctx, rect: b.rect, showPreview: hovered || scrubbing)
                continue
            }
            if case .slider(let slider) = b.action {
                drawSlider(ctx, b, slider, hovered: hovered || sliding == slider)
                continue
            }
            ctx.addPath(CGPath(roundedRect: b.rect, cornerWidth: 14, cornerHeight: 14, transform: nil))
            if hovered {
                ctx.setFillColor(CGColor(red: 0.36, green: 0.42, blue: 0.95, alpha: 0.95))
            } else if b.highlighted {
                ctx.setFillColor(CGColor(red: 0.24, green: 0.33, blue: 0.52, alpha: 0.95))
            } else {
                ctx.setFillColor(CGColor(red: 0.20, green: 0.22, blue: 0.27, alpha: 0.95))
            }
            ctx.fillPath()
            if case .pickerEntry(let idx) = b.action, !pickerEntries[idx].isDir {
                drawVideoRow(ctx, rect: b.rect, entry: pickerEntries[idx])
                continue
            }
            let fontSize: CGFloat
            switch mode {
            case .picker, .place: fontSize = 26
            case .format, .screen, .desktop: fontSize = 28
            default: fontSize = 32
            }
            drawText(b.label(), in: b.rect, size: fontSize, color: .white,
                     centered: mode != .picker || !isEntryButton(b))
        }

        // "Format" submenu row labels
        if mode == .format || mode == .place {
            for label in formatLabels {
                drawText(label.text(), in: label.rect, size: 28,
                         color: NSColor(white: 0.8, alpha: 1), centered: false)
            }
        }

        // Header at the top
        let topRect = CGRect(x: 24, y: Double(Self.texH) - 68, width: Double(Self.texW) - 48, height: 48)
        switch mode {
        case .controls:
            if let playing = renderer?.playing {
                let progress = "\(timeString(playing.position))  /  \(timeString(playing.length))"
                drawText(progress, in: topRect, size: 36, color: NSColor(white: 0.92, alpha: 1))
            } else {
                drawText("No file open", in: topRect, size: 30, color: NSColor(white: 0.7, alpha: 1))
            }
        case .picker:
            let path = pickerDir.path
            let shown = path.count > 52 ? "…" + path.suffix(51) : path
            drawText(loading ? "Reading… " + shown : shown,
                     in: topRect, size: 26, color: NSColor(white: 0.75, alpha: 1))
        case .sites:
            break // draws its own header
        case .format:
            drawText("Playback format", in: topRect, size: 30,
                     color: NSColor(white: 0.92, alpha: 1))
        case .screen:
            drawText(renderer?.showsScreen ?? true ? "Screen" : "Video around you", in: topRect, size: 30,
                     color: NSColor(white: 0.92, alpha: 1))
        case .desktop:
            drawText("Your Mac", in: topRect, size: 30, color: NSColor(white: 0.92, alpha: 1))
        case .place:
            drawText("Where you watch", in: topRect, size: 30, color: NSColor(white: 0.92, alpha: 1))
        }

        drawOSDIfNeeded(ctx)

        NSGraphicsContext.restoreGraphicsState()
        upload(ctx)
    }

    private func drawTimeline(_ ctx: CGContext, rect: CGRect, showPreview: Bool) {
        let track = trackRect(in: rect)
        ctx.addPath(CGPath(roundedRect: track, cornerWidth: 6, cornerHeight: 6, transform: nil))
        ctx.setFillColor(CGColor(red: 0.30, green: 0.32, blue: 0.38, alpha: 0.95))
        ctx.fillPath()

        guard let playing = renderer?.playing, let dur = playing.length else { return }
        let current = playing.position
        let played = scrubbing
            ? scrubFraction
            : max(0, min(1, (current.isFinite ? current : 0) / dur))

        if played > 0 {
            let fill = CGRect(x: track.minX, y: track.minY,
                              width: track.width * played, height: track.height)
            ctx.addPath(CGPath(roundedRect: fill, cornerWidth: 6, cornerHeight: 6, transform: nil))
            ctx.setFillColor(CGColor(red: 0.36, green: 0.42, blue: 0.95, alpha: 1))
            ctx.fillPath()
        }

        let knobX = track.minX + track.width * played
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: knobX - 14, y: track.midY - 14, width: 28, height: 28))

        // Time plate at the cursor position (while dragging — at the grab point)
        if showPreview {
            let f = scrubbing ? scrubFraction : timelineFraction()
            let text = timeString(dur * f)
            let plateW = 150.0, plateH = 34.0
            let cx = min(max(track.minX + track.width * f, rect.minX + plateW / 2),
                         rect.maxX - plateW / 2)
            let plate = CGRect(x: cx - plateW / 2, y: rect.maxY - plateH,
                               width: plateW, height: plateH)
            ctx.addPath(CGPath(roundedRect: plate, cornerWidth: 10, cornerHeight: 10, transform: nil))
            ctx.setFillColor(CGColor(red: 0.05, green: 0.06, blue: 0.08, alpha: 0.95))
            ctx.fillPath()
            drawText(text, in: plate, size: 24, color: .white)
        }
    }

    // Video file row in the list: thumbnail, name, duration and resolution,
    // a "where you left off" progress strip over the thumbnail
    private func drawVideoRow(_ ctx: CGContext, rect: CGRect, entry: PickerEntry) {
        metaCache.request(entry.url)
        let meta = metaCache.meta(for: entry.url)

        let thumbRect = CGRect(x: rect.minX + 5, y: rect.minY + 4,
                               width: 82, height: rect.height - 8)
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: thumbRect, cornerWidth: 6, cornerHeight: 6, transform: nil))
        ctx.clip()
        if let thumb = meta?.thumb {
            ctx.draw(thumb, in: thumbRect)
        } else {
            ctx.setFillColor(CGColor(gray: 0.12, alpha: 1))
            ctx.fill(thumbRect)
            drawText("🎬", in: thumbRect, size: 22, color: .white)
        }
        if let pos = ResumeStore.position(for: entry.url.path),
           let d = meta?.durationS, d > 0 {
            let frac = max(0, min(1, pos / d))
            ctx.setFillColor(CGColor(red: 0.36, green: 0.42, blue: 0.95, alpha: 1))
            ctx.fill(CGRect(x: thumbRect.minX, y: thumbRect.minY,
                            width: thumbRect.width * frac, height: 4))
        }
        ctx.restoreGState()

        let textX = rect.minX + 100
        let isCurrent = entry.url.path == currentFile?.path
        let name = (isCurrent ? "▶ " : "") + String(entry.name.prefix(52))
        drawText(name,
                 in: CGRect(x: textX, y: rect.midY - 2,
                            width: rect.maxX - 8 - textX, height: rect.height / 2 - 2),
                 size: 23, color: .white, centered: false)

        var info: [String] = []
        if let d = meta?.durationS, d.isFinite, d > 0 {
            info.append(timeString(d))
        }
        if let dims = meta?.dims, dims.width > 0 {
            info.append("\(Int(dims.width))×\(Int(dims.height))")
        }
        if !info.isEmpty {
            drawText(info.joined(separator: " · "),
                     in: CGRect(x: textX, y: rect.minY + 2,
                                width: rect.maxX - 8 - textX, height: rect.height / 2 - 4),
                     size: 18, color: NSColor(white: 0.62, alpha: 1), centered: false)
        }
    }

    private func drawOSDIfNeeded(_ ctx: CGContext) {
        guard osdActive, let text = transientActive ? osdText : stickyText ?? "❚❚ Paused — click to play" else { return }
        // The plate adapts to the text; very long text gets a smaller font
        var fontSize = 34.0
        var textW = Double(NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold)]).size().width)
        let maxTextW = Double(Self.texW) - 88
        if textW > maxTextW {
            fontSize *= maxTextW / textW
            textW = maxTextW
        }
        let w = max(440.0, textW + 48), h = 72.0
        let rect = CGRect(x: (Double(Self.texW) - w) / 2, y: Double(Self.texH) - h - 14, width: w, height: h)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 20, cornerHeight: 20, transform: nil))
        ctx.setFillColor(CGColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 0.9))
        ctx.fillPath()
        drawText(text, in: rect, size: fontSize, color: .white)
    }

    private func upload(_ ctx: CGContext) {
        if let data = ctx.data {
            texture.replace(
                region: MTLRegionMake2D(0, 0, Self.texW, Self.texH), mipmapLevel: 0,
                withBytes: data, bytesPerRow: Self.texW * 4)
        }
    }

    private func isEntryButton(_ b: Button) -> Bool {
        if case .pickerEntry = b.action { return true }
        return false
    }

    private func drawText(_ s: String, in rect: CGRect, size: CGFloat, color: NSColor,
                          centered: Bool = true) {
        let str = NSAttributedString(string: s, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .semibold),
            .foregroundColor: color,
        ])
        let sz = str.size()
        let x = centered ? rect.midX - sz.width / 2 : rect.minX + 18
        str.draw(at: CGPoint(x: x, y: rect.midY - sz.height / 2))
    }
}
