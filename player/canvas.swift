// How the headset's panel is drawn.
//
// A page is built anew whenever something on it changes: Canvas notes its shapes
// and what can be clicked (main thread, a fraction of a millisecond). Painter
// then draws the shapes into a texture on a thread of its own, so that however
// much there is on a page, the headset's picture doesn't wait for it.
//
// Coordinates are points, y down. One point is 1/1000 of the distance to the
// panel, about one pixel of the headset. Nothing smaller than 15 is readable.
import AppKit
import Metal

enum Ink {
    static func white(_ alpha: CGFloat) -> CGColor { CGColor(red: 1, green: 1, blue: 1, alpha: alpha) }
    static let text = white(0.96), dim = white(0.62), faint = white(0.42)
    static let dark = CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1) // on white
    static let accent = CGColor(red: 1, green: 0.56, blue: 0.36, alpha: 1)
    static let rest = white(0.10), hover = white(0.20), track = white(0.20)
}

extension NSColor {
    static let panelAccent = NSColor(cgColor: Ink.accent) ?? .orange
}

enum Shape {
    case glass(CGRect, radius: CGFloat)
    case toast(CGRect)
    case fill(CGRect, radius: CGFloat, CGColor)
    case ring(CGRect, radius: CGFloat, width: CGFloat, CGColor)
    // Covers the rectangle, cutting off what sticks out; part: of the picture, in its pixels
    case picture(CGImage, CGRect, radius: CGFloat, part: CGRect?)
    // Darker towards the bottom, for text on a picture
    case shade(CGRect, radius: CGFloat)
    case text(String, CGRect, size: CGFloat, weight: NSFont.Weight, CGColor, NSTextAlignment)
    case symbol(String, CGPoint, size: CGFloat, weight: NSFont.Weight, CGColor)
    case clip(CGRect, radius: CGFloat)
    case unclip
}

final class Canvas {
    static let size = CGSize(width: 1280, height: 860)

    enum Action {
        case press(() -> Void)
        case slide(Slider, track: CGRect)
        case timeline(track: CGRect)
    }
    enum Slider {
        case volume, size, distance, height, side, zoom, depth, sharpness, brightness, light, lens
        case deskSize, deskDistance, deskHeight, deskBend
    }
    struct Hit {
        let rect: CGRect
        let action: Action
    }

    private(set) var shapes: [Shape] = []
    private(set) var hits: [Hit] = []
    // Windows on the page: a click beside them closes the panel
    private(set) var windows: [CGRect] = []
    private let pointer: CGPoint?
    private var clips: [CGRect] = []

    // pointer: nil — not on the panel
    init(pointer: CGPoint?) { self.pointer = pointer }

    // MARK: Shapes

    func add(_ shape: Shape) { shapes.append(shape) }

    func glass(_ rect: CGRect, radius: CGFloat = 40) {
        windows.append(rect)
        add(.glass(rect, radius: radius))
    }

    func text(_ string: String, _ rect: CGRect, size: CGFloat = 19, weight: NSFont.Weight = .medium,
              color: CGColor = Ink.text, align: NSTextAlignment = .left) {
        add(.text(string, rect, size: size, weight: weight, color, align))
    }

    func symbol(_ name: String, at point: CGPoint, size: CGFloat = 24, weight: NSFont.Weight = .medium,
                color: CGColor = Ink.text) {
        add(.symbol(name, point, size: size, weight: weight, color))
    }

    // Inside it only, until the end of `body`
    func clipped(to rect: CGRect, radius: CGFloat = 0, _ body: () -> Void) {
        add(.clip(rect, radius: radius))
        clips.append(clips.last.map { $0.intersection(rect) } ?? rect)
        body()
        clips.removeLast()
        add(.unclip)
    }

    // MARK: What can be clicked

    func isOver(_ rect: CGRect) -> Bool {
        guard let pointer, rect.contains(pointer) else { return false }
        return clips.last?.contains(pointer) ?? true
    }

    func hit(_ rect: CGRect, _ action: Action) {
        let seen = clips.last.map { $0.intersection(rect) } ?? rect
        if !seen.isEmpty { hits.append(Hit(rect: seen, action: action)) }
    }

    func press(_ rect: CGRect, _ action: @escaping () -> Void) { hit(rect, .press(action)) }

    enum Look { case plain, quiet, selected, main }

