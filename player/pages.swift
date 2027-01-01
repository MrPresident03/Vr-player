// What is on the panel's pages, and where. Laid out anew for every drawing
// (canvas.swift); overlay.swift has the state and the mouse.
import AppKit
import AVFoundation
import ImageIO

// Small pictures of the places: one sheet of 5 × 3, in the order of Place.all
enum PlacePictures {
    // Decoded once: it is drawn again with every movement on the page
    static let sheet: CGImage? = Bundle.main.url(forResource: "places", withExtension: "jpg")
        .flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
        .flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                               kCGImageSourceThumbnailMaxPixelSize: 2000] as CFDictionary) }

    static func part(_ index: Int) -> CGRect {
        CGRect(x: index % 5 * 400, y: index / 5 * 250, width: 400, height: 250)
    }
}

enum VideoWords {
    static func time(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite else { return "–:––" }
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    // "180° 3D · 8K"
    static func kind(of file: URL, size: CGSize?) -> String {
        guard let size, size.width > 0, size.height > 0 else { return "" }
        var found = PlaybackConfig.detect(from: file.lastPathComponent)
        _ = found.apply(projectionKind: nil, viewPacking: nil, multiview: false, width: Int(size.width), height: Int(size.height))
        let config = FormatStore.config(for: file.path) ?? found.config
        let shape: String
        switch config.projection {
        case .equirect360, .cube: shape = "360°"
        case .equirect180: shape = "180°"
        case .fisheye: shape = "Fisheye"
        case .flat: shape = "Flat"
        }
        return shape + (config.stereo == .mono ? "" : " 3D") + " · " + sharpness(size, flat: config.projection == .flat, stacked: config.stereo == .tb)
    }

    // stacked: one eye's picture above the other's
    static func sharpness(_ size: CGSize, flat: Bool, stacked: Bool) -> String {
        let width = Int(size.width), height = Int(size.height) / (stacked ? 2 : 1)
        if flat, width < 3800 { return "\(height)p" }
        for (least, name) in [(7600, "8K"), (6900, "7K"), (5900, "6K"), (5600, "5.7K"), (4900, "5K"), (3800, "4K"), (2800, "3K")]
        where width >= least { return name }
        return "\(height)p"
    }
}

extension UIOverlay {
    // The window and its rail, and the bar
    static let rail = CGRect(x: 44, y: 130, width: 104, height: 600)
    static let main = CGRect(x: 168, y: 40, width: 1068, height: 776)
    static let bar = CGRect(x: 130, y: 620, width: 1020, height: 196)
    static let deskBar = CGRect(x: 130, y: 546, width: 1020, height: 270)
    private static let inset: CGFloat = 34
    private static var content: CGRect { CGRect(x: main.minX + inset, y: 146, width: main.width - 2 * inset, height: main.maxY - 146) }
    private static let speeds: [Float] = [0.5, 1.0, 1.25, 1.5, 2.0]

    func layOut(_ c: Canvas) {
        switch page {
        case .videos, .sites, .places, .settings:
            layOutRail(c)
            c.glass(Self.main, radius: 44)
            switch page {
            case .sites: siteView.layOut(c, in: Self.content, title: title)
            case .places: layOutPlaces(c)
            case .settings: layOutSettings(c)
            default: layOutVideos(c)
            }
        case .player:
            layOutBar(c)
            layOutExtra(c, above: Self.bar)
        case .desktop:
            layOutDeskBar(c)
            layOutExtra(c, above: Self.deskBar)
        case .web:
            if extra == .place { layOutExtra(c, above: CGRect(x: 130, y: 834, width: 1020, height: 0)) } else { layOutPage(c) }
        }
    }

    // A plate that says something
    func layOutNotice(_ c: Canvas) {
        guard let notice else { return }
        let width = min(1100, Painter.width(notice.text, size: 22, weight: .semibold) + (notice.symbol == nil ? 64 : 104))
        // Clear of what is being looked at, and of the panel's own buttons
        let y: CGFloat = !active ? 600 : page.isWindow ? 800 : extra == nil ? (page == .desktop ? 484 : page == .web ? 20 : 556) : 12
        let rect = CGRect(x: 640 - width / 2, y: y, width: width, height: active && page.isWindow ? 50 : 58)
        c.add(.toast(rect))
        var words = rect.insetBy(dx: 26, dy: 0)
        if let symbol = notice.symbol {
            c.symbol(symbol, at: CGPoint(x: rect.minX + 42, y: rect.midY), size: 21)
            words = CGRect(x: rect.minX + 64, y: rect.minY, width: rect.width - 90, height: rect.height)
        }
        c.text(notice.text, words, size: 22, weight: .semibold, align: .center)
    }

    // MARK: - The window

