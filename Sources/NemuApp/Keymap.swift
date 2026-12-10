import AppKit
import NemuCore

/// Keyboard-to-touch mapping for games that only accept touches.
/// Coordinates are normalized to the guest display with a top-left origin.
struct Keymap: Codable, Equatable {
    struct Stick: Codable, Equatable {
        var x: Double
        var y: Double
        var radius: Double
        var up: String
        var down: String
        var left: String
        var right: String

        init(x: Double = 0.10, y: Double = 0.72, radius: Double = 0.075,
             up: String = "w", down: String = "s", left: String = "a", right: String = "d") {
            self.x = x
            self.y = y
            self.radius = radius
            self.up = up
            self.down = down
            self.left = left
            self.right = right
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                x: try c.decodeIfPresent(Double.self, forKey: .x) ?? 0.10,
                y: try c.decodeIfPresent(Double.self, forKey: .y) ?? 0.72,
                radius: try c.decodeIfPresent(Double.self, forKey: .radius) ?? 0.075,
                up: try c.decodeIfPresent(String.self, forKey: .up) ?? "w",
                down: try c.decodeIfPresent(String.self, forKey: .down) ?? "s",
                left: try c.decodeIfPresent(String.self, forKey: .left) ?? "a",
                right: try c.decodeIfPresent(String.self, forKey: .right) ?? "d"
            )
        }
    }

    struct Button: Codable, Equatable {
        var label: String
        var key: String
        var x: Double
        var y: Double
        var radius: Double

        init(label: String, key: String, x: Double, y: Double, radius: Double = 0.05) {
            self.label = label
            self.key = key
            self.x = x
            self.y = y
            self.radius = radius
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let label = try c.decodeIfPresent(String.self, forKey: .label) ?? "?"
            self.init(
                label: label,
                key: try c.decodeIfPresent(String.self, forKey: .key) ?? label.lowercased(),
                x: try c.decodeIfPresent(Double.self, forKey: .x) ?? 0.5,
                y: try c.decodeIfPresent(Double.self, forKey: .y) ?? 0.5,
                radius: try c.decodeIfPresent(Double.self, forKey: .radius) ?? 0.05
            )
        }
    }

    var stick: Stick?
    var buttons: [Button]
    /// Mouse button or wheel direction -> key used by stick/buttons, e.g. "right": "j".
    var mouse: [String: String]

    init(stick: Stick? = Stick(), buttons: [Button] = [
        Button(label: "Attack", key: "j", x: 0.88, y: 0.30, radius: 0.05),
        Button(label: "Jump", key: "space", x: 0.72, y: 0.20, radius: 0.045),
    ], mouse: [String: String] = [:]) {
        self.stick = stick
        self.buttons = buttons
        self.mouse = mouse
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.stick = try c.decodeIfPresent(Stick.self, forKey: .stick)
        self.buttons = try c.decodeIfPresent([Button].self, forKey: .buttons) ?? Keymap().buttons
        self.mouse = try c.decodeIfPresent([String: String].self, forKey: .mouse) ?? [:]
    }

    static func load(for avd: String) -> Keymap {
        let url = NemuPaths.keymapFile(avd)
        guard let data = try? Data(contentsOf: url),
              let map = try? JSONDecoder().decode(Keymap.self, from: data) else {
            return Keymap()
        }
        return map
    }

    func save(for avd: String) {
        let url = NemuPaths.keymapFile(avd)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        do {
            try data.write(to: url)
            if ProcessInfo.processInfo.environment["NEMU_INPUT_DEBUG"] != nil {
                FileHandle.standardError.write(("keymap saved \(url.path)\n").data(using: .utf8)!)
            }
        } catch {
            FileHandle.standardError.write(("keymap save failed \(error)\n").data(using: .utf8)!)
        }
    }

    /// Key name used by mappings: lowercased characters, or a few named keys.
    static func keyName(for event: NSEvent) -> String? {
        switch event.keyCode {
        case 36: return "return"
        case 48: return "tab"
        case 49: return "space"
        case 51: return "delete"
        case 53: return "esc"
        case 55, 54: return "cmd"
        case 56, 60: return "shift"
        case 58, 61: return "alt"
        case 59, 62: return "ctrl"
        case 123: return "left"
        case 124: return "right"
        case 125: return "down"
        case 126: return "up"
        default:
            guard let chars = event.charactersIgnoringModifiers?.lowercased(),
                  !chars.isEmpty else { return nil }
            return chars
        }
    }
}

/// Editor overlay: draws the mapped controls and lets the mouse drag them.
final class KeymapOverlay: NSView {
    var keymap: Keymap {
        didSet { needsDisplay = true }
    }
    var onChange: (() -> Void)?

    private enum Target: Equatable {
        case stick
        case button(Int)
    }
    private var dragTarget: Target?

