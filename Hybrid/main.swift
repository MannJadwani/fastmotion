import Foundation
import AVFoundation
import Metal
import VideoToolbox

// One header per output frame: LE PNG length, destination x/y/w/h,
// grayscale, brightness, contrast. Zero length reuses the last overlay.
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("hybrid: \(message)\n".utf8))
    _exit(1)
}

func readRecord(_ length: Int) -> Data {
    let data = FileHandle.standardInput.readData(ofLength: length)
    guard data.count == length else { fail("truncated input (\(data.count) of \(length) bytes)") }
    return data
}

struct Settings {
    let rect: SIMD4<Float>
    let effects: SIMD4<Float>
    var insert = SIMD4<Float>.zero
    var crop = SIMD4<Float>.zero
    var blend = SIMD4<Float>.zero
    init(_ bytes: Data) {
        let values = bytes.withUnsafeBytes { b in
            (1...7).map { Float(bitPattern: b.loadUnaligned(fromByteOffset: 4 * $0, as: UInt32.self)) }
        }
        guard values.allSatisfy({ $0.isFinite }), values[2] >= 0,
              values[2] == 0 || values[3] > 0, (0...1).contains(values[4]),
              values[5] >= 0, values[6] >= 0 else { fail("invalid layer settings") }
        rect = SIMD4(values[0], values[1], values[2], values[3])
        effects = SIMD4(values[4], values[5], values[6], 0)
    }
}

final class Camera {
    let reader: AVAssetReader
    let output: AVAssetReaderTrackOutput
    let fps: Int
    let lastFrame: Int
    var index: Int?
    var last: CVPixelBuffer?
    let color: Float // 0: matched BT.709, 1: BT.709, 2: BT.601
    deinit { reader.cancelReading() }

    init(_ url: URL, fps: Int, first: Int, extra: Bool = false) throws {
        self.fps = fps
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first,
              track.preferredTransform.isIdentity,
              abs(track.nominalFrameRate - Float(fps)) < 0.001,
              let raw = track.formatDescriptions.first else { fail("requires matching CFR and unrotated H.264 video") }
        let desc = raw as! CMFormatDescription
        if VideoColor.supports(desc) {
            color = 0
        } else if extra {
            let matrix = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String
            let spaces = [kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String, kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String, "YCbCrMatrix#5"]
            let transfer = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
            guard CMFormatDescriptionGetMediaSubType(desc) == kCMVideoCodecType_H264,
                  CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool != true,
                  let atoms = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
                  let cfg = atoms["avcC"] as? Data, cfg.count >= 2, [66,77,88,100].contains(cfg[1]),
                  let matrix, let type = spaces.firstIndex(of: matrix),
                  transfer == nil || transfer == kCVImageBufferTransferFunction_ITU_R_709_2 as String
            else { fail("unsupported insert color format: \(String(describing: matrix))") }
            color = type == 0 ? 1 : 2
        } else { fail("camera requires supported 8-bit limited BT.709 H.264") }
        let duration = track.timeRange.duration.seconds * Double(fps)
        guard duration.isFinite, duration > 0, duration < 1e9 else { fail("invalid video duration") }
        lastFrame = max(0, Int(duration.rounded()) - 1)
        reader = try AVAssetReader(asset: asset)
        let attrs: [String:Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String:Any]()
        ]
        output = AVAssetReaderTrackOutput(track: track, outputSettings: attrs)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { fail("cannot configure camera decoder") }
        reader.add(output)
        let start = CMTime(value: Int64(max(0, min(first, lastFrame) - 1)), timescale: Int32(fps))
        reader.timeRange = CMTimeRange(start: start, duration: .positiveInfinity)
        guard reader.startReading() else { fail("cannot start camera decoder") }
    }

    func frame(_ n: Int) -> CVPixelBuffer {
        if index == n, let last { return last }
        while let sample = output.copyNextSampleBuffer() {
            let time = sample.presentationTimeStamp.seconds * Double(fps)
            guard time.isFinite, abs(time - time.rounded()) < 0.002, time >= 0, time <= Double(n) + 0.01 else {
                fail("nonuniform camera timestamp at frame \(n)")
            }
            let current = Int(time.rounded())
            if let index, index + 1 != current { fail("discontinuous camera timeline at frame \(n)") }
            index = current
            if current < n { continue }
            guard let pb = CMSampleBufferGetImageBuffer(sample), color != 0 || VideoColor.matches(pb) else {
                fail("unsupported decoded camera format at frame \(n)")
            }
            last = pb
            return pb
        }
        fail("missing camera frame \(n): \(reader.error?.localizedDescription ?? "end of recording")")
    }
}

