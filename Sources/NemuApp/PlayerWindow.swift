import AppKit
import Metal
import QuartzCore
import NemuCore
import NemuGRPC

/// Renders the emulator's gRPC frame stream and forwards mouse input as touch events.
final class PlayerWindowController: NSWindowController, NSWindowDelegate {
    private let instance: Instance
    private let surface = PlayerSurface()
    var onClose: (() -> Void)?
    private var link: EmulatorLink?
    private var fpsTimer: Timer?
    private var frames = 0
    private var fps = 0
    private var lastFrameAt: UInt64 = 0
    private var intervals: [Double] = []
    private let statsLock = NSLock()
    private let collectStats = ProcessInfo.processInfo.environment["NEMU_STREAM_STATS"] != nil
    private var activationObserver: NSObjectProtocol?
    private lazy var adb = Engine.adb(instance)
    private let rotationQueue = DispatchQueue(label: "nemu.player.rotation")
    private var rotationTick = 0
    private var lastFrameLog = Date.distantPast
    private var fullscreenButton: NSButton?
    private var hardwareBar: NSStackView?
    private var hardwareHideWork: DispatchWorkItem?
    private var inFullscreen = false
    private var landscapeOverride = false
    private var lastDisplaySize = (0, 0)

    init(instance: Instance) {
        self.instance = instance
        let display = Self.displaySize(Engine.adb(instance))
            ?? (width: instance.width, height: instance.height)
        lastDisplaySize = (display.width, display.height)
        let width: CGFloat = 400
        let height = (width * CGFloat(display.height) / CGFloat(max(display.width, 1))).rounded()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "\(instance.name) — Nemu"
        window.minSize = NSSize(width: 240, height: 120)
        window.center()
        super.init(window: window)
        window.delegate = self
        window.contentView = surface
        installFullscreenButton(on: window)
        installHardwareButtons(on: surface)
        surface.onMouseActivity = { [weak self] in self?.revealHardwareBar() }
        window.acceptsMouseMovedEvents = true
        surface.deviceWidth = instance.width
        surface.deviceHeight = instance.height
        surface.logicalWidth = display.width
        surface.logicalHeight = display.height
        surface.onToggleFullscreen = { [weak self] in self?.toggleFullscreen() }
        surface.isFullscreenActive = { [weak self] in
            self?.window?.styleMask.contains(.fullScreen) ?? false
        }

        guard let link = EmulatorLink(port: instance.grpcPort) else {
            surface.showMessage("gRPC unavailable")
            return
        }
        self.link = link
        surface.onTouch = { [weak link] x, y, pressure, identifier in
            link?.touch(x: x, y: y, pressure: pressure, identifier: identifier)
        }
        surface.onKey = { [weak link] code in
            link?.key(keyCode: code)
        }
        surface.keymap = Keymap.load(for: instance.avdName)
        surface.onSaveKeymap = { [weak self] in
            guard let self else { return }
            self.surface.keymap.save(for: self.instance.avdName)
        }
        // Keep each row a multiple of 256 bytes so the mmap region can be
        // viewed as a Metal texture without copying.
        // Multiples of 36 keep both the aspect-ratio height and the 16-byte
        // texture row stride exact for a 720x1600-class device.
        let widthCap = ProcessInfo.processInfo.environment["NEMU_STREAM_WIDTH"].flatMap { Int($0) } ?? 576
        // The request box follows the physical panel, not the logical display:
        // with no captured layer the engine can only post the composed panel
        // buffer, and stretching it into a landscape box would squash it.
        let streamWidth = max(36, min(instance.width, widthCap) / 36 * 36)
        let streamHeight = instance.height * streamWidth / max(instance.width, 1)
        surface.panelStreamSize = (streamWidth, streamHeight)
        link.start(width: streamWidth, height: streamHeight) { [weak self] frame in
            guard let self else { return }
            if ProcessInfo.processInfo.environment["NEMU_INPUT_DEBUG"] != nil,
               Date().timeIntervalSince(self.lastFrameLog) >= 1 {
                self.lastFrameLog = Date()
                FileHandle.standardError.write("stream frame=\(frame.width)x\(frame.height) rot=\(frame.rotation)\n".data(using: .utf8)!)
            }
            self.surface.submit(frame: frame)
            let now = DispatchTime.now().uptimeNanoseconds
            self.statsLock.lock()
            self.frames += 1
            if self.lastFrameAt != 0 {
                self.intervals.append(Double(now - self.lastFrameAt) / 1e6)
            }
            self.statsLock.unlock()
            self.lastFrameAt = now
        }

        fpsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            if let window = self.window, window.isKeyWindow,
               window.firstResponder !== self.surface {
                window.makeFirstResponder(self.surface)
            }
            self.rotationTick += 1
            if self.rotationTick % 3 == 0 {
                self.refreshDisplayRotation()
                self.refreshDisplaySize()
            }
            self.statsLock.lock()
            self.fps = self.frames
            self.frames = 0
            let sample = self.intervals
            self.intervals.removeAll(keepingCapacity: true)
            self.statsLock.unlock()
            if self.collectStats {
                if !sample.isEmpty {
                    let sorted = sample.sorted()
                    func pct(_ q: Double) -> Double {
                        sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
                    }
                    let jank = Double(sorted.filter { $0 > 25 }.count) / Double(sorted.count) * 100
                    let line = String(format: "STREAM %dx%d fps=%d p50=%.1f p95=%.1f p99=%.1f max=%.1f jank=%.0f%% n=%d\n",
                                      streamWidth, streamHeight, self.fps,
                                      pct(0.5), pct(0.95), pct(0.99), sorted.last ?? 0, jank, sorted.count)
                    FileHandle.standardError.write(line.data(using: .utf8)!)
                }
            }
            guard self.surface.hasFrame else { return }
            if self.fps > 0 {
                self.window?.title = "\(self.instance.name) — \(self.fps) fps"
            } else {
                self.window?.title = "\(self.instance.name) — idle"
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func installFullscreenButton(on window: NSWindow) {
        let button = NSButton()
        button.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right",
                               accessibilityDescription: "Fullscreen")
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.target = self
        button.action = #selector(toggleFullscreenAction)
        button.toolTip = "Fullscreen (⌃⌘F)"
        button.setAccessibilityLabel("Fullscreen")
        button.translatesAutoresizingMaskIntoConstraints = false
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 36, height: 28))
        holder.addSubview(button)
        NSLayoutConstraint.activate([
            button.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
            button.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: 24),
            button.heightAnchor.constraint(equalToConstant: 22),
        ])
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        accessory.view = holder
        window.addTitlebarAccessoryViewController(accessory)
        fullscreenButton = button
    }

    @objc private func toggleFullscreenAction() {
        toggleFullscreen()
    }

    private func updateFullscreenButton(_ fullscreen: Bool) {
        fullscreenButton?.image = NSImage(
            systemSymbolName: fullscreen ? "arrow.down.right.and.arrow.up.left"
                                         : "arrow.up.left.and.arrow.down.right",
            accessibilityDescription: fullscreen ? "Exit Fullscreen" : "Fullscreen")
        fullscreenButton?.setAccessibilityLabel(fullscreen ? "Exit Fullscreen" : "Fullscreen")
        fullscreenButton?.toolTip = fullscreen ? "Exit fullscreen (Esc)" : "Fullscreen (⌃⌘F)"
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        updateFullscreenButton(true)
        window?.makeFirstResponder(surface)
        inFullscreen = true
        hardwareHideWork?.cancel()
        hardwareHideWork = nil
        hardwareBar?.isHidden = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        updateFullscreenButton(false)
        window?.makeFirstResponder(surface)
        inFullscreen = false
        hardwareHideWork?.cancel()
        hardwareHideWork = nil
        hardwareBar?.isHidden = false
    }

    private func revealHardwareBar() {
        guard inFullscreen else {
            hardwareBar?.isHidden = false
            return
        }
        hardwareBar?.isHidden = false
        hardwareHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hardwareBar?.isHidden = true }
        hardwareHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func installHardwareButtons(on view: NSView) {
        let specs: [(String, String, Int32)] = [
            ("arrow.left", "Back", 158),
            ("house", "Home", 102),
            ("square.on.square", "Recents", 580),
            ("speaker.minus", "Volume Down", 114),
            ("speaker.plus", "Volume Up", 115),
            ("camera", "Screenshot", -1),
            ("power", "Power", -2),
            ("rotate.right", "Rotate", -3),
        ]
        let stack = NSStackView()
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (symbol, label, code) in specs {
            let button = NSButton()
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.imagePosition = .imageOnly
            button.bezelStyle = .texturedRounded
            button.toolTip = label
            button.tag = Int(code)
            button.target = self
            button.action = #selector(sendHardwareKey(_:))
            button.setAccessibilityLabel(label)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.widthAnchor.constraint(equalToConstant: 30).isActive = true
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
            stack.addArrangedSubview(button)
        }
        view.addSubview(stack)
        hardwareBar = stack
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
        ])
    }

    @objc private func sendHardwareKey(_ sender: NSButton) {
        if sender.tag == -1 {
            takeScreenshot()
            return
        }
        if sender.tag == -3 {
            landscapeOverride.toggle()
            let width = landscapeOverride ? instance.height : instance.width
            let height = landscapeOverride ? instance.width : instance.height
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                _ = try? self?.adb?.shell("wm size \(width)x\(height)")
            }
            return
        }
        if sender.tag == -2 {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                _ = try? self?.adb?.shell("input keyevent 26")
            }
            return
        }
        // Volume keys are flaky through the gRPC evdev path on this engine, so
        // they go through adb where the Android keycode is explicit.
        if sender.tag == 114 || sender.tag == 115 {
            let android = sender.tag == 114 ? 25 : 24
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                _ = try? self?.adb?.shell("input keyevent \(android)")
            }
            return
        }
        link?.key(keyCode: Int32(sender.tag))
    }

    private func takeScreenshot() {
        guard let adbPath = Sdk.adb?.path else { return }
        let serial = instance.serial
        let name = instance.name
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: adbPath)
            process.arguments = ["-s", serial, "exec-out", "screencap", "-p"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = Pipe()
            do {
                try process.run()
            } catch {
                return
            }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0, !data.isEmpty else { return }
            let fm = FileManager.default
            let dir = fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Pictures/Nemu Screenshots")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let safe = name.replacingOccurrences(of: "/", with: "-")
            let file = dir.appendingPathComponent("\(safe)-\(formatter.string(from: Date())).png")
            do {
                try data.write(to: file)
            } catch {
                return
            }
            DispatchQueue.main.async {
                self?.flashSaved(file.lastPathComponent)
            }
        }
    }

    private func flashSaved(_ name: String) {
        guard let view = window?.contentView else { return }
        let label = NSTextField(labelWithString: "Saved \(name)")
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = .white
        label.drawsBackground = true
        label.backgroundColor = NSColor.black.withAlphaComponent(0.65)
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            label.topAnchor.constraint(equalTo: view.topAnchor, constant: 44),
        ])
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            label.removeFromSuperview()
        }
    }

    func toggleFullscreen() {
        window?.toggleFullScreen(nil)
    }

    /// Logical display size. `wm size` reports an override while the instance
    /// runs in the landscape preset, so prefer it over the physical panel.
    static func displaySize(_ adb: Adb?) -> (width: Int, height: Int)? {
        guard let adb, let out = try? adb.shell("wm size") else { return nil }
        var physical: (width: Int, height: Int)?
        var override: (width: Int, height: Int)?
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count >= 3, parts[1] == "size:" else { continue }
            let dims = parts[2].split(separator: "x").compactMap { Int($0) }
            guard dims.count == 2, dims[0] > 0, dims[1] > 0 else { continue }
            if line.hasPrefix("Override") {
                override = (dims[0], dims[1])
            } else if line.hasPrefix("Physical") {
                physical = (dims[0], dims[1])
            }
        }
        return override ?? physical
    }

    private func refreshDisplayRotation() {
        guard let adb else { return }
        rotationQueue.async { [weak self] in
            guard let out = try? adb.shell("dumpsys window | grep -m1 'Display{#0'"),
                  let match = out.range(of: "ROTATION_\\d+", options: .regularExpression) else {
                return
            }
            let value = Int(out[match].dropFirst("ROTATION_".count)) ?? 0
            DispatchQueue.main.async {
                self?.surface.displayRotationHint = value
            }
        }
    }

    /// A `wm size` change (rotate preset, reset) moves the logical display
    /// without changing the panel, so reshape from the display itself instead
    /// of waiting for a captured-layer frame.
    private func refreshDisplaySize() {
        guard let adb else { return }
        rotationQueue.async { [weak self] in
            guard let size = Self.displaySize(adb) else { return }
            DispatchQueue.main.async {
                guard let self, size != self.lastDisplaySize else { return }
                self.lastDisplaySize = size
                self.surface.setLogicalDisplay(width: size.width, height: size.height)
                self.requestSnapshot()
            }
        }
    }

    /// Pull one frame after a display change; the stream itself only pushes
    /// frames when the guest draws.
    private func requestSnapshot() {
        guard let link else { return }
        let box = surface.panelStreamSize
        guard box.0 > 0, box.1 > 0 else { return }
        link.snapshot(width: box.0, height: box.1) { [weak self] frame in
            guard let self, let frame else { return }
            self.surface.submit(frame: frame)
        }
    }

    func show() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeFirstResponder(surface)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self.surface)
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.window?.makeKeyAndOrderFront(nil)
                self.window?.makeFirstResponder(self.surface)
            }
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
        fpsTimer?.invalidate()
        fpsTimer = nil
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        surface.detach()
        link?.shutdown()
        link = nil
    }

    deinit {
        fpsTimer?.invalidate()
    }
}

