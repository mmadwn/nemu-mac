import Foundation
import Darwin
import Metal

/// A file-backed shared memory region handed to the emulator via the gRPC
/// MMAP transport. The engine writes raw frames directly into it.
public final class MappedFrameBuffer {
    public let handle: String
    public let size: Int
    public var bytes: UnsafeMutableRawPointer { pointer }

    private let path: String
    private let fd: Int32
    private let pointer: UnsafeMutableRawPointer

    public init?(size: Int) {
        guard size > 0 else { return nil }
        // Metal requires page-aligned length for a no-copy buffer, and the
        // emulator only needs at least width*height*4 bytes.
        let page = Int(sysconf(_SC_PAGESIZE))
        let allocSize = ((size + page - 1) / page) * page
        path = NSTemporaryDirectory() + "nemu-frame-\(UUID().uuidString).mem"
        fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { return nil }
        guard ftruncate(fd, off_t(allocSize)) == 0 else {
            close(fd); unlink(path); return nil
        }
        guard let mapped = mmap(nil, allocSize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
              mapped != MAP_FAILED else {
            close(fd); unlink(path); return nil
        }
        pointer = mapped
        self.size = allocSize
        self.handle = "file://" + path
    }

    /// Wraps the mapping in a Metal buffer without copying. The caller must
    /// release the buffer before this object is deinitialized (the buffer
    /// references the mmap region directly).
    public func makeBuffer(device: MTLDevice) -> MTLBuffer? {
        device.makeBuffer(bytesNoCopy: pointer, length: size,
                          options: .storageModeShared, deallocator: nil)
    }

    deinit {
        munmap(pointer, size)
        close(fd)
        unlink(path)
    }
}
