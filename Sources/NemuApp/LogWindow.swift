import AppKit
import NemuCore

/// Live tail of an instance's engine log.
final class LogWindowController: NSWindowController, NSWindowDelegate {
    private let logURL: URL
    private let textView = NSTextView()
    private var timer: Timer?
    private var lastSize: UInt64 = 0
    var onClose: (() -> Void)?

    init(instance: Instance) {
        logURL = instance.logFile
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 460),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "Logs — \(instance.name)"
        window.center()
        super.init(window: window)
        window.delegate = self

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = true
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.autoresizingMask = [.width]
        scroll.documentView = textView

        let content = NSView()
        content.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window.contentView = content

        loadTail()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.loadTail()
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(instance: Instance) {
        window?.title = "Logs — \(instance.name)"
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        onClose?()
    }

    deinit {
        timer?.invalidate()
    }

    private func loadTail() {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: logURL.path),
              let size = attrs[.size] as? UInt64 else { return }
        guard size != lastSize else { return }
        lastSize = size
        let cap: UInt64 = 256 * 1024
        let start = size > cap ? size - cap : 0
        guard let handle = try? FileHandle(forReadingFrom: logURL) else { return }
        defer { try? handle.close() }
        try? handle.seek(toOffset: start)
        let data = (try? handle.readToEnd()) ?? Data()
        guard var text = String(data: data, encoding: .utf8) else { return }
        if start > 0, let nl = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: nl)...])
        }
        let atBottom = isScrolledToBottom()
        textView.string = text
        if atBottom { textView.scrollToEndOfDocument(nil) }
    }

    private func isScrolledToBottom() -> Bool {
        guard let scroll = textView.enclosingScrollView else { return true }
        let visible = scroll.contentView.bounds
        let total = textView.frame.height
        return visible.maxY >= total - 24
    }
}