    private func layOutRail(_ c: Canvas) {
        var items: [(symbol: String, name: String, page: Page?, action: () -> Void)] = [
            ("film", "Videos", .videos, { [unowned self] in open(.videos) }),
            ("globe", "Web", nil, { [unowned self] in onOpenWeb?() }),
            ("square.grid.2x2", "Sites", .sites, { [unowned self] in open(.sites) }),
            ("display", "My Mac", nil, { [unowned self] in onOpenDesktop?() }),
            ("mountain.2", "Places", .places, { [unowned self] in open(.places) }),
            ("slider.horizontal.3", "Settings", .settings, { [unowned self] in open(.settings) }),
        ]
        if renderer?.playing != nil {
            items.insert(("play.circle", "Playing", nil, { [unowned self] in closeWindow() }), at: 0)
        }
        let height = CGFloat(items.count) * 90 + 24
        let rail = CGRect(x: Self.rail.minX, y: Self.main.midY - height / 2, width: Self.rail.width, height: height)
        c.glass(rail, radius: 52)
        for (i, item) in items.enumerated() {
            let cell = CGRect(x: rail.minX + 11, y: rail.minY + 12 + CGFloat(i) * 90 + 3, width: rail.width - 22, height: 84)
            let chosen = item.page == page, over = c.isOver(cell)
            if chosen || over { c.add(.fill(cell, radius: 41, chosen ? Ink.white(0.95) : Ink.white(0.13))) }
            let color = chosen ? Ink.dark : over ? Ink.text : Ink.white(0.72)
            c.symbol(item.symbol, at: CGPoint(x: cell.midX, y: cell.minY + 32), size: 24, color: color)
            c.text(item.name, CGRect(x: cell.minX - 6, y: cell.minY + 50, width: cell.width + 12, height: 22), size: 15, weight: .semibold,
                   color: color, align: .center)
            c.press(cell, item.action)
        }
    }

    // The heading of a page; returns where the free space right of it ends
    func title(_ c: Canvas, _ name: String, _ below: String, right: CGFloat, back: (() -> Void)?) {
        var x = Self.main.minX + Self.inset
        if let back {
            c.round("chevron.left", at: CGPoint(x: x + 27, y: 96), diameter: 54, look: .plain, size: 17, action: back)
            x += 74
        }
        c.text(name, CGRect(x: x, y: 64, width: right - x - 20, height: 40), size: 33, weight: .bold)
        c.text(below, CGRect(x: x, y: 105, width: right - x - 20, height: 24), size: 17, color: Ink.dim)
    }

    // MARK: Videos