    // A pill, or a circle with only a symbol in it
    func button(_ rect: CGRect, symbol name: String? = nil, _ title: String? = nil, look: Look = .plain,
                size: CGFloat = 18, enabled: Bool = true, action: @escaping () -> Void) {
        let over = enabled && isOver(rect)
        let back: CGColor?, front: CGColor
        switch look {
        case .plain: (back, front) = (over ? Ink.hover : Ink.rest, Ink.text)
        case .quiet: (back, front) = (over ? Ink.hover : nil, Ink.text)
        case .selected: (back, front) = (over ? Ink.white(0.30) : Ink.white(0.22), Ink.text)
        case .main: (back, front) = (over ? Ink.white(1) : Ink.white(0.93), Ink.dark)
        }
        if let back { add(.fill(rect, radius: rect.height / 2, back)) }
        let color = enabled ? front : Ink.white(0.28)
        switch (name, title) {
        case (let name?, nil):
            symbol(name, at: CGPoint(x: rect.midX, y: rect.midY), size: size * 1.35, color: color)
        case (let name?, let title?):
            let width = Painter.width(title, size: size, weight: .semibold), icon = size * 1.25, gap = 9.0
            let x = rect.midX - (width + icon + gap) / 2
            symbol(name, at: CGPoint(x: x + icon / 2, y: rect.midY), size: size * 1.05, weight: .semibold, color: color)
            text(title, CGRect(x: x + icon + gap, y: rect.minY, width: rect.maxX - x - icon - gap - 6, height: rect.height),
                 size: size, weight: .semibold, color: color)
        case (nil, let title?):
            text(title, rect.insetBy(dx: 10, dy: 0), size: size, weight: .semibold, color: color, align: .center)
        case (nil, nil): break
        }
        if enabled { press(rect, action) }
    }

    // As wide as its title needs; returns where it is
    @discardableResult
    func pill(right x: CGFloat, y: CGFloat, height: CGFloat = 50, symbol name: String? = nil, _ title: String, look: Look = .plain,
              size: CGFloat = 18, action: @escaping () -> Void) -> CGRect {
        let width = Painter.width(title, size: size, weight: .semibold) + (name == nil ? 0 : size * 1.25 + 9) + 42
        let rect = CGRect(x: x - width, y: y, width: width, height: height)
        button(rect, symbol: name, title, look: look, size: size, action: action)
        return rect
    }

    func round(_ name: String, at middle: CGPoint, diameter: CGFloat = 56, look: Look = .quiet, size: CGFloat = 19,
               enabled: Bool = true, action: @escaping () -> Void) {
        button(CGRect(x: middle.x - diameter / 2, y: middle.y - diameter / 2, width: diameter, height: diameter),
               symbol: name, look: look, size: size, enabled: enabled, action: action)
    }

    // part: 0…1. held: being dragged
    func track(_ track: CGRect, part: Double, held: Bool, over: Bool) {
        let thick = held || over ? track.height + 3 : track.height
        let bar = CGRect(x: track.minX, y: track.midY - thick / 2, width: track.width, height: thick)
        add(.fill(bar, radius: thick / 2, Ink.track))
        let x = track.minX + track.width * max(0, min(1, part))
        if x > track.minX + thick / 2 {
            add(.fill(CGRect(x: bar.minX, y: bar.minY, width: x - bar.minX, height: thick), radius: thick / 2, Ink.accent))
        }
        let knob: CGFloat = held || over ? 28 : 24
        add(.fill(CGRect(x: x - knob / 2, y: track.midY - knob / 2, width: knob, height: knob), radius: knob / 2, Ink.white(1)))
    }

    func slider(_ rect: CGRect, _ title: String, _ slider: Slider, reading: (part: Double, text: String), held: Bool,
                label: CGFloat = 118, value: CGFloat = 70) {
        let line = CGRect(x: rect.minX + label, y: rect.midY - 5, width: rect.width - label - value, height: 10)
        let over = isOver(rect)
        text(title, CGRect(x: rect.minX, y: rect.minY, width: label - 8, height: rect.height), size: 18)
        track(line, part: reading.part, held: held, over: over)
        text(reading.text, CGRect(x: rect.maxX - value, y: rect.minY, width: value, height: rect.height), size: 18,
             color: Ink.dim, align: .right)
        hit(CGRect(x: line.minX - 20, y: rect.minY, width: line.width + 40, height: rect.height), .slide(slider, track: line))
    }