let shader = """
#include <metal_stdlib>
using namespace metal;
\(VideoColor.metalSource)
inline float3 cameraRGB(texture2d<float, access::read> y, texture2d<float, access::read> uv, int2 p) {
    uint2 q = uint2(clamp(p, int2(0), int2(y.get_width(), y.get_height()) - 1));
    return fmRGB709(y.read(q).r, uv.read(q >> 1).rg);
}
inline float3 insertRGB(texture2d<float, access::read> y, texture2d<float, access::read> uv, int2 p, float color) {
    if (color != 2) return cameraRGB(y, uv, p);
    uint2 q = uint2(clamp(p, int2(0), int2(y.get_width(), y.get_height()) - 1));
    // Match the pinned FFmpeg RGB24 converter for limited-range BT.601.
    int luma = int(round(y.read(q).r * 255.0f)) - 16;
    int2 c = int2(round(uv.read(q >> 1).rg * 255.0f));
    int3 delta(fmChroma(89830, c.y),
               fmChroma(-22049, c.x) + fmChroma(-45757, c.y),
               fmChroma(113537, c.x));
    int3 rgb = ((luma + delta) * 76309 - 83900) >> 16;
    return float3(clamp(rgb, 0, 255)) * (1.0f / 255.0f);
}
struct Params { float4 rect, effects, insert, crop, blend; };
kernel void composite(texture2d<float, access::read> y [[texture(0)]],
                      texture2d<float, access::read> uv [[texture(1)]],
                      texture2d<float, access::read> overlay [[texture(2)]],
                      texture2d<float, access::write> output [[texture(3)]],
                      texture2d<float, access::read> y2 [[texture(4)]],
                      texture2d<float, access::read> uv2 [[texture(5)]],
                      constant Params &p [[buffer(0)]],
                      uint2 pix [[thread_position_in_grid]]) {
    float4 fg = overlay.read(pix);
    float3 rgb = 0;
    float2 point = float2(pix) + 0.5f - p.rect.xy;
    if (fg.a < 1.0f && all(point >= 0.0f) && all(point < p.rect.zw)) {
        float2 pos = point * (float2(y.get_width(), y.get_height()) / p.rect.zw) - 0.5f;
        int2 a = int2(floor(pos));
        float2 f = fract(pos);
        rgb = cameraRGB(y, uv, a);
        if (any(f != 0.0f)) {
            rgb = mix(mix(rgb, cameraRGB(y, uv, a+int2(1,0)), f.x),
                      mix(cameraRGB(y, uv, a+int2(0,1)), cameraRGB(y, uv, a+1), f.x), f.y);
        }
        float gray = dot(rgb, float3(0.2126f,0.7152f,0.0722f));
        rgb = mix(rgb,float3(gray),p.effects.x) * p.effects.y;
        rgb = saturate((rgb - 0.5f) * p.effects.z + 0.5f);
    }
    float2 inset = float2(pix) + 0.5f - p.insert.xy;
    if (fg.a < 1.0f && p.blend.x > 0 && all(inset >= 0.0f) && all(inset < p.insert.zw)) {
        float2 pos = (inset - p.crop.xy) * (float2(y2.get_width(), y2.get_height()) / p.crop.zw) - 0.5f;
        int2 a = int2(floor(pos));
        float2 f = fract(pos);
        float c = p.blend.y;
        float3 front = mix(mix(insertRGB(y2, uv2, a, c), insertRGB(y2, uv2, a+int2(1,0), c), f.x),
                           mix(insertRGB(y2, uv2, a+int2(0,1), c), insertRGB(y2, uv2, a+1, c), f.x), f.y);
        rgb = mix(rgb, front, p.blend.x);
    }
    output.write(float4(mix(rgb,fg.rgb,fg.a),1),pix);
}
"""

