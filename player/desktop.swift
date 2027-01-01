// The Mac's own screens in the headset, as a monitor to work on.
//
// ScreenCaptureKit delivers every screen except the headset's; they are put
// together into one picture, as macOS has arranged them, and the shader bends
// it around the head (desk_uv). Nothing is kept or sent. The mouse and the
// keyboard stay with the Mac: only while the player's panel is up does
// MenuCatcher take them.
//
// macOS has to allow this ("Screen & System Audio Recording"), again after
// every update, and counts it from the next start of the app.
import AppKit
import Carbon.HIToolbox
import CoreVideo
import Metal
import MetalKit
import ScreenCaptureKit

final class DesktopMirror: NSObject, SCStreamOutput, SCStreamDelegate {
    enum State: Equatable {
        case starting, running
        case denied // macOS has to allow it first
        case noScreen // the headset is the only display
        case failed(String)
    }

    private(set) var layout = DeskLayout(screens: [])
    private(set) var state = State.starting {
        didSet { if state != oldValue { onState?(state) } }
    }
    // All screens together, with smaller copies; premultiplied, clear where there is none
    private(set) var texture: MTLTexture?

    var onState: ((State) -> Void)?

    // `--desk-from <picture>` (automated checks): this instead of the screens
    static var standIn: URL?

    private let device: MTLDevice
    private let headset: CGDirectDisplayID
    private let frames = DispatchQueue(label: "desktop", qos: .userInteractive)
    private var streams: [CGDirectDisplayID: SCStream] = [:]
    private var generation = 0
    private var closed = false
    private var restarts = 0
    private var observer: NSObjectProtocol?
    private var permission: Timer?
    private var activity: NSObjectProtocol?

    // Shared with the capture queue
    private let lock = NSLock()
    private var cache: CVMetalTextureCache?
    private struct Shot {
        let wrapper: CVMetalTexture // must outlive what the GPU does with it
        let surface: CVPixelBuffer
        let shownAt: Double
    }
    private var fresh: [CGDirectDisplayID: Shot] = [:]
    private var display: [ObjectIdentifier: CGDirectDisplayID] = [:] // of each running stream

    // For the log
    private var shots = 0, ages = 0.0

