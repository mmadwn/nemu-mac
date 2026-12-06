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

    init(instance: Instance) {
        self.instance = instance
        let width: CGFloat = 400
        let height = (width * CGFloat(instance.height) / CGFloat(max(instance.width, 1))).rounded()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "\(instance.name) — Nemu"
        window.minSize = NSSize(width: 240, height: 420)
        window.center()
        super.init(window: window)
        window.delegate = self
        window.contentView = surface
        surface.deviceWidth = instance.width
        surface.deviceHeight = instance.height

        guard let link = EmulatorLink(port: instance.grpcPort) else {
            surface.showMessage("gRPC unavailable")
            return
        }
        self.link = link
        surface.onTouch = { [weak link] x, y, pressure in
            link?.touch(x: x, y: y, pressure: pressure)
        }
        surface.onKey = { [weak link] code in
            link?.key(keyCode: code)
        }
        // Keep each row a multiple of 256 bytes so the mmap region can be
        // viewed as a Metal texture without copying.
        // Multiples of 36 keep both the aspect-ratio height and the 16-byte
        // texture row stride exact for a 720x1600-class device.
        let widthCap = ProcessInfo.processInfo.environment["NEMU_STREAM_WIDTH"].flatMap { Int($0) } ?? 576
        let streamWidth = max(36, min(instance.width, widthCap) / 36 * 36)
        let streamHeight = instance.height * streamWidth / max(instance.width, 1)
        link.start(width: streamWidth, height: streamHeight) { [weak self] frame in
            guard let self else { return }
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

    func show() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeFirstResponder(surface)
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
        fpsTimer?.invalidate()
        fpsTimer = nil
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
    var onTouch: ((_ x: Int, _ y: Int, _ pressure: Int) -> Void)?
    var onKey: ((Int32) -> Void)?
    private(set) var hasFrame = false
    private var dragging = false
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

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct VOut { float4 position [[position]]; float2 uv; };
    vertex VOut vertexMain(uint vid [[vertex_id]], constant float2 &rot [[buffer(1)]]) {
        float2 p[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
        float2 uv[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
        VOut out;
        out.position = float4(p[vid], 0.0, 1.0);
        float2 c = uv[vid] - 0.5;
        out.uv = float2(c.x * rot.x - c.y * rot.y,
                        c.x * rot.y + c.y * rot.x) + 0.5;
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

        let rotation = frame.rotation
        if rotation != lastAppliedRotation
            || abs(frame.width - lastWindowWidth) > 2
            || abs(frame.height - lastWindowHeight) > 2 {
            lastAppliedRotation = rotation
            lastWindowWidth = frame.width
            lastWindowHeight = frame.height
            applyWindowRotation(rotation: rotation,
                                frameWidth: frame.width, frameHeight: frame.height)
        }
        let quarterTurn = Int(abs(rotation).rounded()) % 180 != 0
        let rotatedWidth = Double(quarterTurn ? frame.height : frame.width)
        let rotatedHeight = Double(quarterTurn ? frame.width : frame.height)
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
        let angle = Float(-rotation * Double.pi / 180)
        var rotationUniform = SIMD2<Float>(cos(angle), sin(angle))
        encoder.setVertexBytes(&rotationUniform,
                               length: MemoryLayout<SIMD2<Float>>.size, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func applyWindowRotation(rotation: Double, frameWidth: Int, frameHeight: Int) {
        guard let window else { return }
        let quarterTurn = Int(abs(rotation).rounded()) % 180 != 0
        let aspect = quarterTurn
            ? Double(frameWidth) / Double(max(frameHeight, 1))
            : Double(frameHeight) / Double(max(frameWidth, 1))
        window.minSize = NSSize(width: 240, height: 120)
        let width: CGFloat = 700
        window.setContentSize(NSSize(width: width, height: width * CGFloat(aspect)))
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
    }

    // MARK: Input

    private func mapped(_ event: NSEvent) -> (Int, Int)? {
        lock.lock()
        let frame = latestFrame
        lock.unlock()
        let frameWidth = frame?.width ?? deviceWidth
        let frameHeight = frame?.height ?? deviceHeight
        let rotation = frame?.rotation ?? 0
        let quarterTurn = Int(abs(rotation).rounded()) % 180 != 0
        let displayWidth = CGFloat(quarterTurn ? frameHeight : frameWidth)
        let displayHeight = CGFloat(quarterTurn ? frameWidth : frameHeight)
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
        // Undo the texture rotation applied by the shader to find the source
        // pixel in the unrotated frame.
        let uvx = a, uvy = 1 - b
        let angle = rotation * Double.pi / 180
        let c = cos(angle), s = sin(angle)
        let du = uvx - 0.5, dv = uvy - 0.5
        let su = du * c - dv * s + 0.5
        let sv = du * s + dv * c + 0.5
        guard su >= 0, su < 1, sv >= 0, sv < 1 else { return nil }
        let x = Int((su * CGFloat(deviceWidth)).rounded())
        let y = Int((sv * CGFloat(deviceHeight)).rounded())
        guard x >= 0, y >= 0, x < deviceWidth, y < deviceHeight else { return nil }
        return (x, y)
    }

    override func mouseDown(with event: NSEvent) {
        dragging = true
        if let (x, y) = mapped(event) { onTouch?(x, y, 1) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging, let (x, y) = mapped(event) else { return }
        onTouch?(x, y, 1)
    }

    override func mouseUp(with event: NSEvent) {
        dragging = false
        if let (x, y) = mapped(event) { onTouch?(x, y, 0) }
    }

    override func keyDown(with event: NSEvent) {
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
}