// MARK: - Surface

/// Draws the emulator's frames through Metal. The mmap region is wrapped in an
/// MTLBuffer without copying, so pixel data goes mmap -> GPU texture directly.
final class PlayerSurface: NSView {
    var deviceWidth = 720
    var deviceHeight = 1600
    /// Logical display size; differs from the panel under `wm size` presets.
    var logicalWidth = 0
    var logicalHeight = 0
    var onTouch: ((_ x: Int, _ y: Int, _ pressure: Int, _ identifier: Int32) -> Void)?
    var onKey: ((Int32) -> Void)?
    var onSaveKeymap: (() -> Void)?
    var onToggleFullscreen: (() -> Void)?
    var isFullscreenActive: (() -> Bool)?
    var onMouseActivity: (() -> Void)?
    var displayRotationHint: Int?
    var keymap = Keymap() {
        didSet { overlay.keymap = keymap }
    }
    private(set) var hasFrame = false
    private var dragging = false
    private var pressedKeys = Set<String>()
    private var scrollingMouseKeys = Set<String>()
    private var stickActive = false
    private var buttonPointerIDs: [String: Int32] = [:]
    private lazy var overlay = KeymapOverlay(keymap: keymap)
    private let message = NSTextField(labelWithString: "connecting…")

    private let metalLayer = CAMetalLayer()
    private var device: MTLDevice?
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var latestFrame: EmulatorLink.Frame?
    private var metalBuffer: MTLBuffer?
    private var bufferID: UnsafeMutableRawPointer?
    private var texture: MTLTexture?
    private var uploadTexture: MTLTexture?
    private var uploadDims = (0, 0)
    private var scheduled = false
    private let lock = NSLock()
    private var lastAppliedRotation: Double = -999
    private var lastWindowWidth = 0
    private var lastWindowHeight = 0
    // A composed post (no captured layer) can arrive mid-transition with the
    // panel's aspect; require the new size to persist before reshaping.
    private var pendingWindowSize = (0, 0)
    private var pendingWindowTicks = 0
    /// The request box equals the panel's own aspect; frames at this size come
    /// from the composed panel, not from a captured layer.
    var panelStreamSize = (0, 0)

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct VOut { float4 position [[position]]; float2 uv; };
    vertex VOut vertexMain(uint vid [[vertex_id]], constant float2 &rot [[buffer(1)]],
                           constant float4 &crop [[buffer(2)]]) {
        float2 p[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
        float2 uv[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
        VOut out;
        out.position = float4(p[vid], 0.0, 1.0);
        float2 c = uv[vid] - 0.5;
        float2 rotated = float2(c.x * rot.x - c.y * rot.y,
                                c.x * rot.y + c.y * rot.x) + 0.5;
        out.uv = rotated * crop.xy + crop.zw;
        return out;
    }
    fragment float4 fragmentMain(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
        constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
        return tex.sample(s, in.uv);
    }
    """

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = metalLayer
        metalLayer.isOpaque = true
        metalLayer.framebufferOnly = true
        metalLayer.pixelFormat = .bgra8Unorm

        device = MTLCreateSystemDefaultDevice()
        if let device {
            queue = device.makeCommandQueue()
            metalLayer.device = device
            do {
                let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = library.makeFunction(name: "vertexMain")
                descriptor.fragmentFunction = library.makeFunction(name: "fragmentMain")
                descriptor.colorAttachments[0].pixelFormat = metalLayer.pixelFormat
                pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            } catch {
                NSLog("PlayerSurface: Metal setup failed: %@", String(describing: error))
            }
        } else {
            NSLog("PlayerSurface: no Metal device")
        }

        message.textColor = .secondaryLabelColor
        message.font = .systemFont(ofSize: 13)
        message.translatesAutoresizingMaskIntoConstraints = false
        addSubview(message)
        NSLayoutConstraint.activate([
            message.centerXAnchor.constraint(equalTo: centerXAnchor),
            message.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        overlay.frame = bounds
        overlay.onChange = { [weak self] in
            guard let self else { return }
            self.keymap = self.overlay.keymap
        }
        addSubview(overlay)
        registerForDraggedTypes([])
    }

    required init?(coder: NSCoder) { fatalError() }


    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    func showMessage(_ text: String) {
        message.stringValue = text
        message.isHidden = false
    }

    func submit(frame: EmulatorLink.Frame) {
        lock.lock()
        self.latestFrame = frame
        if scheduled {
            lock.unlock()
            return
        }
        scheduled = true
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.drawLatest() }
    }

    /// Drops the GPU objects before the stream's mmap region is torn down; the
    /// MTLBuffer does not own that memory.
    func detach() {
        lock.lock()
        latestFrame = nil
        scheduled = false
        lock.unlock()
        metalBuffer = nil
        bufferID = nil
        texture = nil
        uploadTexture = nil
        uploadDims = (0, 0)
    }

    private func drawLatest() {
        lock.lock()
        let frame = self.latestFrame
        lock.unlock()
        defer {
            lock.lock()
            scheduled = false
            lock.unlock()
        }
        guard let frame, let device, let queue, let pipeline else { return }
        if metalLayer.drawableSize.width < 1 || metalLayer.drawableSize.height < 1 {
            updateDrawableSize()
        }
        guard let drawable = metalLayer.nextDrawable() else { return }

        let rowBytes = frame.width * 4
        // Buffer-backed linear textures require a 16-byte row stride; the
        // emulator may return a width one pixel off our request when scaling,
        // so fall back to an uploaded texture instead of tripping Metal
        // validation.
        let canViewBuffer = frame.mapped != nil && rowBytes % 16 == 0
        let renderTexture: MTLTexture?
        if canViewBuffer, let mapped = frame.mapped {
            if bufferID != mapped.bytes || texture == nil
                || texture?.width != frame.width || texture?.height != frame.height {
                guard let buffer = mapped.makeBuffer(device: device) else {
                    NSLog("PlayerSurface: could not wrap mmap in MTLBuffer")
                    return
                }
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba8Unorm, width: frame.width, height: frame.height,
                    mipmapped: false)
                descriptor.usage = .shaderRead
                descriptor.storageMode = .shared
                guard let view = buffer.makeTexture(
                    descriptor: descriptor, offset: 0, bytesPerRow: rowBytes) else {
                    NSLog("PlayerSurface: could not view MTLBuffer as texture")
                    return
                }
                metalBuffer = buffer
                texture = view
                bufferID = mapped.bytes
            }
            renderTexture = texture
        } else {
            let bytes: UnsafeRawPointer?
            if let mapped = frame.mapped {
                bytes = UnsafeRawPointer(mapped.bytes)
            } else if let data = frame.rgba, data.count >= rowBytes * frame.height {
                bytes = (data as NSData).bytes
            } else {
                bytes = nil
            }
            guard let bytes else { return }
            if uploadTexture == nil || uploadDims != (frame.width, frame.height) {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba8Unorm, width: frame.width, height: frame.height,
                    mipmapped: false)
                descriptor.usage = .shaderRead
                descriptor.storageMode = .shared
                uploadTexture = device.makeTexture(descriptor: descriptor)
                uploadDims = (frame.width, frame.height)
            }
            guard let upload = uploadTexture else { return }
            upload.replace(
                region: MTLRegionMake2D(0, 0, frame.width, frame.height),
                mipmapLevel: 0,
                withBytes: bytes,
                bytesPerRow: rowBytes
            )
            renderTexture = upload
        }
        guard let renderTexture else { return }

        if !hasFrame {
            hasFrame = true
            message.isHidden = true
        }

        let isPanelFrame = frame.width == panelStreamSize.0
            && frame.height == panelStreamSize.1
        if !isPanelFrame,
           abs(frame.width - lastWindowWidth) > 2
            || abs(frame.height - lastWindowHeight) > 2 {
            if pendingWindowSize == (frame.width, frame.height) {
                pendingWindowTicks += 1
            } else {
                pendingWindowSize = (frame.width, frame.height)
                pendingWindowTicks = 1
            }
            // The first captured-layer frame has nothing to debounce against.
            if pendingWindowTicks >= 3 || lastWindowWidth == 0 {
                pendingWindowTicks = 0
                pendingWindowSize = (0, 0)
                lastWindowWidth = frame.width
                lastWindowHeight = frame.height
                applyWindowRotation(frameWidth: frame.width, frameHeight: frame.height)
            }
        } else {
            pendingWindowSize = (0, 0)
            pendingWindowTicks = 0
        }
        let geometry = contentGeometry(for: frame)
        let rotatedWidth = geometry.width
        let rotatedHeight = geometry.height
        let drawableWidth = Double(drawable.texture.width)
        let drawableHeight = Double(drawable.texture.height)
        let scale = min(drawableWidth / rotatedWidth, drawableHeight / rotatedHeight)
        let viewWidth = rotatedWidth * scale
        let viewHeight = rotatedHeight * scale

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setViewport(MTLViewport(
            originX: (drawableWidth - viewWidth) / 2,
            originY: (drawableHeight - viewHeight) / 2,
            width: viewWidth, height: viewHeight, znear: 0, zfar: 1
        ))
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(renderTexture, index: 0)
        var rotationUniform = SIMD2<Float>(1.0, 0.0)
        encoder.setVertexBytes(&rotationUniform,
                               length: MemoryLayout<SIMD2<Float>>.size, index: 1)
        var cropUniform = geometry.crop
        encoder.setVertexBytes(&cropUniform,
                               length: MemoryLayout<SIMD4<Float>>.size, index: 2)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func applyWindowRotation(frameWidth: Int, frameHeight: Int) {
        guard let window else { return }
        let aspect = Double(frameHeight) / Double(max(frameWidth, 1))
        window.minSize = NSSize(width: 240, height: 120)
        let width: CGFloat = 700
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame
        let maxHeight = (visible?.height ?? 900) * 0.92
        var height = width * CGFloat(aspect)
        var contentWidth = width
        if height > maxHeight {
            height = maxHeight
            contentWidth = height / CGFloat(aspect)
        }
        window.setContentSize(NSSize(width: contentWidth, height: height))
        DispatchQueue.main.async { [weak self] in self?.drawLatest() }
        guard let visible else { return }
        var frame = window.frame
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
        window.setFrame(frame, display: true)
    }

    private func updateDrawableSize() {
        guard let window else { return }
        let scale = window.backingScaleFactor
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(
            width: max(1, bounds.width * scale),
            height: max(1, bounds.height * scale)
        )
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
        // The layer keeps its last contents scaled into the new bounds; draw
        // the retained frame again so a resize never shows a stretched image
        // while the guest screen is static and sends no frames.
        DispatchQueue.main.async { [weak self] in self?.drawLatest() }
    }

    // MARK: Input

    private func mapped(_ event: NSEvent) -> (Int, Int)? {
        lock.lock()
        let frame = latestFrame
        lock.unlock()
        let geometry = frame.map(contentGeometry(for:))
        let displayWidth = CGFloat(geometry?.width ?? Double(deviceWidth))
        let displayHeight = CGFloat(geometry?.height ?? Double(deviceHeight))
        guard deviceWidth > 0, deviceHeight > 0,
              displayWidth > 0, displayHeight > 0,
              bounds.width > 0, bounds.height > 0 else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let scale = min(bounds.width / displayWidth, bounds.height / displayHeight)
        let ox = (bounds.width - displayWidth * scale) / 2
        let oy = (bounds.height - displayHeight * scale) / 2
        // Viewport coordinates: bottom-left origin, matching the vertex uv.
        let a = (p.x - ox) / scale / displayWidth
        let b = (p.y - oy) / scale / displayHeight
        guard a >= 0, a < 1, b >= 0, b < 1 else { return nil }
        let uvx = a, uvy = 1 - b
        guard uvx >= 0, uvx < 1, uvy >= 0, uvy < 1 else { return nil }
        return guestPoint(Double(uvx), Double(uvy))
    }

    private var mouseTracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let mouseTracking { removeTrackingArea(mouseTracking) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        mouseTracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        onMouseActivity?()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            onToggleFullscreen?()
            return
        }
        dragging = true
        if let (x, y) = mapped(event) { onTouch?(x, y, 1, 1) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging, let (x, y) = mapped(event) else { return }
        onTouch?(x, y, 1, 1)
    }

    override func mouseUp(with event: NSEvent) {
        dragging = false
        if let (x, y) = mapped(event) { onTouch?(x, y, 0, 1) }
    }

    override func rightMouseDown(with event: NSEvent) {
        if let key = keymap.mouse["right"], handleMapping(key, down: true) {
            debugInput("mouse right -> \(key) down")
            return
        }
        super.rightMouseDown(with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        if let key = keymap.mouse["right"] {
            _ = handleMapping(key, down: false)
            debugInput("mouse right -> \(key) up")
            return
        }
        super.rightMouseUp(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        let name: String?
        switch event.buttonNumber {
        case 2: name = "middle"
        case 3: name = "back"
        case 4: name = "forward"
        default: name = nil
        }
        if let name, let key = keymap.mouse[name], handleMapping(key, down: true) {
            debugInput("mouse \(name) -> \(key) down")
            return
        }
        super.otherMouseDown(with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        let name: String?
        switch event.buttonNumber {
        case 2: name = "middle"
        case 3: name = "back"
        case 4: name = "forward"
        default: name = nil
        }
        if let name, let key = keymap.mouse[name] {
            _ = handleMapping(key, down: false)
            debugInput("mouse \(name) -> \(key) up")
            return
        }
        super.otherMouseUp(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let name = event.scrollingDeltaY > 0 ? "scrollUp" : "scrollDown"
        guard let key = keymap.mouse[name] else {
            super.scrollWheel(with: event)
            return
        }
        guard scrollingMouseKeys.insert(name).inserted else { return }
        _ = handleMapping(key, down: true)
        debugInput("mouse \(name) -> \(key) down")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            _ = self.handleMapping(key, down: false)
            self.scrollingMouseKeys.remove(name)
        }
    }

    override func keyDown(with event: NSEvent) {
        debugInput("keyDown code=\(event.keyCode) name=\(Keymap.keyName(for: event) ?? "-") repeat=\(event.isARepeat)")
        if event.modifierFlags.contains(.command),
           Keymap.keyName(for: event) == "k" {
            toggleKeymapEditor()
            return
        }
        if event.modifierFlags.contains(.command), event.modifierFlags.contains(.control),
           event.keyCode == 3 {
            onToggleFullscreen?()
            return
        }
        if event.keyCode == 53, isFullscreenActive?() == true {
            onToggleFullscreen?()
            return
        }
        if !event.isARepeat, let name = Keymap.keyName(for: event),
           handleMapping(name, down: true) {
            return
        }
        // A few useful hardware-key translations (evdev codes).
        let evdev: [UInt16: Int32] = [
            51: 158,   // delete -> back
            36: 28,    // return -> enter
            53: 1,     // esc -> esc
            123: 105,  // left
            124: 106,  // right
            125: 108,  // down
            126: 103,  // up
            49: 57,    // space
            48: 15,    // tab
        ]
        if let code = evdev[event.keyCode] { onKey?(code); return }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if let name = Keymap.keyName(for: event), handleMapping(name, down: false) {
            return
        }
        super.keyUp(with: event)
    }

    /// Returns true when the key belongs to the keymap (and was consumed).
    private func handleMapping(_ name: String, down: Bool) -> Bool {
        if let stick = keymap.stick,
           [stick.up, stick.down, stick.left, stick.right].contains(name) {
            if down { pressedKeys.insert(name) } else { pressedKeys.remove(name) }
            updateStick()
            return true
        }
        if let index = keymap.buttons.firstIndex(where: { $0.key == name }) {
            let button = keymap.buttons[index]
            let identifier = Int32(100 + index)
            let (x, y) = guestPoint(button.x, button.y)
            if down {
                guard buttonPointerIDs[name] == nil else { return true }
                buttonPointerIDs[name] = identifier
                onTouch?(x, y, 1, identifier)
                debugInput("button \(button.label) down at \(x),\(y) id=\(identifier)")
            } else if let id = buttonPointerIDs.removeValue(forKey: name) {
                onTouch?(x, y, 0, id)
                debugInput("button \(button.label) up at \(x),\(y) id=\(id)")
            }
            return true
        }
        return false
    }

    private func updateStick() {
        guard let stick = keymap.stick else { return }
        var dx = 0.0
        var dy = 0.0
        if pressedKeys.contains(stick.left) { dx -= 1 }
        if pressedKeys.contains(stick.right) { dx += 1 }
        if pressedKeys.contains(stick.up) { dy -= 1 }
        if pressedKeys.contains(stick.down) { dy += 1 }
        let length = (dx * dx + dy * dy).squareRoot()
        let size = logicalSize
        let cx = stick.x * Double(size.width)
        let cy = stick.y * Double(size.height)
        let radius = stick.radius * Double(min(size.width, size.height))
        if length == 0 {
            if stickActive {
                stickActive = false
                let (rx, ry) = rawPoint(logicalX: cx, logicalY: cy)
                onTouch?(rx, ry, 0, 2)
            }
            return
        }
        let px = cx + dx / length * radius
        let py = cy + dy / length * radius
        let (rx, ry) = rawPoint(logicalX: px, logicalY: py)
        stickActive = true
        onTouch?(rx, ry, 1, 2)
        debugInput("stick logical=\(Int(px.rounded())),\(Int(py.rounded())) raw=\(rx),\(ry) rot=\(displayRotation)")
    }

    private var displayRotation: Int {
        if let displayRotationHint { return displayRotationHint }
        lock.lock()
        let rotation = latestFrame?.rotation ?? 0
        lock.unlock()
        let value = Int(rotation.rounded()) % 360
        return value >= 0 ? value : value + 360
    }

    /// Logical (on-screen) display size: touches are rotated into the panel's
    /// native portrait space by the guest, so mapping goes logical -> raw.
    /// Called when `wm size` changes while the stream is running.
    func setLogicalDisplay(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        logicalWidth = width
        logicalHeight = height
        applyWindowRotation(frameWidth: width, frameHeight: height)
    }

    /// Composed panel frames letterbox the logical display; crop to that
    /// region so the stream shows the display at its own aspect. Returns the
    /// effective pixel size and the uv transform (scale x, scale y, off x,
    /// off y) for the vertex shader.
    private func contentGeometry(
        for frame: EmulatorLink.Frame
    ) -> (width: Double, height: Double, crop: SIMD4<Float>) {
        let isPanel = frame.width == panelStreamSize.0
            && frame.height == panelStreamSize.1
        let lw = logicalWidth > 0 ? logicalWidth : deviceWidth
        let lh = logicalHeight > 0 ? logicalHeight : deviceHeight
        guard isPanel, lw > 0, lh > 0, deviceWidth > 0, deviceHeight > 0,
              lw != deviceWidth || lh != deviceHeight else {
            return (Double(frame.width), Double(frame.height),
                    SIMD4<Float>(1, 1, 0, 0))
        }
        let scale = min(Double(deviceWidth) / Double(lw),
                        Double(deviceHeight) / Double(lh))
        let contentW = Double(lw) * scale
        let contentH = Double(lh) * scale
        let x = (Double(deviceWidth) - contentW) / 2
        let y = (Double(deviceHeight) - contentH) / 2
        let wf = Float(contentW / Double(deviceWidth))
        let hf = Float(contentH / Double(deviceHeight))
        let xf = Float(x / Double(deviceWidth))
        let tf = Float(y / Double(deviceHeight))
        return (Double(frame.width) * Double(wf),
                Double(frame.height) * Double(hf),
                SIMD4<Float>(wf, hf, xf, 1 - tf - hf))
    }

    private var logicalSize: (width: Int, height: Int) {
        let lw = logicalWidth > 0 ? logicalWidth : deviceWidth
        let lh = logicalHeight > 0 ? logicalHeight : deviceHeight
        let rotation = displayRotation
        if rotation == 90 || rotation == 270 {
            return (lh, lw)
        }
        return (lw, lh)
    }

    private func rawPoint(logicalX: Double, logicalY: Double) -> (Int, Int) {
        let size = logicalSize
        let lx = min(max(logicalX, 0), Double(size.width - 1))
        let ly = min(max(logicalY, 0), Double(size.height - 1))
        let rawWidth = Double(deviceWidth)
        let rawHeight = Double(deviceHeight)
        var rx = lx
        var ry = ly
        switch displayRotation {
        case 90:
            rx = rawWidth - ly
            ry = lx
        case 270:
            rx = ly
            ry = rawHeight - lx
        case 180:
            rx = rawWidth - lx
            ry = rawHeight - ly
        default:
            break
        }
        // A `wm size` preset keeps the panel upright and letterboxes the
        // logical display inside it; map the touch into that inset.
        if displayRotation == 0,
           size.width != deviceWidth || size.height != deviceHeight {
            let scale = min(rawWidth / Double(size.width), rawHeight / Double(size.height))
            let offX = (rawWidth - Double(size.width) * scale) / 2
            let offY = (rawHeight - Double(size.height) * scale) / 2
            rx = offX + lx * scale
            ry = offY + ly * scale
        }
        rx = min(max(rx, 0), rawWidth - 1)
        ry = min(max(ry, 0), rawHeight - 1)
        return (Int(rx.rounded()), Int(ry.rounded()))
    }

    private func guestPoint(_ x: Double, _ y: Double) -> (Int, Int) {
        let size = logicalSize
        return rawPoint(logicalX: x * Double(size.width), logicalY: y * Double(size.height))
    }

    private func debugInput(_ text: String) {
        guard ProcessInfo.processInfo.environment["NEMU_INPUT_DEBUG"] != nil else { return }
        FileHandle.standardError.write((text + "\n").data(using: .utf8)!)
    }

    func toggleKeymapEditor() {
        overlay.keymap = keymap
        overlay.frame = bounds
        overlay.isHidden.toggle()
        debugInput("keymap editor hidden=\(overlay.isHidden) saveHandler=\(onSaveKeymap != nil)")
        if overlay.isHidden { onSaveKeymap?() }
        window?.makeFirstResponder(self)
        needsDisplay = true
    }
}
