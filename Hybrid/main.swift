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
    var rect: SIMD4<Float>
    var effects: SIMD4<Float>
    var insert = SIMD4<Float>.zero
    var crop = SIMD4<Float>.zero
    var blend = SIMD4<Float>.zero
    var pose = SIMD4<Float>.zero
    var pivot = SIMD4<Float>.zero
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
    // The renderer clock can run at a different rate from the camera.
    private let sourceTimescale: CMTimeScale
    private let endPTS: CMTime
    let timed: Bool
    let mediaCover: Bool
    private var upcoming: CMSampleBuffer?
    private var lastPTS: CMTime?
    var index: Int?
    var last: CVPixelBuffer?
    let color: Float // 0: matched BT.709, 1: BT.709, 2: BT.601
    private(set) var queue: SampleQueue?
    deinit {
        queue?.stop()
        reader.cancelReading()
    }
    private func nextSample() -> CMSampleBuffer? {
        if let queue { return queue.next() }
        return output.copyNextSampleBuffer()
    }

    init(_ url: URL, fps: Int, first: Int, extra: Bool = false, width: Int = 0, height: Int = 0) throws {
        self.fps = fps
        timed = !extra && ProcessInfo.processInfo.environment["FM_TIMED_CAMERA"] == "1"
        mediaCover = timed && ProcessInfo.processInfo.environment["FM_MEDIA_COVER"] == "1"
        let asset = AVURLAsset(url: url)
        let tracks = asset.tracks(withMediaType: .video)
        guard let track = tracks.first, !timed || tracks.count == 1,
              track.preferredTransform.isIdentity,
              (timed || abs(track.nominalFrameRate - Float(fps)) < 0.001),
              let raw = track.formatDescriptions.first else { fail("requires matching CFR and unrotated H.264 video") }
        sourceTimescale = track.naturalTimeScale
        endPTS = track.timeRange.end
        guard sourceTimescale > 0, !timed || track.timeRange.start == .zero else {
            fail("camera must start at zero")
        }
        let desc = raw as! CMFormatDescription
        if timed || (!extra && ProcessInfo.processInfo.environment["FM_AUTO_LAYERS"] == "1") {
            let size = CMVideoFormatDescriptionGetDimensions(desc)
            let display = CMVideoFormatDescriptionGetPresentationDimensions(desc,
                usePixelAspectRatio: true, useCleanAperture: false)
            guard display.width == CGFloat(size.width), display.height == CGFloat(size.height) else {
                fail("camera requires square pixels")
            }
            guard (mediaCover || (size.width == width && size.height == height && size.width % 16 != 0)),
                  size.width % 2 == 0, size.height % 2 == 0 else {
                fail("camera needs matching even dimensions and a width not divisible by 16, or a supported media cover")
            }
        }
        if VideoColor.supports(desc) {
            color = 0
        } else if extra || timed {
            let matrix = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String
            let assume709 = timed && ProcessInfo.processInfo.environment["FM_ASSUME_709"] == "1"
            let resolved = matrix ?? (assume709 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String : nil)
            let spaces = [kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String, kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String, "YCbCrMatrix#5"]
            let transfer = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
            guard CMFormatDescriptionGetMediaSubType(desc) == kCMVideoCodecType_H264,
                  CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool != true,
                  let atoms = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
                  let cfg = atoms["avcC"] as? Data, cfg.count >= 2, [66,77,88,100].contains(cfg[1]),
                  let resolved, let type = spaces.firstIndex(of: resolved),
                  !timed || (type == 0 && [nil, kCVImageBufferColorPrimaries_ITU_R_709_2 as String].contains(
                    CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String)),
                  transfer == nil || transfer == kCVImageBufferTransferFunction_ITU_R_709_2 as String
            else { fail("unsupported source color format: \(String(describing: matrix))") }
            color = type == 0 ? 1 : 2
        } else { fail("camera requires supported 8-bit limited BT.709 H.264") }
        let duration = track.timeRange.duration.seconds * Double(fps)
        guard duration.isFinite, duration > 0, duration < 1e9 else { fail("invalid video duration") }
        lastFrame = max(0, Int(timed ? ceil(duration - 1e-8) : duration.rounded()) - 1)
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
        let lead = timed ? max(fps, 2) : 1
        let start = CMTime(value: Int64(max(0, min(first, lastFrame) - lead)), timescale: Int32(fps))
        reader.timeRange = CMTimeRange(start: start, duration: .positiveInfinity)
        guard reader.startReading() else { fail("cannot start camera decoder") }
        guard let depth = Int(ProcessInfo.processInfo.environment["FM_DECODE_AHEAD"] ?? "0"),
              (0...8).contains(depth) else { fail("invalid decode window") }
        if depth > 0 { queue = SampleQueue(output, depth: depth) }
    }

    // Hold a decoded sample up to, but excluding, the next presentation
    // timestamp. Round request times to source ticks like the Remotion decoder.
    private func frameAtTime(_ n: Int) -> CVPixelBuffer {
        let requested = CMTimeConvertScale(CMTime(value: Int64(n), timescale: Int32(fps)),
                                          timescale: sourceTimescale, method: .roundHalfAwayFromZero)
        guard requested < endPTS else { fail("camera ends before requested frame \(n)") }
        while let sample = upcoming ?? nextSample() {
            let pts = sample.presentationTimeStamp
            guard pts.isNumeric, lastPTS == nil || pts > lastPTS! else { fail("invalid camera timestamps") }
            if pts > requested {
                upcoming = sample
                break
            }
            upcoming = nil
            lastPTS = pts
            guard let pb = CMSampleBufferGetImageBuffer(sample), color != 0 || VideoColor.matches(pb) else {
                fail("invalid camera buffer")
            }
            last = pb
        }
        guard let last, reader.status != .failed else { fail("missing camera sample at frame \(n)") }
        return last
    }

    func frame(_ n: Int) -> CVPixelBuffer {
        if timed { return frameAtTime(n) }
        if index == n, let last { return last }
        while let sample = nextSample() {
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
// Browser media canvas conversion, prior to the CSS scale.
inline float3 sourceRGB(texture2d<float, access::read> y, texture2d<float, access::read> uv, int2 p, float canvas) {
    if (canvas == 0) return cameraRGB(y, uv, p);
    uint2 q = uint2(clamp(p, int2(0), int2(y.get_width(), y.get_height()) - 1));
    float luma = (rint(y.read(q).r * 255.0f) - 16.0f) * (255.0f / 219.0f);
    float2 c = rint(uv.read(q >> 1).rg * 255.0f) - 128.0f;
    float3 rgb = luma + float3(1.792741f * c.y, -0.213249f*c.x - 0.532909f*c.y, 2.112402f*c.x);
    return rint(clamp(rgb, 0.0f, 255.0f)) * (1.0f / 255.0f);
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
struct Params { float4 rect, effects, insert, crop, blend, pose, pivot; };
// Interpolate premultiplied colors to avoid dark outlines on transparent text.
float4 texel(texture2d<float, access::read> layer, int2 p) {
    if (any(p < 0) || p.x >= int(layer.get_width()) || p.y >= int(layer.get_height())) return float4(0);
    float4 c = layer.read(uint2(p));
    return float4(c.rgb * c.a, c.a);
}
kernel void composite(texture2d<float, access::read> y [[texture(0)]],
                      texture2d<float, access::read> uv [[texture(1)]],
                      texture2d<float, access::read> overlay [[texture(2)]],
                      texture2d<float, access::write> output [[texture(3)]],
                      texture2d<float, access::read> y2 [[texture(4)]],
                      texture2d<float, access::read> uv2 [[texture(5)]],
                      texture2d<float, access::read> layer [[texture(6)]],
                      constant Params &p [[buffer(0)]],
                      constant float *shade [[buffer(1)]],
                      uint2 pix [[thread_position_in_grid]]) {
    float4 fg = overlay.read(pix);
    float3 rgb = 0;
    float2 point = float2(pix) + 0.5f - p.rect.xy;
    if (fg.a < 1.0f && all(point >= 0.0f) && all(point < p.rect.zw)) {
        float2 pos = point * (float2(y.get_width(), y.get_height()) / p.rect.zw) - 0.5f;
        int2 a = int2(floor(pos));
        float2 f = fract(pos);
        rgb = sourceRGB(y, uv, a, p.blend.z);
        if (p.effects.w > 0 && any(f != 0.0f)) {
            // Chromium's software image sampler truncates each weight to
            // four bits and the final weighted RGB sum to eight bits.
            int2 t = int2(floor(16.0f * f));
            int3 c00 = int3(round(rgb * 255.0f));
            int3 c10 = int3(round(sourceRGB(y, uv, a+int2(1,0), p.blend.z) * 255.0f));
            int3 c01 = int3(round(sourceRGB(y, uv, a+int2(0,1), p.blend.z) * 255.0f));
            int3 c11 = int3(round(sourceRGB(y, uv, a+1, p.blend.z) * 255.0f));
            int3 top = c00 * (16-t.x) + c10 * t.x;
            int3 bottom = c01 * (16-t.x) + c11 * t.x;
            rgb = float3((top * (16-t.y) + bottom * t.y) >> 8) / 255.0f;
        } else if (any(f != 0.0f)) {
            rgb = mix(mix(rgb, sourceRGB(y, uv, a+int2(1,0), p.blend.z), f.x),
                      mix(sourceRGB(y, uv, a+int2(0,1), p.blend.z), sourceRGB(y, uv, a+1, p.blend.z), f.x), f.y);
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
    if (p.effects.w >= 2) {
        // Paint the gradient before quantizing its alpha to a PNG. The
        // software renderer dithers black on alternate pixel centers.
        float a = shade[pix.y];
        // The 8x8 Bayer pattern restarts on each 256px texture tile,
        // including a one-pixel overlap at either edge.
        int2 tile = int2(pix) + 2 * (max(int2(pix) - 1, int2(0)) / 254);
        int x = tile.x, u = x ^ tile.y;
        int m = ((u&1)<<5) | ((x&1)<<4) | ((u&2)<<2) | ((x&2)<<1) | ((u&4)>>1) | ((x&4)>>2);
        float d = clamp((float(m) - 31.5f) / 64.0f * (1.0f/255.0f), 0.0f, a);
        rgb = rint(fma(rgb, 1.0f-a, float3(d)) * 255.0f) / 255.0f;
    }
    if (p.effects.w == 0) rgb = mix(rgb,fg.rgb,fg.a);
    if (p.pivot.z > 0) {
        float2 rel = float2(pix) + 0.5f - p.pivot.xy - p.pose.zw;
        float2 src = float2(dot(rel, p.pose.xy), dot(rel, float2(-p.pose.y,p.pose.x))) + p.pivot.xy - 0.5f;
        int2 at = int2(floor(src));
        float2 t = fract(src);
        float4 art = texel(layer, at);
        if (any(t != 0.0f)) {
            art = mix(mix(art,texel(layer,at+int2(1,0)),t.x),
                      mix(texel(layer,at+int2(0,1)),texel(layer,at+1),t.x),t.y);
        }
        rgb = rgb * (1.0f-art.a*p.pivot.z) + art.rgb*p.pivot.z;
    }
    if (p.effects.w > 0) rgb = mix(rgb,fg.rgb,fg.a);
    output.write(float4(rgb,1),pix);
}
"""

final class Renderer {
    let gpu: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLComputePipelineState
    let cache: CVMetalTextureCache
    let pool: CVPixelBufferPool
    let size: MTLSize
    let shadeBuffer: MTLBuffer
    let shaded: Bool

    private static func shadeRows(_ height: Int) -> [Float]? {
        guard let spec = ProcessInfo.processInfo.environment["FM_SHADE"], !spec.isEmpty else { return nil }
        guard let stops = try? JSONDecoder().decode([[Double]].self, from: Data(spec.utf8)),
              (2...16).contains(stops.count),
              stops.allSatisfy({ $0.count == 2 && (0...1).contains($0[0]) && (0...1).contains($0[1]) }),
              zip(stops, stops.dropFirst()).allSatisfy({ $0[0] < $1[0] }) else { fail("invalid gradient stops") }
        var index = 0
        return (0..<height).map { y in
            let origin = (max(0, y-1) / 254) * 254
            let inverse = Float(1) / Float(height)
            let t = (Float(origin) * inverse).addingProduct(Float(y-origin) + 0.5, inverse)
            while index + 2 < stops.count && t > Float(stops[index+1][0]) { index += 1 }
            let a = stops[index], b = stops[index + 1]
            let low = Float(a[0]), high = Float(b[0])
            let start = Float((a[1]*255).rounded()) * (1/Float(255))
            let end = Float((b[1]*255).rounded()) * (1/Float(255))
            let rate = (end-start) * (1 / (high-low))
            if t < low { return start }
            if t > high { return end }
            return (start - rate * low).addingProduct(t, rate)
        }
    }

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
        let rows = Self.shadeRows(height)
        let values = rows ?? [Float](repeating: 0, count: height)
        guard let shade = gpu.makeBuffer(bytes: values, length: height * MemoryLayout<Float>.size) else {
            fail("cannot allocate shade buffer")
        }
        self.shadeBuffer = shade
        self.shaded = rows != nil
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

    func draw(_ input: CVPixelBuffer?, _ insert: CVPixelBuffer?, _ fg: CVPixelBuffer, _ layer: CVPixelBuffer?, _ settings: Settings, target: MTLTexture?, done: @escaping (CVPixelBuffer?) -> Void) {
        let out = target == nil ? pixels() : nil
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
        if let target { e.setTexture(target,index:3) }
        else if let out { bind(out, 0, .bgra8Unorm, at: 3) }
        if let insert {
            bind(insert, 0, .r8Unorm, at: 4)
            bind(insert, 1, .rg8Unorm, at: 5)
        } else {
            bind(fg, 0, .bgra8Unorm, at: 4)
            bind(fg, 0, .bgra8Unorm, at: 5)
        }
        bind(layer ?? fg, 0, .bgra8Unorm, at: 6)
        var params = settings
        e.setBuffer(shadeBuffer, offset: 0, index: 1)
        e.setBytes(&params, length: MemoryLayout<Settings>.stride, index: 0)
        e.dispatchThreads(size, threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
        e.endEncoding()
        cmd.addCompletedHandler { [refs] finished in
            withExtendedLifetime((input, insert, fg, layer, refs)) {}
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
    init(pixels: CVPixelBuffer) { self.pixels = pixels }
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
    func encode(_ value: CVPixelBuffer?) {
        guard let pb = value else { ready.leave(); return }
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
    let source = try Camera(URL(fileURLWithPath: args[1]), fps: fps, first: first, width: w, height: h)
    defer { withExtendedLifetime(source) {} }
    let hardware = try HardwareWriter(width: w, height: h, fps: fps)
    let depth = Int(ProcessInfo.processInfo.environment["FM_SLOTS"] ?? "") ?? 8
    guard (1...16).contains(depth) else { fail("invalid queue depth") }
    let slots = DispatchSemaphore(value: min(depth, max(2, 24_000_000 / (w * h))))
    let pool = MoviePool(gpu, width: w, height: h, depth: min(depth, max(2, 24_000_000 / (w*h))), length: count)
    let graphics = GraphicsPool()
    let inserts = Inserts(Array(args.dropFirst(7)), fps)
    let layered = ProcessInfo.processInfo.environment["FM_LAYERS"] == "1"
    var previous: Overlay?
    var artwork: Overlay?
    var waitingForSpace: UInt64 = 0, waitingForInput: UInt64 = 0, waitingForEncoder: UInt64 = 0
    for i in first..<(first + count) {
        let before = DispatchTime.now().uptimeNanoseconds
        slots.wait()
        let reading = DispatchTime.now().uptimeNanoseconds
        waitingForSpace += reading - before
        try autoreleasepool {
            let bytes = inserts.paths.isEmpty ? 32 : 64
            let header = graphics?.header(bytes, gpu) ?? readRecord(bytes)
            waitingForInput += DispatchTime.now().uptimeNanoseconds - reading
            let n = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
            var params = Settings(header)
            if source.timed { params.effects.w = gpu.shaded ? 2 : 1 }
            let insert = try inserts.read(header, settings: &params)
            guard n <= w * h * 5 + 65536 else { fail("PNG record too large") }
            if n > 0 {
                if let graphics {
                    guard n == 4 else { fail("expected a graphics token") }
                    previous = graphics.image(readRecord(n))
                } else { previous = Overlay(readRecord(n), gpu) }
            }
            guard let overlay = previous else { fail("cannot reuse a missing overlay") }
            if layered {
                let extra = readRecord(32)
                let size = Int(extra.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
                guard size <= w*h*5+65536 else { fail("layer image too large") }
                let v = extra.withUnsafeBytes { b in
                    (1...7).map { Float(bitPattern: b.loadUnaligned(fromByteOffset: 4*$0, as: UInt32.self)) }
                }
                guard v.allSatisfy({ $0.isFinite && abs($0) <= 100000 }), (0...1).contains(v[6]) else { fail("invalid pose") }
                if size > 0 {
                    if let graphics {
                        guard size == 4 else { fail("expected a layer token") }
                        artwork = graphics.image(readRecord(size))
                    } else { artwork = Overlay(readRecord(size), gpu) }
                }
                if v[6] > 0 {
                    guard artwork != nil else { fail("missing layer artwork") }
                    params.pose = SIMD4(v[0],v[1],v[2],v[3])
                    params.pivot = SIMD4(v[4],v[5],v[6],0)
                }
            }
            let input = params.rect.z == 0 ? nil : source.frame(i)
            if source.mediaCover, let input {
                params.blend.z = 1
                let w = Float(CVPixelBufferGetWidth(input)), h = Float(CVPixelBufferGetHeight(input))
                let scale = max(params.rect.z / w, params.rect.w / h)
                params.rect.x -= (w * scale - params.rect.z) * 0.5
                params.rect.y -= (h * scale - params.rect.w) * 0.5
                params.rect.z = w * scale
                params.rect.w = h * scale
            }
            let settings = params
            let layer = settings.pivot.z > 0 ? artwork : nil
            let start = DispatchTime.now().uptimeNanoseconds
            let target = pool?.take(i-first)
            waitingForEncoder += DispatchTime.now().uptimeNanoseconds - start
            let pending = PendingFrame(hardware)
            overlay.ready.notify(queue: workers) {
                let draw = {
                    autoreleasepool { gpu.draw(input, insert, overlay.pixels, layer?.pixels, settings, target: target, done: pending.encode) }
                }
                if let layer { layer.ready.notify(queue: workers, execute: draw) } else { draw() }
            }
            writer.async {
                if let pool {
                    pending.ready.wait()
                    pool.write(i-first)
                } else {
                    autoreleasepool { pending.write() }
                }
                slots.signal()
            }
        }
    }
    writer.sync { hardware?.finish(count: count); pool?.finish() }
    if let stats = ProcessInfo.processInfo.environment["FM_STATS"] {
        let info: [String: Double] = [
            "cameraStalls": Double(source.queue?.stalls ?? 0),
            "cameraWaitMs": Double(source.queue?.waitNanos ?? 0) / 1e6,
            "readGraphicsMs": Double(waitingForInput) / 1e6,
            "encoderSlotWaitMs": Double(waitingForEncoder) / 1e6,
            "frameSlotWaitMs": Double(waitingForSpace) / 1e6
        ]
        try JSONSerialization.data(withJSONObject: info).write(to: URL(fileURLWithPath: stats), options: .withoutOverwriting)
    }
}

signal(SIGPIPE, SIG_IGN)
do { try run() } catch { fail(error.localizedDescription) }
