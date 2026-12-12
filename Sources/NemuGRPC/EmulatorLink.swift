import Foundation
import GRPC
import NIO
import SwiftProtobuf
import NemuCore

/// Thin client for the emulator's on-device gRPC service.
/// Frames arrive as raw RGBA8888 and are handed to the caller on a background queue.
public final class EmulatorLink {
    /// One streamed frame. `mapped` is the zero-copy mmap region; `rgba` is
    /// the protobuf fallback used when MMAP transport is unavailable.
    public struct Frame {
        public let mapped: MappedFrameBuffer?
        public let rgba: Data?
        public let width: Int
        public let height: Int
        /// Display rotation in degrees; the frame pixels are rotated by this
        /// amount, so clients rotate by its inverse to view them upright.
        public let rotation: Double
    }

    public typealias FrameHandler = (_ frame: Frame) -> Void

    public let port: Int
    private let group: EventLoopGroup
    private let channel: ClientConnection
    private let client: Android_Emulation_Control_EmulatorControllerNIOClient
    private var stream: ServerStreamingCall<Android_Emulation_Control_ImageFormat, Android_Emulation_Control_Image>?
    private var frameBuffer: MappedFrameBuffer?
    private var pendingTouchCalls: [UnaryCall<Android_Emulation_Control_TouchEvent, Google_Protobuf_Empty>] = []

    public init?(port: Int) {
        self.port = port
        self.group = PlatformSupport.makeEventLoopGroup(loopCount: 1)
        self.channel = ClientConnection.insecure(group: group)
            .withConnectionTimeout(minimum: .seconds(2))
            .withMaximumReceiveMessageLength(64 * 1024 * 1024)
            .connect(host: "127.0.0.1", port: port)
        self.client = Android_Emulation_Control_EmulatorControllerNIOClient(channel: channel)
    }

    public func start(width: Int, height: Int, useMMAP: Bool = true,
                      onFrame: @escaping FrameHandler) {
        var format = Android_Emulation_Control_ImageFormat()
        format.format = .rgba8888
        format.width = UInt32(width)
        format.height = UInt32(height)

        var buffer: MappedFrameBuffer?
        let mmap = useMMAP && ProcessInfo.processInfo.environment["NEMU_NO_MMAP"] == nil
        if mmap, let mapped = MappedFrameBuffer(size: width * height * 4) {
            buffer = mapped
            var transport = Android_Emulation_Control_ImageTransport()
            transport.channel = .mmap
            transport.handle = mapped.handle
            format.transport = transport
        }
        frameBuffer = buffer

        stream = client.streamScreenshot(format) { image in
            let w = image.format.width > 0 ? Int(image.format.width) : width
            let h = image.format.height > 0 ? Int(image.format.height) : height
            let rotation: Double
            switch image.format.rotation.rotation {
            case .landscape: rotation = 90
            case .reversePortrait: rotation = 180
            case .reverseLandscape: rotation = -90
            default: rotation = 0
            }
            onFrame(Frame(mapped: buffer, rgba: buffer == nil ? image.image : nil,
                          width: w, height: h, rotation: rotation))
        }
        stream?.status.whenFailure { error in
            NSLog("NemuGRPC stream failed: %@", String(describing: error))
        }
    }

    /// One-shot frame, used after the display configuration changes: the
    /// stream only pushes frames when the guest draws, so a static screen would
    /// otherwise keep showing the pre-change frame.
    public func snapshot(width: Int, height: Int, completion: @escaping (Frame?) -> Void) {
        var format = Android_Emulation_Control_ImageFormat()
        format.format = .rgba8888
        format.width = UInt32(width)
        format.height = UInt32(height)
        let call = client.getScreenshot(format)
        call.response.whenSuccess { image in
            let w = image.format.width > 0 ? Int(image.format.width) : width
            let h = image.format.height > 0 ? Int(image.format.height) : height
            let rotation: Double
            switch image.format.rotation.rotation {
            case .landscape: rotation = 90
            case .reversePortrait: rotation = 180
            case .reverseLandscape: rotation = -90
            default: rotation = 0
            }
            completion(Frame(mapped: nil, rgba: image.image,
                            width: w, height: h, rotation: rotation))
        }
        call.response.whenFailure { _ in completion(nil) }
    }

    public func stop() {
        stream?.cancel(promise: nil)
        stream = nil
        frameBuffer = nil
    }

    public func touch(x: Int, y: Int, pressure: Int, identifier: Int32 = 1) {
        var t = Android_Emulation_Control_Touch()
        t.x = Int32(x)
        t.y = Int32(y)
        t.identifier = identifier
        t.pressure = Int32(pressure)
        t.touchMajor = 5
        t.touchMinor = 5

        var event = Android_Emulation_Control_TouchEvent()
        event.touches = [t]
        let call = client.sendTouch(event)
        call.status.whenFailure { error in
            NSLog("NemuGRPC touch failed: %@", String(describing: error))
        }
        pendingTouchCalls.append(call)
        if pendingTouchCalls.count > 64 { pendingTouchCalls.removeFirst(pendingTouchCalls.count - 64) }
    }

    public func key(keyCode: Int32, type: Android_Emulation_Control_KeyboardEvent.KeyEventType = .keypress) {
        var event = Android_Emulation_Control_KeyboardEvent()
        event.codeType = .evdev
        event.eventType = type
        event.keyCode = keyCode
        _ = client.sendKey(event)
    }

    public func shutdown() {
        stop()
        _ = channel.close()
    }

    deinit {
        stream?.cancel(promise: nil)
        _ = channel.close()
    }
}