final class Renderer {
    let gpu: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLComputePipelineState
    let cache: CVMetalTextureCache
    let pool: CVPixelBufferPool
    let size: MTLSize

    init(_ width: Int, _ height: Int) throws {
        var cache: CVMetalTextureCache?
        var pool: CVPixelBufferPool?
        let attrs: [String:Any] = [
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String:Any]()
        ]
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue(),
              CVMetalTextureCacheCreate(nil, nil, gpu, nil, &cache) == kCVReturnSuccess, let cache,
              CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess, let pool,
              let fn = try gpu.makeLibrary(source: shader, options: nil).makeFunction(name: "composite")
        else { fail("cannot initialize Metal resources") }
        self.gpu = gpu
        self.queue = queue
        self.cache = cache
        self.pool = pool
        self.pipeline = try gpu.makeComputePipelineState(function: fn)
        self.size = MTLSize(width: width, height: height, depth: 1)
    }

    func pixels() -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess,
              let pb else { fail("cannot allocate pixels") }
        return pb
    }

    func draw(_ input: CVPixelBuffer?, _ insert: CVPixelBuffer?, _ fg: CVPixelBuffer, _ settings: Settings, done: @escaping (CVPixelBuffer) -> Void) {
        let out = pixels()
        guard let cmd = queue.makeCommandBuffer(), let e = cmd.makeComputeCommandEncoder() else { fail("cannot submit Metal work") }
        var refs = [CVMetalTexture]()
        e.setComputePipelineState(pipeline)
        func bind(_ pb: CVPixelBuffer, _ plane: Int, _ format: MTLPixelFormat, at index: Int) {
            let w = CVPixelBufferIsPlanar(pb) ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferIsPlanar(pb) ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb)
            var ref: CVMetalTexture?
            let flags: MTLTextureUsage = index == 3 ? .shaderWrite : .shaderRead
            let attrs = [kCVMetalTextureUsage as String: flags.rawValue] as CFDictionary
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, attrs, format, w, h, plane, &ref) == kCVReturnSuccess,
                  let ref, let texture = CVMetalTextureGetTexture(ref) else { fail("cannot bind Metal texture \(index)") }
            refs.append(ref)
            e.setTexture(texture, index: index)
        }
        if let input {
            bind(input, 0, .r8Unorm, at: 0)
            bind(input, 1, .rg8Unorm, at: 1)
        } else {
            bind(fg, 0, .bgra8Unorm, at: 0)
            bind(fg, 0, .bgra8Unorm, at: 1)
        }
        bind(fg, 0, .bgra8Unorm, at: 2)
        bind(out, 0, .bgra8Unorm, at: 3)
        if let insert {
            bind(insert, 0, .r8Unorm, at: 4)
            bind(insert, 1, .rg8Unorm, at: 5)
        } else {
            bind(fg, 0, .bgra8Unorm, at: 4)
            bind(fg, 0, .bgra8Unorm, at: 5)
        }
        var params = settings
        e.setBytes(&params, length: MemoryLayout<Settings>.stride, index: 0)
        e.dispatchThreads(size, threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
        e.endEncoding()
        cmd.addCompletedHandler { [refs] finished in
            withExtendedLifetime((input, insert, fg, refs)) {}
            guard finished.status == .completed else { fail("GPU error: \(String(describing: finished.error))") }
            done(out)
        }
        cmd.commit()
    }
}

let workers = DispatchQueue(label: "hybrid.codecs", qos: .userInitiated, attributes: .concurrent)
let writer = DispatchQueue(label: "hybrid.stdout", qos: .userInitiated)

final class Overlay {
    let pixels: CVPixelBuffer
    let ready = DispatchGroup()
    init(_ png: Data, _ renderer: Renderer) {
        let buffer = renderer.pixels()
        self.pixels = buffer
        workers.async(group: ready) {
            let ok = png.withUnsafeBytes { decode_overlay($0.baseAddress, png.count, buffer) }
            guard ok != 0 else { fail("expected a full-size PNG overlay") }
        }
    }
}