    init(device: MTLDevice, headset: CGDirectDisplayID) {
        self.device = device
        self.headset = headset
        super.init()
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.screensChanged() }
    }

    // MARK: Starting and stopping

    // Is it allowed already? Does not ask
    static var isAllowed: Bool { standIn != nil || CGPreflightScreenCaptureAccess() }

    func start() {
        guard !closed, streams.isEmpty else { return }
        if activity == nil {
            // Reading without touching anything must not turn the displays off
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled],
                reason: "Showing the Mac's screens in the headset")
        }
        if let picture = Self.standIn {
            pretend(picture)
            return
        }
        layout = DeskLayout(screens: screens())
        guard !layout.screens.isEmpty else {
            state = .noScreen
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            state = .denied
            CGRequestScreenCaptureAccess() // macOS's own question
            waitForPermission()
            return
        }
        generation += 1
        let token = generation
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
            DispatchQueue.main.async {
                guard let self, !self.closed, token == self.generation else { return }
                guard let content else {
                    self.failed(error)
                    return
                }
                self.begin(with: content.displays)
            }
        }
    }

    // The headset was put on or taken off: nothing is captured for nobody
    func setWorn(_ worn: Bool) {
        if worn {
            if DesktopSound.toHeadset { HeadsetAudio.takeOverOutput() }
            start()
        } else {
            HeadsetAudio.giveBackOutput()
            pause()
        }
    }

    private func pause() {
        generation += 1
        for stream in streams.values { stream.stopCapture { _ in } }
        streams.removeAll()
        lock.withLock {
            display.removeAll()
            fresh.removeAll()
        }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    func close() {
        guard !closed else { return }
        closed = true
        permission?.invalidate()
        pause()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        print("[desktop] closed")
    }

    private func screens() -> [DeskLayout.Screen] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).filter { $0 != headset }.map { id in
            let frame = CGDisplayBounds(id)
            let pixels = CGDisplayCopyDisplayMode(id)?.pixelWidth ?? Int(frame.width)
            return DeskLayout.Screen(id: id, frame: frame, scale: max(1, Double(pixels) / max(1, Double(frame.width))))
        }
    }

    private func screensChanged() {
        guard !closed, Self.standIn == nil, screens() != layout.screens else { return }
        print("[desktop] the screens have changed")
        pause()
        texture = nil
        state = .starting
        start()
    }

    private func begin(with displays: [SCDisplay]) {
        restarts = 0
        print("[desktop] " + layout.screens.map { "\(Int($0.frame.width))×\(Int($0.frame.height)) at \(Int($0.frame.minX)),\(Int($0.frame.minY))" }
            .joined(separator: " + ") + " → \(layout.width)×\(layout.height)")
        for part in layout.parts {
            guard let display = displays.first(where: { $0.displayID == part.id }) else { continue }
            let wanted = SCStreamConfiguration()
            wanted.width = part.width
            wanted.height = part.height
            wanted.pixelFormat = kCVPixelFormatType_32BGRA
            wanted.colorSpaceName = CGColorSpace.sRGB
            wanted.minimumFrameInterval = CMTime(value: 1, timescale: 120)
            wanted.queueDepth = 4
            wanted.showsCursor = true
            let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                                  configuration: wanted, delegate: self)
            do {
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: frames)
            } catch {
                failed(error)
                return
            }
            streams[part.id] = stream
            lock.withLock { self.display[ObjectIdentifier(stream)] = part.id }
            stream.startCapture { [weak self] error in
                guard let error else { return }
                DispatchQueue.main.async { self?.failed(error) }
            }
        }
        if streams.isEmpty { state = .failed("macOS doesn’t offer your screens") }
    }

    private func failed(_ error: Error?) {
        guard !closed else { return }
        let code = (error as NSError?)?.code ?? 0
        print("[desktop] \(error?.localizedDescription ?? "no screens") (\(code))")
        pause()
        if code == -3801 { // not allowed
            state = .denied
            waitForPermission()
        } else if code == -3817 { // stopped by hand
            state = .failed("Showing your Mac was stopped from the menu bar")
        } else if restarts < 3 {
            restarts += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.start() }
        } else {
            state = .failed("Your Mac’s screens can’t be shown (see log)")
        }
    }

    // Allowed meanwhile? macOS mostly wants a restart, but not always
    private func waitForPermission() {
        permission?.invalidate()
        permission = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard CGPreflightScreenCaptureAccess() else { return }
            timer.invalidate()
            self?.start()
        }
    }

    private func pretend(_ picture: URL) {
        texture = try? MTKTextureLoader(device: device).newTexture(URL: picture, options: [
            .SRGB: false, .generateMipmaps: true, .allocateMipmaps: true,
            .textureStorageMode: MTLStorageMode.private.rawValue,
            .textureUsage: MTLTextureUsage.shaderRead.rawValue])
        guard let texture else {
            state = .failed("no picture")
            return
        }
        layout = DeskLayout(screens: [.init(id: 0, frame: CGRect(x: 0, y: 0, width: texture.width, height: texture.height), scale: 1)])
        state = .running
    }

    // MARK: Pictures

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid, let surface = sample.imageBuffer,
              let notes = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = notes.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue else { return }
        let width = CVPixelBufferGetWidth(surface), height = CVPixelBufferGetHeight(surface)
        let shownAt = (notes.first?[.displayTime] as? UInt64).map { Double($0) * FramePacer.timebase } ?? 0
        lock.lock()
        defer { lock.unlock() }
        var wrapper: CVMetalTexture?
        guard let cache, let id = display[ObjectIdentifier(stream)],
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, surface, nil, .bgra8Unorm, width, height, 0, &wrapper)
                == kCVReturnSuccess, let wrapper else { return }
        fresh[id] = Shot(wrapper: wrapper, surface: surface, shownAt: shownAt)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.streams.values.contains(where: { $0 === stream }) else { return }
            self.failed(error)
        }
    }

    // What has arrived since the last frame goes into the picture. Before the
    // render pass of the same command buffer
    func update(_ cmd: MTLCommandBuffer) {
        lock.lock()
        let arrived = fresh
        fresh.removeAll()
        lock.unlock()
        guard !arrived.isEmpty else { return }

        if texture == nil || texture?.width != layout.width || texture?.height != layout.height {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: layout.width, height: layout.height, mipmapped: true)
            d.usage = [.shaderRead, .renderTarget]
            d.storageMode = .private
            guard let made = device.makeTexture(descriptor: d) else { return }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = made
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            pass.colorAttachments[0].storeAction = .store
            cmd.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
            texture = made
        }
        guard let texture, let blit = cmd.makeBlitCommandEncoder() else { return }
        let now = CACurrentMediaTime()
        for (id, shot) in arrived {
            guard let part = layout.parts.first(where: { $0.id == id }), let source = CVMetalTextureGetTexture(shot.wrapper) else { continue }
            blit.copy(from: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: min(source.width, part.width, texture.width - part.x),
                                          height: min(source.height, part.height, texture.height - part.y), depth: 1),
                      to: texture, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: part.x, y: part.y, z: 0))
            shots += 1
            if shot.shownAt > 0 { ages += now - shot.shownAt }
        }
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
        cmd.addCompletedHandler { _ in withExtendedLifetime(arrived) {} }
        state = .running
    }

    // For the [stat] line: pictures a second, and how old they were
    func summary(seconds: Double) -> String {
        defer { (shots, ages) = (0, 0) }
        guard Self.standIn == nil else { return " desk=picture" }
        return String(format: " desk=%.0f/s %.0fms", Double(shots) / max(seconds, 0.1), shots > 0 ? ages / Double(shots) * 1000 : 0)
    }
}

