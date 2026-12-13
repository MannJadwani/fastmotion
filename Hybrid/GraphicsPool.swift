import Foundation
import AVFoundation

// Each Chrome page owns a one-slot file pool. Copy its straight-alpha BGRA
// bytes once into a reusable Metal surface before acknowledging the slot.
// We cannot retain the mapping as a texture: Chrome may overwrite or unlink
// the slot on the next capture, before this frame reaches the encoder.
final class GraphicsPool {
    private let directory: String
    private let ack = FileHandle(fileDescriptor: 4, closeOnDealloc: false)
    private var pictures = [UInt32: Overlay]()
    private var lastID: UInt32 = 0
    init?() {
        guard let dir = ProcessInfo.processInfo.environment["FM_GRAPHICS_POOL"] else { return nil }
        guard dir.hasPrefix("/") else { fail("invalid graphics pool directory") }
        directory = dir
    }

    // Load and release messages share the ordered frame pipe. A capture
    // can finish out of order. A release can only follow its last use.
    func header(_ bytes: Int, _ gpu: Renderer) -> Data {
        while true {
            let data = readRecord(bytes)
            let fields = data.withUnsafeBytes { b in
                (0..<8).map { b.loadUnaligned(fromByteOffset: $0*4, as: UInt32.self) }
            }
            let id = fields[1]
            switch fields[0] {
            case 0xffff_fffe:
                guard pictures.removeValue(forKey: id) != nil else { fail("unknown overlay release") }
            case 0xffff_ffff:
                guard id > lastID, (7...128).contains(fields[7]), pictures.count < 96 else {
                    fail("invalid overlay upload")
                }
                let name = readRecord(Int(fields[7]))
                guard let file = String(data: name, encoding: .ascii), file.hasPrefix("rmshm-"),
                      file.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                        || (97...122).contains($0) || [45,46,95].contains($0) }) else { fail("invalid overlay file") }
                let pb = gpu.pixels()
                load(pb, directory + "/" + file, Int(fields[2]), Int(fields[3]), Int(fields[4]), Int(fields[5]), Int(fields[6]))
                pictures[id] = Overlay(pixels: pb)
                lastID = id
                do { try ack.write(contentsOf: data.subdata(in: 4..<8)) }
                catch { fail("cannot release Chromium slot") }
            default:
                return data
            }
        }
    }

    func image(_ token: Data) -> Overlay {
        guard token.count == 4,
              let result = pictures[token.withUnsafeBytes({ $0.loadUnaligned(as: UInt32.self) })] else {
            fail("unknown overlay image")
        }
        return result
    }

    private func load(_ pb: CVPixelBuffer, _ path: String, _ x: Int, _ y: Int, _ width: Int, _ height: Int, _ stride: Int) {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        guard width > 0 && height > 0 && x + width <= w && y + height <= h,
              stride >= width * 4 && stride <= w * 4 + 256 else { fail("invalid overlay dimensions") }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { fail("cannot open shared graphics") }
        defer { close(fd) }
        var info = stat()
        let length = height * stride
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), info.st_size >= length,
              let src = mmap(nil, length, PROT_READ, MAP_SHARED, fd, 0), src != MAP_FAILED else {
            fail("cannot map shared graphics")
        }
        defer { munmap(src, length) }
        guard CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { fail("cannot lock overlay") }
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { fail("missing overlay surface") }
        let pitch = CVPixelBufferGetBytesPerRow(pb)
        if w != width || h != height { memset(base, 0, pitch * h) }
        if w == width && pitch == stride {
            memcpy(base + pitch*y, src, length)
        } else {
            for i in 0..<height {
                memcpy(base + pitch*(y+i) + 4*x, src + stride*i, width*4)
            }
        }
    }
}
