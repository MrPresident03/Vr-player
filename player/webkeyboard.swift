// A keyboard over the lower part of a web page, for typing with the mouse while
// the headset is on. It comes up when a text field is clicked and goes away with
// Enter, its own ⌄ key, or the first key pressed on the real keyboard.
//
// What it types goes to whatever has the focus (the page or the address field)
// as ordinary key events; it neither reads nor keeps anything.
import AppKit

final class WebKeyboard: NSView {
    enum Key: Equatable {
        case text(Character)
        case shift, symbols, space, delete, enter, left, right, hide
        case word(String) // ".com"
    }

    static let height: CGFloat = 336

    // The key, and for characters what they are with Shift
    var onKey: ((Key) -> Void)?

    private(set) var shifted = false
    private var showsSymbols = false
    private var keys: [(key: Key, rect: CGRect)] = []
    private var hovered: Int? { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var pressed: (index: Int, since: Double, last: Double)?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layOut()
    }

    required init?(coder: NSCoder) { nil }

    private func layOut() {
        keys.removeAll()
        let gap = 8.0, rowH = 58.0
        let unit = (Double(bounds.width) - 24 - 11 * gap) / 12 // twelve to a row
        func y(_ row: Int) -> Double { 12 + Double(row) * (rowH + gap) }
        func place(_ key: Key, _ column: Double, _ row: Int, span: Double = 1) {
            keys.append((key, CGRect(x: 12 + column * (unit + gap), y: y(row),
                                     width: unit * span + gap * (span - 1), height: rowH)))
        }
        let rows = showsSymbols ? KeyCodes.symbols : KeyCodes.letters
        // The rows start a little further in each time, as on a real keyboard
        let indent = [0, 0, 0.25, 1.25]
        for (row, line) in rows.enumerated() {
            for (i, character) in line.enumerated() { place(.text(character), indent[row] + Double(i), row) }
        }
        place(.delete, 11, 0)
        place(.enter, 10.25, 2, span: 1.75)
        place(.shift, 0, 3, span: 1.25)
        place(.word(".com"), 11, 1)
        place(.symbols, 0, 4, span: 1.5)
        place(.text("/"), 1.5, 4)
        place(.space, 2.5, 4, span: 5.5)
        place(.left, 8, 4)
        place(.right, 9, 4)
        place(.hide, 10, 4, span: 2)
        hovered = nil
        needsDisplay = true
    }

    // MARK: The headset's mouse

    // In this view's own coordinates; nil — not over the keyboard
    func hover(_ point: CGPoint?) {
        hovered = point.flatMap { p in keys.firstIndex { $0.rect.insetBy(dx: -4, dy: -4).contains(p) } }
    }

    func press() {
        guard let hovered else { return }
        let now = CACurrentMediaTime()
        pressed = (hovered, now, now)
        needsDisplay = true
        act(keys[hovered].key)
    }

    func release() {
        guard pressed != nil else { return }
        pressed = nil
        needsDisplay = true
    }

    // Once a frame: ⌫ and the arrows repeat while held
    func update() {
        guard let pressed, keys.indices.contains(pressed.index) else { return }
        let key = keys[pressed.index].key, now = CACurrentMediaTime()
        guard [.delete, .left, .right].contains(key), now - pressed.since > 0.45, now - pressed.last > 0.06 else { return }
        self.pressed?.last = now
        onKey?(key)
    }

    private func act(_ key: Key) {
        switch key {
        case .shift:
            shifted.toggle()
            needsDisplay = true
        case .symbols:
            showsSymbols.toggle()
            shifted = false
            pressed = nil
            layOut()
        case .text(let character):
            onKey?(.text(shifted ? Character(character.uppercased()) : character))
            // One capital at a time
            if shifted, character.isLetter {
                shifted = false
                needsDisplay = true
            }
        default:
            onKey?(key)
        }
    }

    // As it is when it comes up
    func reset() {
        pressed = nil
        shifted = false
        if showsSymbols {
            showsSymbols = false
            layOut()
        }
    }

    // For the automated checks: the middle of a key
    func middle(of key: Key) -> CGPoint? {
        keys.first { $0.key == key }.map { CGPoint(x: $0.rect.midX, y: $0.rect.midY) }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.09, alpha: 1).setFill()
        bounds.fill()
        for (i, item) in keys.enumerated() {
            var fill = NSColor(white: 0.24, alpha: 1)
            var title = ""
            switch item.key {
            case .text(let c): title = shifted ? c.uppercased() : String(c)
            case .word(let word): title = word
            case .space: title = "space"
            case .shift: title = "⇧"; if shifted { fill = NSColor(white: 0.62, alpha: 1) }
            case .symbols: title = showsSymbols ? "abc" : "#+="
            case .delete: title = "⌫"
            case .enter: title = "⏎"; fill = NSColor(red: 0.30, green: 0.36, blue: 0.85, alpha: 1)
            case .left: title = "◀"
            case .right: title = "▶"
            case .hide: title = "⌄"
            }
            if case .text = item.key {} else if fill == NSColor(white: 0.24, alpha: 1) { fill = NSColor(white: 0.17, alpha: 1) }
            if pressed?.index == i {
                fill = NSColor(red: 0.55, green: 0.62, blue: 1, alpha: 1)
            } else if hovered == i {
                fill = NSColor(red: 0.36, green: 0.42, blue: 0.95, alpha: 1)
            }
            fill.setFill()
            NSBezierPath(roundedRect: item.rect, xRadius: 10, yRadius: 10).fill()
            let text = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: title.count > 1 ? 21 : 28, weight: .medium), .foregroundColor: NSColor.white])
            let size = text.size()
            text.draw(at: CGPoint(x: item.rect.midX - size.width / 2, y: item.rect.midY - size.height / 2))
        }
    }
}
