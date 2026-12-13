import Foundation
import Metal

// Chromium 157 and Remotion's companion FFmpeg share BGRA surfaces.
// Each slot is writable again only after the encoder acknowledges its ID.
final class MoviePool {
    let surfaces: [MTLTexture]
    let busy: [DispatchSemaphore]
    let height: Int, width: Int, stride: Int
    let acked = DispatchGroup()
    let length: Int
    private let lock = NSLock()
    private var outstanding: [Int?]

    init?(_ renderer: Renderer, width: Int, height: Int, depth: Int, length: Int) {
        guard let directory = ProcessInfo.processInfo.environment["FM_POOL"] else { return nil }
        let stride = ((width * 4 + 255) / 256) * 256
        let page = Int(getpagesize())
        let capacity = ((stride * height + 64 + page - 1) / page) * page
        let bytes = depth * capacity
        let path = directory + "/rmshm-" + UUID().uuidString
        let fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { fail("cannot create encoder backing file") }
        defer { close(fd) }
        guard ftruncate(fd, off_t(bytes)) == 0,
              let base = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0), base != MAP_FAILED,
              let storage = renderer.gpu.makeBuffer(bytesNoCopy: base, length: bytes, options: .storageModeShared, deallocator: { p, n in munmap(p,n) })
        else { fail("cannot map encoder storage") }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = [.shaderWrite]
        self.width = width
        self.height = height
        self.stride = stride
        self.length = length
        outstanding = Array(repeating: nil, count: depth)
        surfaces = (0..<depth).map { i in
            guard let texture = storage.makeTexture(descriptor: desc, offset: capacity*i, bytesPerRow: stride)
                else { fail("cannot allocate output texture") }
            return texture
        }
        let locks = (0..<depth).map { _ in DispatchSemaphore(value: 1) }
        busy = locks
        emit("P\t1\t\(path)\t\(depth)\t\(capacity)\tfile\n")
        DispatchQueue.global(qos: .userInitiated).async(group: acked) {
            guard let pipe = fdopen(3, "r") else { fail("missing acknowledgment channel") }
            defer { fclose(pipe) }
            var line = [CChar](repeating: 0, count: 96)
            for _ in 0..<length {
                guard fgets(&line, Int32(line.count), pipe) != nil else { fail("encoder stopped early") }
                let fields = String(cString: line).trimmingCharacters(in: .newlines).split(separator: "\t")
                guard fields.count == 3, fields[0] == "1", let slot = Int(fields[1]), (0..<depth).contains(slot),
                      let id = Int(fields[2]), (1...length).contains(id),
                      self.acknowledge(slot, id) else { fail("incorrect encoder acknowledgment") }
                locks[slot].signal()
            }
        }
    }
    func take(_ frame:Int) -> MTLTexture {
        let index = frame % surfaces.count
        guard busy[index].wait(timeout: .now()+30) == .success else { fail("encoder queue timed out") }
        return surfaces[index]
    }
    func emit(_ message:String) {
        do { try FileHandle.standardOutput.write(contentsOf: Data(message.utf8)) }
        catch { fail("encoder disconnected") }
    }
    private func acknowledge(_ slot: Int, _ id: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard outstanding[slot] == id else { return false }
        outstanding[slot] = nil
        return true
    }
    func write(_ i:Int) {
        let slot = i % surfaces.count
        lock.lock()
        guard i >= 0, i < length, outstanding[slot] == nil else { fail("invalid shared frame sequence") }
        outstanding[slot] = i + 1
        lock.unlock()
        emit("F\t1\t\(i%surfaces.count)\t\(i+1)\t\(width)\t\(height)\t\(stride)\t\(stride*height)\t\(i)\n")
    }
    func finish() {
        try? FileHandle.standardOutput.close()
        guard acked.wait(timeout: .now()+45) == .success else { fail("encoder did not finish") }
    }
}