    private func layOutVideos(_ c: Canvas) {
        let area = Self.content
        let drives = c.pill(right: area.maxX, y: 70, symbol: "externaldrive", "Drives") { [unowned self] in
            load(URL(fileURLWithPath: "/Volumes"))
        }
        let order = c.pill(right: drives.minX - 12, y: 70, symbol: "arrow.up.arrow.down", newestFirst ? "Newest" : "Name") { [unowned self] in
            newestFirst.toggle()
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let above = folder.deletingLastPathComponent().path
        let name = folder.path == "/Volumes" ? "Drives" : folder.path == "/" ? "This Mac" : folder.lastPathComponent
        let path = folder.path == "/Volumes" || folder.path == "/" ? "" : above.hasPrefix(home) ? "~" + above.dropFirst(home.count) : above
        title(c, name, path == "~" ? "Home" : path, right: order.minX, back: parent.map { dir in { [unowned self] in load(dir) } })

        guard !entries.isEmpty else {
            scrollRange = 0
            let middle = CGRect(x: area.minX, y: 380, width: area.width, height: 40)
            c.text(loading ? "Reading the folder…" : "No videos here", middle, size: 26, weight: .semibold, align: .center)
            if !loading {
                c.text("MP4, MOV, M4V and MKV files show up here", middle.offsetBy(dx: 0, dy: 40), size: 18, color: Ink.dim, align: .center)
            }
            return
        }

        let folders = entries.filter(\.isDir), videos = entries.filter { !$0.isDir }
        let gap: CGFloat = 20, width = (area.width - 3 * gap) / 4, picture = (width * 9 / 16).rounded(), pitch = picture + 84
        let chips = CGFloat((folders.count + 3) / 4) * 80
        let total = chips + CGFloat((videos.count + 3) / 4) * pitch + 16
        scrollRange = max(0, total - area.height)
        if seeksCurrent {
            seeksCurrent = false
            if scroll == 0, let at = videos.firstIndex(where: { $0.url.path == currentFile?.path }) {
                let top = chips + CGFloat(at / 4) * pitch
                if top + pitch > area.height { jump(to: top - (area.height - pitch) / 2) }
            }
        }
        if scroll > scrollRange { jump(to: scrollRange) }

        let window = CGRect(x: Self.main.minX + 4, y: area.minY - 10, width: Self.main.width - 8, height: Self.main.maxY - area.minY + 6)
        c.clipped(to: window) {
            for (i, entry) in folders.enumerated() {
                let y = area.minY + CGFloat(i / 4) * 80 - scroll
                guard y < window.maxY, y + 66 > window.minY else { continue }
                let chip = CGRect(x: area.minX + CGFloat(i % 4) * (width + gap), y: y, width: width, height: 64)
                c.add(.fill(chip, radius: 20, c.isOver(chip) ? Ink.white(0.18) : Ink.white(0.085)))
                c.symbol("folder", at: CGPoint(x: chip.minX + 34, y: chip.midY), size: 21, color: Ink.accent)
                c.text(entry.name, CGRect(x: chip.minX + 62, y: chip.minY, width: chip.width - 76, height: chip.height), size: 18, weight: .semibold)
                c.press(chip) { [unowned self] in open(entry) }
            }
            for (i, entry) in videos.enumerated() {
                let y = area.minY + chips + CGFloat(i / 4) * pitch - scroll
                guard y < window.maxY, y + pitch > window.minY else { continue }
                card(c, entry, CGRect(x: area.minX + CGFloat(i % 4) * (width + gap), y: y, width: width, height: pitch - 24), picture: picture)
            }
        }
        if scrollRange > 0 {
            let track = CGRect(x: Self.main.maxX - 18, y: area.minY, width: 6, height: area.height - 44)
            let length = max(60, track.height * area.height / total)
            c.add(.fill(CGRect(x: track.minX, y: track.minY + (track.height - length) * scroll / scrollRange, width: 6, height: length),
                        radius: 3, Ink.white(0.26)))
        }
    }

    private func card(_ c: Canvas, _ entry: Entry, _ rect: CGRect, picture height: CGFloat) {
        metaCache.request(entry.url)
        let meta = metaCache.meta(for: entry.url)
        let watched: Double? = meta?.durationS.flatMap { length in
            length > 0 ? ResumeStore.position(for: entry.url.path).map { $0 / length } : nil
        }
        var badges: [String] = meta?.hdr == true ? ["HDR"] : []
        if Remuxer.handles(entry.url) { badges.append("MKV") }
        let open = entry.url.path == currentFile?.path && renderer?.video != nil
        videoCard(c, rect, picture: height, image: meta?.thumb, name: VideoName.plain(entry.name),
                  below: open ? "Playing now" : meta == nil ? "" : VideoWords.kind(of: entry.url, size: meta?.dims),
                  length: meta?.durationS, watched: watched, badges: badges, marked: open) { [unowned self] in self.open(entry) }
    }

    // MARK: Places

    private func layOutPlaces(_ c: Canvas) {
        let area = Self.content
        title(c, "Places", "What you see around the screen", right: area.maxX, back: nil)
        placeGrid(c, CGRect(x: area.minX, y: area.minY + 4, width: area.width, height: 552), columns: 4, gap: 18, size: 19)
        placeRow(c, CGRect(x: area.minX, y: 728, width: area.width, height: 54))
    }

    private func placeGrid(_ c: Canvas, _ rect: CGRect, columns: Int, gap: CGFloat, size: CGFloat) {
        guard let room = renderer?.room else { return }
        let rows = (Place.all.count + columns - 1) / columns
        let width = (rect.width - CGFloat(columns - 1) * gap) / CGFloat(columns)
        let height = (rect.height - CGFloat(rows - 1) * gap) / CGFloat(rows)
        for (i, place) in Place.all.enumerated() {
            let tile = CGRect(x: rect.minX + CGFloat(i % columns) * (width + gap), y: rect.minY + CGFloat(i / columns) * (height + gap),
                              width: width, height: height)
            let chosen = place == room.wanted, radius = size + 1
            c.add(.fill(tile, radius: radius, Ink.white(0.08)))
            if let sheet = PlacePictures.sheet { c.add(.picture(sheet, tile, radius: radius, part: PlacePictures.part(i))) }
            c.add(.shade(tile, radius: radius))
            c.text(place.name, CGRect(x: tile.minX + 15, y: tile.maxY - 38, width: tile.width - 24, height: 28), size: size, weight: .semibold)
            let corner = CGPoint(x: tile.maxX - 24, y: tile.minY + 24)
            if let fetching = room.fetching, fetching.place == place {
                let plate = CGRect(x: tile.maxX - 74, y: tile.minY + 9, width: 64, height: 30)
                c.add(.fill(plate, radius: 15, CGColor(gray: 0, alpha: 0.6)))
                c.text("\(Int(fetching.progress * 100))%", plate, size: 16, weight: .semibold, align: .center)
            } else if chosen {
                c.add(.fill(CGRect(x: corner.x - 15, y: corner.y - 15, width: 30, height: 30), radius: 15, Ink.white(1)))
                c.symbol("checkmark", at: corner, size: 15, weight: .bold, color: Ink.dark)
            } else if !room.isHere(place) {
                c.symbol("arrow.down.circle", at: corner, size: 21, color: Ink.white(0.85))
            }
            if chosen || c.isOver(tile) { c.add(.ring(tile, radius: radius, width: 4, chosen ? Ink.white(1) : Ink.white(0.5))) }
            c.press(tile) { [unowned self] in
                renderer?.room.choose(place)
                redrawSoon()
            }
        }
    }

    // How light it is there, and the clock
    private func placeRow(_ c: Canvas, _ rect: CGRect) {
        slider(c, CGRect(x: rect.minX, y: rect.minY, width: rect.width * 0.47, height: rect.height), "Light", .light, label: 70)
        let options = ClockPlace.allCases.map { clock in
            (title: clock == .view ? "In view" : clock.label, selected: renderer?.room.clock == clock,
             action: { [unowned self] () -> Void in renderer?.room.clock = clock })
        }
        let choice = CGRect(x: rect.maxX - rect.width * 0.4, y: rect.minY, width: rect.width * 0.4, height: rect.height)
        c.text("Clock", CGRect(x: choice.minX - 72, y: rect.minY, width: 64, height: rect.height), size: 18)
        c.choice(choice, options)
    }

    // MARK: Settings

    private func layOutSettings(_ c: Canvas) {
        guard let r = renderer else { return }
        let area = Self.content
        let quit = c.pill(right: area.maxX, y: 70, symbol: "power", "Quit") { NSApp.terminate(nil) }
        let cameras = c.pill(right: quit.minX - 12, y: 70, symbol: "eye", "See the room") { [unowned self] in
            renderer?.togglePassthrough()
            if renderer?.passthrough?.active == true { showOSD("B, or the headset's button pressed twice: back", duration: 5) }
        }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        title(c, "Settings", "VR Player \(version)", right: cameras.minX, back: nil)

        let gap: CGFloat = 20, width = (area.width - gap) / 2, row: CGFloat = 54
        func group(_ x: CGFloat, _ y: CGFloat, _ name: String, rows: Int, _ body: (CGRect, (Int) -> CGRect) -> Void) -> CGFloat {
            let box = CGRect(x: x, y: y, width: width, height: 62 + CGFloat(rows) * row)
            c.add(.fill(box, radius: 26, Ink.white(0.065)))
            c.text(name, CGRect(x: box.minX + 24, y: box.minY + 14, width: 260, height: 32), size: 20, weight: .bold)
            body(box) { CGRect(x: box.minX + 24, y: box.minY + 52 + CGFloat($0) * row, width: box.width - 48, height: row) }
            return box.maxY + gap
        }
        var left = group(area.minX, area.minY + 2, "Film screen", rows: 4) { box, line in
            c.pill(right: box.maxX - 16, y: box.minY + 11, height: 40, "Reset", size: 16) { [unowned self] in renderer?.resetFlatScreen() }
            slider(c, line(0), "Size", .size)
            slider(c, line(1), "Distance", .distance)
            slider(c, line(2), "Up / down", .height)
            slider(c, line(3), "Left / right", .side)
        }
        left = group(area.minX, left, "Picture and sound", rows: 3) { _, line in
            slider(c, line(0), "Sharpness", .sharpness)
            slider(c, line(1), "Brightness", .brightness)
            slider(c, line(2), "Volume", .volume)
        }
        let x = area.minX + width + gap
        var right = group(x, area.minY + 2, "Comfort", rows: 2) { _, line in
            c.toggle(line(0), "Screen stays put when you lean", on: r.tracker.leaning) { [unowned self] in toggleLeaning() }
            c.toggle(line(1), "True colours for HDR videos", on: r.convertsColours) { [unowned self] in renderer?.convertsColours.toggle() }
        }
        right = group(x, right, "Sites and my Mac", rows: 2) { _, line in
            c.text("Site videos", CGRect(x: line(0).minX, y: line(0).minY, width: 130, height: row), size: 18)
            c.choice(CGRect(x: line(0).maxX - 270, y: line(0).minY + 2, width: 270, height: 48), SiteQuality.allCases.map { quality in
                (title: quality.label, selected: SiteQuality.current == quality, action: { SiteQuality.current = quality })
            })
            c.toggle(line(1).offsetBy(dx: 0, dy: 2), "Mac's sound in the headset", on: DesktopSound.toHeadset) { [unowned self] in toggleDeskSound() }
        }
        _ = group(x, right, "Keys and buttons", rows: 3) { _, line in
            let keys = [("R", "straight ahead"), ("J", "subtitles"), ("B", "see the room"), ("Space", "play, pause"), ("⌃⌥V", "this panel"),
                        ("A", "reset picture")]
            for (i, key) in keys.enumerated() {
                let cell = CGRect(x: line(i / 2).minX + CGFloat(i % 2) * 226, y: line(i / 2).minY + 8, width: 220, height: 38)
                let cap = Painter.width(key.0, size: 16, weight: .bold) + 24
                c.add(.fill(CGRect(x: cell.minX, y: cell.minY + 3, width: cap, height: 32), radius: 9, Ink.white(0.13)))
                c.text(key.0, CGRect(x: cell.minX, y: cell.minY + 3, width: cap, height: 32), size: 16, weight: .bold, align: .center)
                c.text(key.1, CGRect(x: cell.minX + cap + 11, y: cell.minY, width: cell.width - cap - 11, height: 38), size: 16, color: Ink.dim)
            }
        }
    }

    private func toggleLeaning() {
        renderer?.tracker.leaning.toggle()
        print("[head] leaning: \(renderer?.tracker.leaning ?? true ? "on" : "off")")
    }

    private func toggleDeskSound() {
        DesktopSound.toHeadset.toggle()
        print("[desktop] sound: \(DesktopSound.toHeadset ? "headset" : "as the Mac is set")")
    }

    // MARK: - The bar over a video

    private func layOutBar(_ c: Canvas) {
        guard let r = renderer else { return }
        let bar = Self.bar
        c.glass(bar)
        let playing = r.playing, length = playing?.length, position = playing?.position ?? 0
        let played = scrubbing ?? (length.map { position / $0 } ?? 0)
        c.text(r.nowPlaying, CGRect(x: bar.minX + 32, y: bar.minY + 16, width: bar.width - 290, height: 30), size: 20, weight: .semibold)
        c.text(length == nil ? (playing == nil ? "" : "Live") : VideoWords.time(scrubbing.map { $0 * length! } ?? position) + "  /  " + VideoWords.time(length),
               CGRect(x: bar.maxX - 252, y: bar.minY + 16, width: 220, height: 30), size: 18, color: Ink.dim, align: .right)

        let track = CGRect(x: bar.minX + 32, y: bar.minY + 62, width: bar.width - 64, height: 10)
        let reach = track.insetBy(dx: -14, dy: -16), over = length != nil && c.isOver(reach)
        c.track(track, part: played, held: scrubbing != nil, over: over)
        c.hit(reach, .timeline(track: track))
        if let length, over || scrubbing != nil {
            let at = scrubbing ?? fraction(on: track), middle = min(max(track.minX + track.width * at, track.minX + 48), track.maxX - 48)
            let plate = CGRect(x: middle - 52, y: track.minY - 48, width: 104, height: 36)
            c.add(.toast(plate))
            c.text(VideoWords.time(length * at), plate, size: 18, weight: .semibold, align: .center)
        }

        let y = bar.maxY - 56
        c.round("square.grid.2x2", at: CGPoint(x: bar.minX + 54, y: y)) { [unowned self] in openBrowser() }
        let silent = r.volume == 0
        c.round(silent ? "speaker.slash" : "speaker.wave.2", at: CGPoint(x: bar.minX + 116, y: y)) { [unowned self] in toggleSilence() }
        let volume = CGRect(x: bar.minX + 156, y: y - 5, width: 150, height: 10), near = volume.insetBy(dx: -11, dy: -20)
        c.track(volume, part: reading(.volume).part, held: sliding?.slider == .volume, over: c.isOver(near))
        c.hit(near, .slide(.volume, track: volume))

        c.round("gobackward.15", at: CGPoint(x: bar.midX - 78, y: y), diameter: 60, size: 20) { [unowned self] in onAction?(.seekBack) }
        c.round(playing?.isPaused ?? true ? "play.fill" : "pause.fill", at: CGPoint(x: bar.midX, y: y), diameter: 76, look: .main, size: 23) { [unowned self] in
            onAction?(.playPause)
        }
        c.round("goforward.15", at: CGPoint(x: bar.midX + 78, y: y), diameter: 60, size: 20) { [unowned self] in onAction?(.seekFwd) }

        // From the right
        var x = bar.maxX - 54
        func button(_ symbol: String, look: Canvas.Look = .quiet, _ action: @escaping () -> Void) {
            c.round(symbol, at: CGPoint(x: x, y: y), look: look, action: action)
            x -= 60
        }
        button("scope") { [unowned self] in onAction?(.recenter) }
        button("mountain.2", look: extra == .place ? .selected : .quiet) { [unowned self] in toggle(.place) }
        button("slider.horizontal.3", look: extra == .picture ? .selected : .quiet) { [unowned self] in toggle(.picture) }
        button("cube", look: extra == .format ? .selected : .quiet) { [unowned self] in toggle(.format) }
        if let subtitles = r.video?.subtitles, !subtitles.tracks.isEmpty {
            button(subtitles.selected == nil ? "captions.bubble" : "captions.bubble.fill") { [unowned self] in
                showOSD("Subtitles: \(subtitles.cycle())")
            }
        }
        c.button(CGRect(x: x - 34, y: y - 26, width: 62, height: 52), String(format: "%g×", r.playbackRate), look: .quiet, size: 19) { [unowned self] in
            let now = Self.speeds.firstIndex(of: renderer?.playbackRate ?? 1) ?? 1
            renderer?.setPlaybackRate(Self.speeds[(now + 1) % Self.speeds.count])
        }
    }

    private func toggle(_ other: Extra) { extra = extra == other ? nil : other }

    private func toggleSilence() {
        guard let r = renderer else { return }
        if r.volume > 0 {
            volumeBefore = r.volume
            r.setVolume(0)
        } else {
            r.setVolume(volumeBefore > 0 ? volumeBefore : 0.5)
        }
    }

    // MARK: Above the bar

    private func layOutExtra(_ c: Canvas, above bar: CGRect) {
        guard let extra, let r = renderer else { return }
        func box(width: CGFloat, height: CGFloat) -> CGRect {
            CGRect(x: bar.maxX - width, y: bar.minY - 18 - height, width: width, height: height)
        }
        func heading(_ box: CGRect, _ name: String, _ buttons: [(String, () -> Void)]) {
            c.text(name, CGRect(x: box.minX + 30, y: box.minY + 22, width: 220, height: 40), size: 23, weight: .bold)
            var x = box.maxX - 24
            for (title, action) in buttons {
                x = c.pill(right: x, y: box.minY + 21, height: 42, title, size: 16, action: action).minX - 10
            }
        }
        switch extra {
        case .picture:
            let flat = r.showsScreen
            var sliders: [(String, Canvas.Slider)] = flat
                ? [("Size", .size), ("Distance", .distance), ("Up / down", .height), ("Left / right", .side)]
                : [("Zoom", .zoom)] + (r.config.stereo == .mono ? [] : [("3D distance", .depth)])
            sliders += [("Sharpness", .sharpness), ("Brightness", .brightness)]
            var switches: [(String, Bool, () -> Void)] = []
            if flat { switches.append(("Stays put when you lean", r.tracker.leaning, { [unowned self] in toggleLeaning() })) }
            if r.video?.colours.isOrdinary == false {
                switches.append(("True HDR colours", r.convertsColours, { [unowned self] in renderer?.convertsColours.toggle() }))
            }
            let box = box(width: 540, height: 92 + CGFloat(sliders.count + switches.count) * 48)
            c.glass(box, radius: 36)
            heading(box, "Picture", [("Reset", { [unowned self] in renderer?.resetScreen() })])
            func line(_ i: Int) -> CGRect { CGRect(x: box.minX + 30, y: box.minY + 74 + CGFloat(i) * 48, width: box.width - 60, height: 48) }
            for (i, row) in sliders.enumerated() { slider(c, line(i), row.0, row.1) }
            for (i, row) in switches.enumerated() { c.toggle(line(sliders.count + i), row.0, on: row.1, action: row.2) }

        case .format:
            let lens = r.config.projection == .fisheye
            let box = box(width: 640, height: lens ? 312 : 264)
            c.glass(box, radius: 36)
            heading(box, "Format", [("Automatic", { [unowned self] in renderer?.resetPicture() })])
            func line(_ i: Int) -> CGRect { CGRect(x: box.minX + 30, y: box.minY + 80 + CGFloat(i) * 62, width: box.width - 60, height: 50) }
            c.text("Shape", CGRect(x: line(0).minX, y: line(0).minY, width: 80, height: 50), size: 18)
            c.choice(CGRect(x: line(0).minX + 80, y: line(0).minY, width: line(0).width - 80, height: 50), Projection.allCases.map { shape in
                (title: shape == .fisheye ? "Fisheye" : shape.shortLabel, selected: r.config.projection == shape, action: { [unowned self] () -> Void in
                    renderer?.config.projection = shape
                    print("[player] projection: \(shape.label)")
                })
            })
            c.text("3D", CGRect(x: line(1).minX, y: line(1).minY, width: 80, height: 50), size: 18)
            c.choice(CGRect(x: line(1).minX + 80, y: line(1).minY, width: line(1).width - 80, height: 50), StereoLayout.allCases.map { layout in
                (title: layout == .mono ? "Off" : layout == .sbs ? "Side by side" : "Above each other", selected: r.config.stereo == layout,
                 action: { [unowned self] () -> Void in
                     renderer?.config.stereo = layout
                     print("[player] stereo: \(layout.label)")
                 })
            })
            c.toggle(line(2), "Upside down", on: r.config.flipV < 0) { [unowned self] in
                renderer?.config.flipV *= -1
                print("[player] vertical flip: \((renderer?.config.flipV ?? 1) < 0 ? "on" : "off")")
            }
            if lens { slider(c, line(3).offsetBy(dx: 0, dy: -8), "Lens angle", .lens) }

        case .place:
            let box = CGRect(x: bar.minX, y: bar.minY - 18 - 498, width: bar.width, height: 498)
            c.glass(box, radius: 36)
            heading(box, "Place", [("Done", { [unowned self] in self.extra = nil })])
            placeGrid(c, CGRect(x: box.minX + 30, y: box.minY + 78, width: box.width - 60, height: 330), columns: 5, gap: 14, size: 17)
            placeRow(c, CGRect(x: box.minX + 30, y: box.minY + 426, width: box.width - 60, height: 50))
        }
    }

    // MARK: - The Mac's screens

    private func layOutDeskBar(_ c: Canvas) {
        let bar = Self.deskBar
        c.glass(bar)
        c.text("My Mac", CGRect(x: bar.minX + 32, y: bar.minY + 26, width: 200, height: 46), size: 25, weight: .bold)
        var x = c.pill(right: bar.maxX - 26, y: bar.minY + 24, symbol: "xmark", "Close", look: .main) { [unowned self] in onCloseDesktop?() }.minX - 12
        x = c.pill(right: x, y: bar.minY + 24, "Reset") { [unowned self] in
            renderer?.resetScreen()
            renderer?.recenter()
        }.minX - 8
        c.round("mountain.2", at: CGPoint(x: x - 28, y: bar.minY + 49), look: extra == .place ? .selected : .quiet) { [unowned self] in toggle(.place) }
        c.round("scope", at: CGPoint(x: x - 90, y: bar.minY + 49)) { [unowned self] in onAction?(.recenter) }
        func cell(_ column: Int, _ row: Int) -> CGRect {
            let width = (bar.width - 64 - 48) / 2
            return CGRect(x: bar.minX + 32 + CGFloat(column) * (width + 48), y: bar.minY + 92 + CGFloat(row) * 54, width: width, height: 54)
        }
        slider(c, cell(0, 0), "Size", .deskSize, label: 104)
        slider(c, cell(0, 1), "Distance", .deskDistance, label: 104)
        slider(c, cell(0, 2), "Height", .deskHeight, label: 104)
        slider(c, cell(1, 0), "Curve", .deskBend, label: 104)
        slider(c, cell(1, 1), "Brightness", .brightness, label: 104)
        c.toggle(cell(1, 2), "Sound in the headset", on: DesktopSound.toHeadset) { [unowned self] in toggleDeskSound() }
    }

    // MARK: - A web page's screen

    private func layOutPage(_ c: Canvas) {
        let box = CGRect(x: 350, y: 396, width: 580, height: 420)
        c.glass(box, radius: 40)
        c.text("Page", CGRect(x: box.minX + 32, y: box.minY + 24, width: 120, height: 46), size: 25, weight: .bold)
        var x = c.pill(right: box.maxX - 24, y: box.minY + 23, "Done", look: .main) { [unowned self] in hide() }.minX - 12
        x = c.pill(right: x, y: box.minY + 23, "Reset") { [unowned self] in renderer?.resetScreen() }.minX - 8
        c.round("mountain.2", at: CGPoint(x: x - 28, y: box.minY + 48)) { [unowned self] in toggle(.place) }
        c.round("scope", at: CGPoint(x: x - 90, y: box.minY + 48)) { [unowned self] in onAction?(.recenter) }
        let rows: [(String, Canvas.Slider)] = [("Size", .size), ("Distance", .distance), ("Up / down", .height), ("Left / right", .side),
                                               ("Brightness", .brightness)]
        for (i, row) in rows.enumerated() {
            slider(c, CGRect(x: box.minX + 32, y: box.minY + 92 + CGFloat(i) * 52, width: box.width - 64, height: 52), row.0, row.1)
        }
        c.toggle(CGRect(x: box.minX + 32, y: box.minY + 92 + 5 * 52, width: box.width - 64, height: 52), "Stays put when you lean",
                 on: renderer?.tracker.leaning ?? true) { [unowned self] in toggleLeaning() }
    }

    // MARK: - Sliders

    private func slider(_ c: Canvas, _ rect: CGRect, _ title: String, _ slider: Canvas.Slider, label: CGFloat = 118) {
        c.slider(rect, title, slider, reading: reading(slider), held: sliding?.slider == slider, label: label)
    }

    // Where its knob is (0…1), and what it reads
    func reading(_ slider: Canvas.Slider) -> (part: Double, text: String) {
        guard let r = renderer else { return (0, "") }
        func part(_ value: Float, _ low: Float, _ high: Float) -> Double {
            Double(max(0, min(1, (value - low) / (high - low))))
        }
        func percent(_ value: Float) -> String { "\(Int((value * 100).rounded()))%" }
        func degrees(_ angle: Float) -> String { "\(Int((angle * 180 / .pi).rounded()))°" }
        switch slider {
        case .volume: return (Double(r.volume), percent(r.volume))
        case .size:
            let size = r.web?.hasPointer == true ? r.pageWidthDeg : r.screenWidthDeg
            return (part(size, 20, 130), "\(Int(size))°")
        case .distance:
            // Even steps in proportion: 1 to 15 m
            return (Double(log(r.screenDistance) / log(ScreenGeometry.farthest)), String(format: "%.1f m", r.screenDistance))
        case .height: return (part(r.screenPitch, -0.7, 1.4), degrees(r.screenPitch))
        case .side: return (part(-r.screenYaw, -1.6, 1.6), degrees(-r.screenYaw))
        case .zoom:
            // Even steps in proportion
            let range = SphereView.range(whole: r.config.projection.isWhole)
            return (part(log(r.zoom), log(range.lowerBound), log(range.upperBound)), percent(r.zoom))
        case .depth:
            let steps = SphereView.steps(r.config.depth), range = SphereView.depthSteps
            return (part(Float(steps), Float(range.lowerBound), Float(range.upperBound)), steps == 0 ? "0" : String(format: "%+d", steps))
        case .sharpness: return (Double(r.sharpness), percent(r.sharpness))
        case .brightness: return (part(HeadsetBrightness.value, 0.1, 1), percent(HeadsetBrightness.value))
        case .light: return (part(r.room.brightness, 0, 2), percent(r.room.brightness))
        case .lens: return (part(r.config.fisheyeFovDeg, 140, 220), "\(Int(r.config.fisheyeFovDeg))°")
        case .deskSize: return (part(r.deskDegrees, 40, 200), "\(Int(r.deskDegrees))°")
        case .deskDistance: return (Double(log(r.deskDistance) / log(6)), String(format: "%.1f m", r.deskDistance))
        case .deskHeight: return (part(r.deskPitch, -0.6, 0.6), degrees(r.deskPitch))
        case .deskBend: return (Double(r.deskBend), r.deskBend == 0 ? "flat" : percent(r.deskBend))
        }
    }

    func slide(_ slider: Canvas.Slider, along track: CGRect) {
        guard let r = renderer else { return }
        let part = Float(fraction(on: track))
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
        case .lens: r.config.fisheyeFovDeg = (140 + part * 80).rounded()
        case .deskSize: r.deskDegrees = (40 + part * 160).rounded()
        case .deskDistance: r.deskDistance = powf(6, part)
        case .deskHeight: r.deskPitch = -0.6 + part * 1.2
        case .deskBend: r.deskBend = (part * 20).rounded() / 20
        }
    }
}

// A video in a list: its picture, name, length and how far it was watched
func videoCard(_ c: Canvas, _ rect: CGRect, picture height: CGFloat, image: CGImage?, name: String, below: String, length: Double?,
               watched: Double?, badges: [String], marked: Bool = false, action: @escaping () -> Void) {
    let over = c.isOver(rect)
    // Comes a little nearer under the cursor
    let tile = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: height).insetBy(dx: over ? -4 : 0, dy: over ? -4 : 0)
    c.add(.fill(tile, radius: 20, CGColor(red: 0.10, green: 0.11, blue: 0.14, alpha: 0.9)))
    if let image {
        c.add(.picture(image, tile, radius: 20, part: nil))
    } else {
        c.symbol("film", at: CGPoint(x: tile.midX, y: tile.midY), size: 30, color: Ink.white(0.25))
    }
    if let watched, watched > 0.005 {
        c.clipped(to: tile, radius: 20) {
            c.add(.fill(CGRect(x: tile.minX, y: tile.maxY - 7, width: tile.width, height: 7), radius: 0, CGColor(gray: 0, alpha: 0.45)))
            c.add(.fill(CGRect(x: tile.minX, y: tile.maxY - 7, width: tile.width * min(1, watched), height: 7), radius: 0, Ink.accent))
        }
    }
    func badge(_ text: String, x: CGFloat, y: CGFloat, right: Bool) {
        let width = Painter.width(text, size: 15, weight: .semibold) + 18
        let plate = CGRect(x: right ? x - width : x, y: y, width: width, height: 28)
        c.add(.fill(plate, radius: 9, CGColor(gray: 0, alpha: 0.64)))
        c.text(text, plate, size: 15, weight: .semibold, align: .center)
    }
    if let length, length > 0 { badge(VideoWords.time(length), x: tile.maxX - 10, y: tile.maxY - 40, right: true) }
    if !badges.isEmpty { badge(badges.joined(separator: " · "), x: tile.minX + 10, y: tile.minY + 10, right: false) }
    if over { c.add(.ring(tile, radius: 20, width: 4, Ink.white(1))) } else if marked { c.add(.ring(tile, radius: 20, width: 3, Ink.accent)) }
    c.text(name, CGRect(x: rect.minX + 2, y: rect.minY + height + 9, width: rect.width - 4, height: 26), size: 18, weight: .semibold)
    c.text(below, CGRect(x: rect.minX + 2, y: rect.minY + height + 34, width: rect.width - 4, height: 22), size: 16,
           color: marked ? Ink.accent : Ink.dim)
    c.press(rect, action)
}