    init(keymap: Keymap) {
        self.keymap = keymap
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { false }

    private func points(_ x: Double, _ y: Double) -> NSPoint {
        NSPoint(x: x * bounds.width, y: (1 - y) * bounds.height)
    }

    private func radius(_ r: Double) -> CGFloat {
        r * min(bounds.width, bounds.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 0, bounds.height > 0, !isHidden else { return }

        let banner = "Keymap · drag · right/middle-click binds mouse · ⌘K to close"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (banner as NSString).size(withAttributes: attrs)
        let bannerRect = NSRect(x: (bounds.width - size.width) / 2 - 10,
                                y: bounds.height - size.height - 20,
                                width: size.width + 20, height: size.height + 8)
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: bannerRect, xRadius: 6, yRadius: 6).fill()
        (banner as NSString).draw(at: NSPoint(x: bannerRect.minX + 10, y: bannerRect.minY + 4),
                                  withAttributes: attrs)

        if let stick = keymap.stick {
            let center = points(stick.x, stick.y)
            let r = radius(stick.radius)
            let circle = NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r,
                                                     width: r * 2, height: r * 2))
            NSColor.systemBlue.withAlphaComponent(0.22).setFill()
            circle.fill()
            NSColor.white.withAlphaComponent(0.9).setStroke()
            circle.lineWidth = 1.5
            circle.stroke()

            let knob = NSBezierPath(ovalIn: NSRect(x: center.x - 10, y: center.y - 10,
                                                   width: 20, height: 20))
            NSColor.white.withAlphaComponent(0.85).setFill()
            knob.fill()
            drawLabel("WASD", at: NSPoint(x: center.x, y: center.y - r - 16))
        }

        for (index, button) in keymap.buttons.enumerated() {
            let center = points(button.x, button.y)
            let r = radius(button.radius)
            let circle = NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r,
                                                     width: r * 2, height: r * 2))
            let active = dragTarget == .button(index)
            (active ? NSColor.systemOrange : NSColor.systemGreen).withAlphaComponent(0.28).setFill()
            circle.fill()
            NSColor.white.withAlphaComponent(0.9).setStroke()
            circle.lineWidth = 1.5
            circle.stroke()
            drawLabel(button.label, at: NSPoint(x: center.x, y: center.y - 6))
            let codes = mouseCodes(for: button.key)
            if !codes.isEmpty {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 10, weight: .bold),
                    .foregroundColor: NSColor.systemOrange,
                ]
                (codes as NSString).draw(at: NSPoint(x: center.x + r * 0.6, y: center.y + r * 0.6),
                                         withAttributes: attrs)
            }
        }
    }

    private func mouseCodes(for key: String) -> String {
        let codes: [(String, String)] = [
            ("right", "R"), ("middle", "M"), ("back", "B"),
            ("forward", "F"), ("scrollUp", "↑"), ("scrollDown", "↓"),
        ]
        return codes.compactMap { keymap.mouse[$0.0] == key ? $0.1 : nil }.joined(separator: " ")
    }

    private func bindMouseButton(_ name: String, at p: NSPoint) {
        guard case .button(let index)? = target(at: p) else {
            if ProcessInfo.processInfo.environment["NEMU_INPUT_DEBUG"] != nil {
                FileHandle.standardError.write("mouse bind \(name): no control at \(p)\n".data(using: .utf8)!)
            }
            return
        }
        let key = keymap.buttons[index].key
        if keymap.mouse[name] == key {
            keymap.mouse.removeValue(forKey: name)
        } else {
            keymap.mouse[name] = key
        }
        if ProcessInfo.processInfo.environment["NEMU_INPUT_DEBUG"] != nil {
            FileHandle.standardError.write("mouse bind \(name) -> \(key)\n".data(using: .utf8)!)
        }
        onChange?()
        needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        bindMouseButton("right", at: convert(event.locationInWindow, from: nil))
    }

    override func otherMouseDown(with event: NSEvent) {
        let name: String?
        switch event.buttonNumber {
        case 2: name = "middle"
        case 3: name = "back"
        case 4: name = "forward"
        default: name = nil
        }
        if let name {
            bindMouseButton(name, at: convert(event.locationInWindow, from: nil))
        } else {
            super.otherMouseDown(with: event)
        }
    }

    private func drawLabel(_ text: String, at point: NSPoint) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: point.x - size.width / 2, y: point.y),
                                withAttributes: attrs)
    }

    private func target(at p: NSPoint) -> Target? {
        if let stick = keymap.stick {
            let center = points(stick.x, stick.y)
            let r = max(radius(stick.radius), 12)
            if hypot(p.x - center.x, p.y - center.y) <= r { return .stick }
        }
        for (index, button) in keymap.buttons.enumerated() {
            let center = points(button.x, button.y)
            let r = max(radius(button.radius), 12)
            if hypot(p.x - center.x, p.y - center.y) <= r { return .button(index) }
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        dragTarget = target(at: convert(event.locationInWindow, from: nil))
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragTarget, bounds.width > 0, bounds.height > 0 else { return }
        let p = convert(event.locationInWindow, from: nil)
        let x = min(max(Double(p.x / bounds.width), 0.02), 0.98)
        let y = min(max(Double(1 - p.y / bounds.height), 0.02), 0.98)
        switch dragTarget {
        case .stick:
            keymap.stick?.x = x
            keymap.stick?.y = y
        case .button(let index):
            keymap.buttons[index].x = x
            keymap.buttons[index].y = y
        }
        onChange?()
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        dragTarget = nil
        onChange?()
        needsDisplay = true
    }
}