// Optional recording to a caller-owned unused temporary path. The writer is
// serial, so parallel GPU callbacks cannot reorder presentation timestamps.
final class HardwareWriter {
    private let movie: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adapter: AVAssetWriterInputPixelBufferAdaptor
    private let fps: Int32
    private var frame: Int64 = 0
    private let ready = DispatchSemaphore(value: 0)
    private var observation: NSKeyValueObservation?

    init?(width: Int, height: Int, fps: Int) throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["FM_HW_MOVIE"] else { return nil }
        guard path.hasPrefix("/"), !FileManager.default.fileExists(atPath: path),
              let bps = Int(env["FM_HW_BPS"] ?? "24000000"), (10000...300000000).contains(bps),
              width.isMultiple(of: 2), height.isMultiple(of: 2)
        else { fail("hardware mode needs an unused absolute movie path, valid bitrate and even dimensions") }
        self.fps = Int32(fps)
        movie = try AVAssetWriter(outputURL: URL(fileURLWithPath: path), fileType: .mp4)
        let video: [String:Any] = [
            AVVideoWidthKey: width, AVVideoHeightKey: height, AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoEncoderSpecificationKey: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bps, AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 4, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ] as [String:Any]
        ]
        guard movie.canApply(outputSettings: video, forMediaType: .video) else { fail("hardware settings unsupported") }
        input = AVAssetWriterInput(mediaType: .video, outputSettings: video)
        input.expectsMediaDataInRealTime = false
        input.mediaTimeScale = Int32(fps * 1000)
        adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String:Any]()
        ])
        guard movie.canAdd(input) else { fail("hardware writer unavailable") }
        movie.add(input)
        observation = input.observe(\.isReadyForMoreMediaData, options: [.new]) { [ready] _, change in
            if change.newValue == true { ready.signal() }
        }
        guard movie.startWriting() else { error("start") }
        movie.startSession(atSourceTime: .zero)
    }

    private func error(_ step: String) -> Never {
        fail("hardware writer \(step) at \(frame): \(movie.error?.localizedDescription ?? "status \\(movie.status.rawValue)")")
    }

    func append(_ pb: CVPixelBuffer) {
        let deadline = DispatchTime.now() + 30
        while !input.isReadyForMoreMediaData {
            guard movie.status == .writing && DispatchTime.now() < deadline else { error("wait") }
            _ = ready.wait(timeout: .now() + .milliseconds(20))
        }
        guard movie.status == .writing,
              adapter.append(pb, withPresentationTime: CMTime(value: frame, timescale: fps))
        else { error("append") }
        frame += 1
    }

    func finish(count: Int) {
        guard frame == count, movie.status == .writing else { error("incomplete") }
        movie.endSession(atSourceTime: CMTime(value: frame, timescale: fps))
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        movie.finishWriting { done.signal() }
        guard done.wait(timeout: .now() + 60) == .success, movie.status == .completed else { error("finish") }
    }
}

final class PendingFrame {
    let hardware: HardwareWriter?
    var output: CVPixelBuffer?
    let ready = DispatchGroup()
    var data: Data?
    init(_ hardware: HardwareWriter?) { self.hardware = hardware; ready.enter() }
    func encode(_ pb: CVPixelBuffer) {
        if hardware != nil {
            output = pb
            ready.leave()
            return
        }
        workers.async {
            var size: UInt = 0
            guard let raw = movie_jpeg(pb, &size) else { fail("JPEG compression failed") }
            self.data = Data(bytesNoCopy: raw, count: Int(size), deallocator: .custom { p, _ in
                movie_free_jpeg(p.assumingMemoryBound(to: UInt8.self))
            })
            self.ready.leave()
        }
    }
    func write() {
        ready.wait()
        if let hardware, let output {
            hardware.append(output)
            return
        }
        guard let data else { fail("missing compressed image") }
        do { try FileHandle.standardOutput.write(contentsOf: data) }
        catch { fail("cannot write JPEG stream: \(error)") }
    }
}