    // One of several
    func choice(_ rect: CGRect, _ options: [(title: String, selected: Bool, action: () -> Void)], size: CGFloat = 17) {
        add(.fill(rect, radius: rect.height / 2, Ink.white(0.08)))
        let widths = options.map { Painter.width($0.title, size: size, weight: .semibold) }
        // What is left over is shared out evenly
        let spare = (rect.width - 10 - widths.reduce(0, +)) / CGFloat(max(1, options.count))
        var x = rect.minX + 5
        for (option, width) in zip(options, widths) {
            let cell = CGRect(x: x, y: rect.minY + 5, width: width + spare, height: rect.height - 10)
            x = cell.maxX
            let over = isOver(cell)
            if option.selected || over {
                add(.fill(cell, radius: cell.height / 2, option.selected ? Ink.white(0.95) : Ink.white(0.14)))
            }
            text(option.title, cell, size: size, weight: .semibold, color: option.selected ? Ink.dark : Ink.white(0.8), align: .center)
            press(cell, option.action)
        }
    }

    func toggle(_ rect: CGRect, _ title: String, on: Bool, action: @escaping () -> Void) {
        text(title, CGRect(x: rect.minX, y: rect.minY, width: rect.width - 84, height: rect.height), size: 18)
        let box = CGRect(x: rect.maxX - 66, y: rect.midY - 18, width: 66, height: 36), over = isOver(rect)
        add(.fill(box, radius: 18, on ? Ink.accent : over ? Ink.white(0.28) : Ink.white(0.18)))
        add(.fill(CGRect(x: on ? box.maxX - 33 : box.minX + 3, y: box.minY + 3, width: 30, height: 30), radius: 15, Ink.white(1)))
        press(rect, action)
    }
}

// MARK: - Painter

final class Painter {
    static let scale: CGFloat = 1.5

    // The newest finished picture (main thread)
    private(set) var texture: MTLTexture?
    // What it is a picture of: the panel, or only a plate
    private(set) var showsPanel = false
    private let device: MTLDevice
    private let commands: MTLCommandQueue? // its own: the frames don't wait for it
    private let work = DispatchQueue(label: "panel", qos: .userInteractive)

    private let lock = NSLock()
    private var next: (shapes: [Shape], panel: Bool)?
    private var busy = false

    // On the work queue only
    private var textures: [MTLTexture] = []
    private var turn = 0
    private var glasses: [String: CGImage] = [:]
    private var symbols: [String: CGImage] = [:]
    private lazy var context: CGContext? = Self.makeContext(Canvas.size)

    init(device: MTLDevice) {
        self.device = device
        commands = device.makeCommandQueue()
    }

    // Only the newest is drawn, should they come faster than that goes
    func paint(_ shapes: [Shape], panel: Bool) {
        lock.lock()
        next = (shapes, panel)
        let idle = !busy
        busy = true
        lock.unlock()
        if idle { work.async { [self] in run() } }
    }

    private func run() {
        while true {
            lock.lock()
            guard let wanted = next else {
                busy = false
                lock.unlock()
                return
            }
            next = nil
            lock.unlock()
            guard let context, let done = upload(draw(wanted.shapes, in: context)) else { continue }
            DispatchQueue.main.async { (self.texture, self.showsPanel) = (done, wanted.panel) }
        }
    }

    // A picture of a page, for the automated checks. Blocks
    func image(of shapes: [Shape]) -> CGImage? {
        work.sync { context.flatMap { draw(shapes, in: $0).makeImage() } }
    }

    private static func makeContext(_ size: CGSize) -> CGContext? {
        let width = Int((size.width * scale).rounded(.up)), height = Int((size.height * scale).rounded(.up))
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    private func upload(_ context: CGContext) -> MTLTexture? {
        // In turn: the headset's picture may still be using the last ones
        if textures.isEmpty {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: context.width,
                                                             height: context.height, mipmapped: true)
            d.usage = [.shaderRead]
            d.storageMode = .shared
            textures = (0..<3).compactMap { _ in device.makeTexture(descriptor: d) }
        }
        guard !textures.isEmpty, let data = context.data else { return nil }
        turn = (turn + 1) % textures.count
        let texture = textures[turn]
        texture.replace(region: MTLRegionMake2D(0, 0, context.width, context.height), mipmapLevel: 0,
                        withBytes: data, bytesPerRow: context.bytesPerRow)
        guard let buffer = commands?.makeCommandBuffer(), let blit = buffer.makeBlitCommandEncoder() else { return nil }
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        return texture
    }