// Where the Mac's sound goes while its screens are in the headset
enum DesktopSound {
    static var toHeadset: Bool {
        get { UserDefaults.standard.object(forKey: "deskSound") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "deskSound")
            if newValue { HeadsetAudio.takeOverOutput() } else { HeadsetAudio.giveBackOutput() }
        }
    }
}

// MARK: - The mouse for the panel, without leaving the app one works in

// While the panel is up over the Mac's screens, this lies over the headset's
// display with the mouse parked on it. As a panel that doesn't activate its app
// (like Spotlight) it gets the mouse and the keys, and the app one was working
// in stays in front and has them back when it goes
final class MenuCatcher: NSPanel {
    private weak var target: NSView?
    private var dx = 0.0, dy = 0.0

    init(target: NSView) {
        self.target = target
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        hasShadow = false
        backgroundColor = .clear
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        level = .mainMenu + 2
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        contentView = Glass(frame: .zero)
    }

    override var canBecomeKey: Bool { true }

    func raise(over frame: NSRect) {
        setFrame(frame, display: true)
        makeKeyAndOrderFront(nil)
        (dx, dy) = (0, 0)
    }

    // How far the mouse has moved since the last time
    func takeMovement() -> (Double, Double) {
        defer { (dx, dy) = (0, 0) }
        return (dx, dy)
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .otherMouseDragged:
            dx += event.deltaX
            dy += event.deltaY
            Glass.nothing.set()
        case .rightMouseDragged: target?.rightMouseDragged(with: event)
        case .leftMouseDown: target?.mouseDown(with: event)
        case .leftMouseUp: target?.mouseUp(with: event)
        case .otherMouseDown: target?.otherMouseDown(with: event)
        case .scrollWheel: target?.scrollWheel(with: event)
        default: super.sendEvent(event)
        }
    }

    // See-through, and no arrow over it
    private final class Glass: NSView {
        static let nothing = NSCursor(image: NSImage(size: NSSize(width: 16, height: 16)), hotSpot: .zero)

        override init(frame: NSRect) {
            super.init(frame: frame)
            // Movements arrive even should the panel not get the keys
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        }

        required init?(coder: NSCoder) { nil }

        override func resetCursorRects() { addCursorRect(bounds, cursor: Self.nothing) }
    }
}

// MARK: - A shortcut that works in every app

// ⌃⌥V: the panel, from wherever one is working
final class HotKey {
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void

    init?(keyCode: Int, modifiers: Int, action: @escaping () -> Void) {
        self.action = action
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard InstallEventHandler(GetApplicationEventTarget(), { _, _, me in
            guard let me else { return noErr }
            Unmanaged<HotKey>.fromOpaque(me).takeUnretainedValue().action()
            return noErr
        }, 1, &pressed, me, &handler) == noErr,
            RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), EventHotKeyID(signature: 0x56525044, id: 1),
                                GetApplicationEventTarget(), 0, &key) == noErr else { return nil }
    }

    deinit {
        if let key { UnregisterEventHotKey(key) }
        if let handler { RemoveEventHandler(handler) }
    }
}