// With additional input paths, each record has 32 more bytes:
// source index (1-based, 0 hides), seconds, x/y/w/h, horizontal position, opacity.
final class Inserts {
    let paths: [String]
    let fps: Int
    var current = 0
    var source: Camera?
    init(_ paths: [String], _ fps: Int) { self.paths = paths; self.fps = fps }
    func read(_ header: Data, settings: inout Settings) throws -> CVPixelBuffer? {
        guard !paths.isEmpty else { return nil }
        let key = Int(header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 32, as: UInt32.self) })
        if key == 0 { return nil }
        let v = header.withUnsafeBytes { b in
            (9...15).map { Float(bitPattern: b.loadUnaligned(fromByteOffset: 4 * $0, as: UInt32.self)) }
        }
        guard key <= paths.count, v.allSatisfy({ $0.isFinite }),
              (0...1000000).contains(v[0]), v[3] > 0, v[4] > 0,
              (0...1).contains(v[5]), (0...1).contains(v[6]) else { fail("invalid insert settings") }
        if v[6] == 0 { return nil }
        let time = Double(v[0]) * Double(fps)
        // Use the latest sample at or before the requested time. Correct the
        // float32 serialization error for timestamps exactly on a frame.
        let frame = Int(floor(time + Double(v[0].ulp) * Double(fps) / 2))
        if current != key || frame < (source?.index ?? 0) || frame > (source?.index ?? 0) + 2 * fps {
            source = try Camera(URL(fileURLWithPath: paths[key-1]), fps: fps, first: frame, extra: true)
            current = key
        }
        guard let source else { fail("missing insert") }
        let pb = source.frame(min(frame, source.lastFrame))
        let w = Float(CVPixelBufferGetWidth(pb)), h = Float(CVPixelBufferGetHeight(pb))
        let k = max(v[3] / w, v[4] / h)
        settings.insert = SIMD4(v[1],v[2],v[3],v[4])
        // Chromium snaps each edge of the replaced content independently.
        // A 1706.67 px cover can end up 1706 or 1707 px wide depending on position.
        let left = (v[3] - w*k) * v[5], top = (v[4] - h*k) / 2
        let x = floor(left + 0.5), y = floor(top + 0.5)
        let dw = floor(left + w*k + 0.5) - x, dh = floor(top + h*k + 0.5) - y
        guard dw > 0, dh > 0 else { fail("empty insert crop") }
        settings.crop = SIMD4(x, y, dw, dh)
        settings.blend = SIMD4(v[6],source.color,0,0)
        return pb
    }
}

func run() throws {
    let args = CommandLine.arguments
    guard args.count >= 7, let w = Int(args[2]), let h = Int(args[3]), let fps = Int(args[4]),
          let first = Int(args[5]), let count = Int(args[6]),
          (1...8192).contains(w), (1...8192).contains(h), w * h <= 4096 * 2160,
          (1...240).contains(fps), (0...10000000).contains(first), (1...10000000).contains(count)
    else { fail("usage: hybrid source.mp4 width height fps first count [insert.mp4 ...]") }
    let gpu = try Renderer(w, h)
    let source = try Camera(URL(fileURLWithPath: args[1]), fps: fps, first: first)
    defer { source.reader.cancelReading() }
    let hardware = try HardwareWriter(width: w, height: h, fps: fps)
    let slots = DispatchSemaphore(value: min(8, max(2, 24_000_000 / (w * h))))
    let inserts = Inserts(Array(args.dropFirst(7)), fps)
    var previous: Overlay?
    for i in first..<(first + count) {
        slots.wait()
        try autoreleasepool {
            let header = readRecord(inserts.paths.isEmpty ? 32 : 64)
            let n = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
            var params = Settings(header)
            let insert = try inserts.read(header, settings: &params)
            let settings = params
            guard n <= w * h * 5 + 65536 else { fail("PNG record too large") }
            if n > 0 { previous = Overlay(readRecord(n), gpu) }
            guard let overlay = previous else { fail("cannot reuse a missing overlay") }
            let input = settings.rect.z == 0 ? nil : source.frame(i)
            let pending = PendingFrame(hardware)
            overlay.ready.notify(queue: workers) {
                autoreleasepool { gpu.draw(input, insert, overlay.pixels, settings, done: pending.encode) }
            }
            writer.async {
                autoreleasepool { pending.write() }
                slots.signal()
            }
        }
    }
    writer.sync { hardware?.finish(count: count) }
}

signal(SIGPIPE, SIG_IGN)
do { try run() } catch { fail(error.localizedDescription) }