    // MARK: Drawing

    @discardableResult
    private func draw(_ shapes: [Shape], in context: CGContext) -> CGContext {
        context.saveGState()
        defer { context.restoreGState() }
        context.clear(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.scaleBy(x: Self.scale, y: Self.scale)
        context.interpolationQuality = .medium
        let height = CGFloat(context.height) / Self.scale
        // CoreGraphics counts from the bottom
        func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: height - r.maxY, width: r.width, height: r.height) }

        for shape in shapes {
            switch shape {
            case .glass(let rect, let radius):
                // Its shadow reaches beyond it
                if let image = glass(rect.size, radius: radius) {
                    context.draw(image, in: flip(rect.insetBy(dx: -Self.shadow, dy: -Self.shadow)))
                }
            case .toast(let rect):
                context.addPath(Self.outline(flip(rect), rect.height / 2))
                context.setFillColor(CGColor(red: 0.09, green: 0.10, blue: 0.13, alpha: 0.86))
                context.fillPath()
                context.addPath(Self.outline(flip(rect).insetBy(dx: 0.6, dy: 0.6), rect.height / 2))
                context.setStrokeColor(Ink.white(0.16))
                context.setLineWidth(1.2)
                context.strokePath()
            case .fill(let rect, let radius, let color):
                context.setFillColor(color)
                context.addPath(Self.outline(flip(rect), radius))
                context.fillPath()
            case .ring(let rect, let radius, let width, let color):
                context.setStrokeColor(color)
                context.setLineWidth(width)
                context.addPath(Self.outline(flip(rect).insetBy(dx: -width / 2, dy: -width / 2), radius + width / 2))
                context.strokePath()
            case .picture(let image, let rect, let radius, let part):
                guard let shown = part.flatMap({ image.cropping(to: $0) }) ?? (part == nil ? image : nil),
                      shown.width > 0, shown.height > 0 else { continue }
                let place = flip(rect), scale = max(place.width / CGFloat(shown.width), place.height / CGFloat(shown.height))
                let size = CGSize(width: CGFloat(shown.width) * scale, height: CGFloat(shown.height) * scale)
                context.saveGState()
                context.addPath(Self.outline(place, radius))
                context.clip()
                context.draw(shown, in: CGRect(x: place.midX - size.width / 2, y: place.midY - size.height / 2,
                                               width: size.width, height: size.height))
                context.restoreGState()
            case .shade(let rect, let radius):
                let place = flip(rect)
                context.saveGState()
                context.addPath(Self.outline(place, radius))
                context.clip()
                gradient(context, [CGColor(gray: 0, alpha: 0.66), CGColor(gray: 0, alpha: 0)],
                         from: place.minY, to: place.minY + place.height * 0.55, x: place.midX)
                context.restoreGState()
            case .text(let string, let rect, let size, let weight, let color, let align):
                text(string, in: flip(rect), size: size, weight: weight, color: color, align: align, context)
            case .symbol(let name, let middle, let size, let weight, let color):
                guard let image = symbol(name, size: size, weight: weight, color: color) else { continue }
                let w = CGFloat(image.width) / Self.scale, h = CGFloat(image.height) / Self.scale
                context.draw(image, in: CGRect(x: middle.x - w / 2, y: height - middle.y - h / 2, width: w, height: h))
            case .clip(let rect, let radius):
                context.saveGState()
                context.addPath(Self.outline(flip(rect), radius))
                context.clip()
            case .unclip:
                context.restoreGState()
            }
        }
        return context
    }

    private static func outline(_ r: CGRect, _ radius: CGFloat) -> CGPath {
        let corner = max(0, min(radius, r.width / 2, r.height / 2))
        return CGPath(roundedRect: r, cornerWidth: corner, cornerHeight: corner, transform: nil)
    }

    private func gradient(_ context: CGContext, _ colors: [CGColor], from: CGFloat, to: CGFloat, x: CGFloat) {
        guard let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil) else { return }
        context.drawLinearGradient(g, start: CGPoint(x: x, y: from), end: CGPoint(x: x, y: to), options: [])
    }

    // Dark glass: the shader blurs what is behind it. Kept, as its soft shadow
    // takes longer to draw than everything else on a page
    private static let shadow: CGFloat = 44
    private func glass(_ size: CGSize, radius: CGFloat) -> CGImage? {
        let key = "\(Int(size.width))x\(Int(size.height))r\(Int(radius))"
        if let made = glasses[key] { return made }
        let edge = Self.shadow
        guard let context = Self.makeContext(CGSize(width: size.width + 2 * edge, height: size.height + 2 * edge)) else { return nil }
        context.scaleBy(x: Self.scale, y: Self.scale)
        let rect = CGRect(x: edge, y: edge, width: size.width, height: size.height), shape = Self.outline(rect, radius)

        // The shadow alone: only outside the glass
        context.saveGState()
        context.addRect(CGRect(x: 0, y: 0, width: size.width + 2 * edge, height: size.height + 2 * edge))
        context.addPath(shape)
        context.clip(using: .evenOdd)
        context.setShadow(offset: CGSize(width: 0, height: -8 * Self.scale), blur: 34 * Self.scale, color: CGColor(gray: 0, alpha: 0.42))
        context.addPath(shape)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fillPath()
        context.restoreGState()

        context.saveGState()
        context.addPath(shape)
        context.clip()
        gradient(context, [CGColor(red: 0.095, green: 0.105, blue: 0.135, alpha: 0.76),
                           CGColor(red: 0.155, green: 0.170, blue: 0.210, alpha: 0.70)], from: rect.minY, to: rect.maxY, x: rect.midX)
        // Light catches its edge, most of all at the top
        context.addPath(Self.outline(rect.insetBy(dx: 0.7, dy: 0.7), radius - 0.7))
        context.setLineWidth(1.4)
        context.replacePathWithStrokedPath()
        context.clip()
        gradient(context, [Ink.white(0.08), Ink.white(0.12), Ink.white(0.34)], from: rect.minY, to: rect.maxY, x: rect.midX)
        context.restoreGState()

        let image = context.makeImage()
        if glasses.count > 24 { glasses.removeAll() } // lists of changing height
        glasses[key] = image
        return image
    }

    // MARK: Text

    private static func font(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        // Figures of one width: times and percentages don't jiggle
        NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
    }

    // Main thread only
    private static var widths: [String: CGFloat] = [:]
    static func width(_ string: String, size: CGFloat, weight: NSFont.Weight) -> CGFloat {
        let key = "\(size) \(weight.rawValue) \(string)"
        if let known = widths[key] { return known }
        let width = ceil(NSAttributedString(string: string, attributes: [.font: font(size, weight)]).size().width)
        if widths.count > 2000 { widths.removeAll() }
        widths[key] = width
        return width
    }

    private func text(_ string: String, in rect: CGRect, size: CGFloat, weight: NSFont.Weight, color: CGColor,
                      align: NSTextAlignment, _ context: CGContext) {
        guard !string.isEmpty, rect.width > 0 else { return }
        let font = Self.font(size, weight)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .init(kCTForegroundColorAttributeName as String): color]
        var line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
        var width = CTLineGetTypographicBounds(line, nil, nil, nil)
        if width > rect.width + 0.5 {
            let dots = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
            guard let cut = CTLineCreateTruncatedLine(line, rect.width, .end, dots) else { return }
            line = cut
            width = CTLineGetTypographicBounds(line, nil, nil, nil)
        }
        let x: CGFloat
        switch align {
        case .center: x = rect.midX - width / 2
        case .right: x = rect.maxX - width
        default: x = rect.minX
        }
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: x, y: rect.midY - font.capHeight / 2)
        CTLineDraw(line, context)
    }

    // MARK: Symbols

    private func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight, color: CGColor) -> CGImage? {
        let key = "\(name) \(size) \(weight.rawValue) \(color.components ?? [])"
        if let made = symbols[key] { return made }
        // (a few are wider than the others)
        let look = NSImage.SymbolConfiguration(pointSize: name.hasPrefix("mountain") ? size * 0.84 : size, weight: weight)
            .applying(.preferringMonochrome())
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(look) else {
            print("[panel] no symbol \(name)")
            return nil
        }
        guard let context = Self.makeContext(image.size) else { return nil }
        context.scaleBy(x: Self.scale, y: Self.scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: CGRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        // Its shape, in our colour
        context.setBlendMode(.sourceIn)
        context.setFillColor(color)
        context.fill(CGRect(origin: .zero, size: image.size))
        let made = context.makeImage()
        if symbols.count > 300 { symbols.removeAll() }
        symbols[key] = made
        return made
    }
}
