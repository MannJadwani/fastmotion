import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Metal

/// Flatten stable layers into a single premultiplied image. Its missing alpha
/// is the contribution of a full shot and optional inset below graphics. A final
/// solid rectangle can change size, position and color independently.
final class DirectMetal {
    typealias Op = [String: Any]
    private typealias Vec = SIMD4<Float>

    private struct Shadow: Equatable {
        let x, y, blur, spread: Double
        let color: String
        let inset: Bool

        init(_ op: Op) {
            x = op["x"] as? Double ?? 0
            y = op["y"] as? Double ?? 0
            blur = op["b"] as? Double ?? 0
            spread = op["s"] as? Double ?? 0
            color = op["c"] as? String ?? ""
            inset = op["ic"] as? Bool ?? false
        }
    }

    private enum Shape: Equatable {
        case box(String?, String?, Double?, String?)
        case text(Data, String, String, Double, Double, Int, Double, TextStroke?, Double?)
        case movie
    }

    private struct Key: Equatable {
        let shape: Shape
        let bounds: [Double]
        let clip: [[Double]]
        let opacity, radius: Double
        let shadows: [Shadow]

        init?(_ op: Op, width: Int, height: Int) {
            guard let b = op["b"] as? [Double], b.count == 4,
                  op["m"] == nil, op["ellipse"] == nil, op["fl"] == nil, op["bm"] == nil, op["bf"] == nil else { return nil }
            radius = op["r"] as? Double ?? 0
            opacity = op["o"] as? Double ?? 1
            clip = op["c"] as? [[Double]] ?? []
            shadows = (op["ts"] as? [Op] ?? op["sh"] as? [Op] ?? []).map(Shadow.init)
            switch op["t"] as? String {
            case "r":
                let border = op["br"] as? Op
                shape = .box(op["bg"] as? String, op["gi"] as? String,
                             border?["w"] as? Double, border?["c"] as? String)
            case "x":
                guard let s = op["s"] as? String, let color = op["col"] as? String else { return nil }
                shape = .text(Data(s.utf8), color, op["ff"] as? String ?? "",
                              op["fw"] as? Double ?? 400, op["fs"] as? Double ?? 16,
                              op["fi"] as? Int ?? 0, op["ls"] as? Double ?? 0, TextStroke(op), op["asc"] as? Double)
            case "i":
                guard op["v"] != nil, ["fill", "cover", "contain"].contains(op["fit"] as? String ?? "fill"),
                      b[2] > 0, b[3] > 0 else { return nil }
                shape = .movie
            default: return nil
            }
            // A full-canvas movie always punches the same hole in the plate.
            // Keep clips, opacity and rounded corners in the key. Only the
            // shader needs the changing sampling rectangle for a pan or zoom.
            if shape == .movie, radius == 0, shadows.isEmpty,
               b[0] <= 0, b[1] <= 0, b[0] + b[2] >= Double(width), b[1] + b[3] >= Double(height) {
                bounds = [0, 0, Double(width), Double(height)]
            } else {
                bounds = b
            }
        }
    }

    private struct Surface {
        let view: CVMetalTexture
        let texture: MTLTexture

        init?(_ pb: CVPixelBuffer, _ format: MTLPixelFormat, _ cache: CVMetalTextureCache,
              plane: Int = 0, write: Bool = false) {
            let planar = CVPixelBufferIsPlanar(pb)
            let w = planar ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb)
            let h = planar ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb)
            let attrs = [kCVMetalTextureUsage as String:
                         (write ? MTLTextureUsage.shaderWrite : .shaderRead).rawValue] as CFDictionary
            var tmp: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, attrs, format, w, h, plane, &tmp)
                    == kCVReturnSuccess, let tmp, let texture = CVMetalTextureGetTexture(tmp) else { return nil }
            self.view = tmp
            self.texture = texture
        }
    }

    private struct Plate {
        let pixels: CVPixelBuffer
        let surface: Surface
    }

    private struct Uniforms {
        var video = Vec.zero
        var rect = Vec.zero
        var fill = Vec.zero
        var options = Vec.zero
        var inset = Vec.zero
        var insetCrop = Vec.zero
        var insetOptions = Vec.zero
    }

    private let width, height: Int
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let cache: CVMetalTextureCache
    private var keys = [Key]()
    private var plate: Plate?
    private(set) var frames = 0
    private(set) var rebuilds = 0

    init?(width: Int, height: Int) {
        var cache: CVMetalTextureCache?
        guard width > 0, height > 0, width <= 8192, height <= 8192,
              width.isMultiple(of: 2), height.isMultiple(of: 2), width * height <= 4096 * 2160,
              let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else { return nil }
        do {
            let library = try device.makeLibrary(source: Self.shader, options: nil)
            guard let kernel = library.makeFunction(name: "compose420") else { return nil }
            pipeline = try device.makeComputePipelineState(function: kernel)
        } catch {
            log("Direct Metal unavailable (\(error))")
            return nil
        }
        self.width = width
        self.height = height
        self.queue = queue
        self.cache = cache
    }

    func invalidate() {
        keys.removeAll(keepingCapacity: true)
        plate = nil
    }

    /// Do not commit or modify audio state until all textures are mapped.
    /// A false return asks the caller to run its usual Core Image fallback.
    func append(ops: [Op], painter: Painter, encoder: FrameEncoder, assets: [Op]) -> Bool {
        guard !ops.isEmpty, ops.count <= 256 else { return false }
        var uniforms = Uniforms()
        var next = [Key]()
        next.reserveCapacity(ops.count)
        var movies = [Int]()
        for (index, op) in ops.enumerated() {
            guard let key = Key(op, width: width, height: height) else { return false }
            if key.shape == .movie {
                if let first = movies.first {
                    // Adjacent rectangular videos can be mixed before applying
                    // the graphics. Anything between them needs its own mask.
                    let base = next[first]
                    guard movies.count == 1, index == first + 1,
                          base.bounds == [0, 0, Double(width), Double(height)],
                          base.opacity == 1, base.radius == 0, base.clip.isEmpty, base.shadows.isEmpty,
                          key.clip.isEmpty, key.radius == 0, key.shadows.isEmpty,
                          let box = op["b"] as? [Double], box.allSatisfy({ $0.rounded() == $0 }),
                          let v = op["v"] as? Op, let back = ops[first]["v"] as? Op,
                          v["src"] as? String != back["src"] as? String else { return false }
                    uniforms.inset = Vec(Float(box[0]), Float(box[1]), Float(box[2]), Float(box[3]))
                    uniforms.insetOptions.x = key.opacity < 0.999 ? Float(key.opacity) : 1
                    movies.append(index)
                    // Keep one key as a marker. Its live geometry and opacity
                    // are uniforms and never enter the static texture.
                    next.append(base)
                    continue
                }
                movies.append(index)
            }
            if index == ops.count - 1, case .box(let bg, nil, nil, nil) = key.shape,
               key.shadows.isEmpty, key.clip.isEmpty, key.opacity == 1,
               let c = cssColor(bg) {
                let b = key.bounds
                uniforms.rect = Vec(Float(b[0]), Float(b[1]), Float(b[2]), Float(b[3]))
                uniforms.fill = Vec(Float(c.r), Float(c.g), Float(c.b), Float(c.a))
                uniforms.options.x = Float(key.radius)
            } else {
                next.append(key)
            }
        }

        // Avoid a synchronous GPU flatten for every unique text or fade value.
        if keys != next {
            keys = next
            plate = nil
            return false
        }

        var keep = [CMSampleBuffer]()
        var planes = [Surface]()
        for index in movies {
            let op = ops[index]
            guard let b = op["b"] as? [Double], op["bgWidth"] == nil,
                  let video = op["v"] as? Op, let path = video["src"] as? String,
                  let time = video["time"] as? Double, let source = painter.videos[path], !source.hlg,
                  let sample = source.frame(time), let pb = CMSampleBufferGetImageBuffer(sample),
                  CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                  let y = Surface(pb, .r8Unorm, cache), let uv = Surface(pb, .rg8Unorm, cache, plane: 1)
            else { return false }

            // Like the CI video path, sample in source RGB without transfer conversion.
            var options = Vec.zero
            let matrix = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? String
            if matrix == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String {
                options.y = 1
            } else if let matrix, matrix != kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String {
                return false
            }
            if source.useVideoColor && VideoColor.matches(pb) { options.z = 1 }
            let w = Double(y.texture.width), h = Double(y.texture.height)
            // Contain is edge-to-edge only when the aspect ratios agree.
            if op["fit"] as? String == "contain" && abs(b[2] * h - b[3] * w) > 1e-6 { return false }
            let scale = max(b[2] / w, b[3] / h)
            let cover = op["fit"] as? String == "cover"
            let dw = cover ? w * scale : b[2], dh = cover ? h * scale : b[3]
            let dx = b[2] - dw, dy = b[3] - dh
            var offset = CGPoint(x: dx / 2, y: dy / 2)
            if cover, let position = op["objectPosition"] as? MediaPosition {
                offset = position.offset(dx, dy)
                // The plate assumes the video fills its entire cutout. If an
                // offset exposes a gap, let Core Image paint the background.
                guard offset.x >= dx - 1e-7, offset.x <= 1e-7,
                      offset.y >= dy - 1e-7, offset.y <= 1e-7 else { return false }
            }
            let crop = Vec(Float(b[0] + offset.x), Float(b[1] + offset.y), Float(dw), Float(dh))
            keep.append(sample)
            planes.append(contentsOf: [y, uv])
            if index == movies.first {
                uniforms.video = crop
                uniforms.options.y = options.y
                uniforms.options.z = options.z
            } else {
                uniforms.insetCrop = crop
                uniforms.insetOptions.y = options.y
                uniforms.insetOptions.z = options.z
            }
        }
        if plate == nil {
            plate = flatten(ops: ops, painter: painter)
            if plate != nil { rebuilds += 1 }
        }
        guard let plate else { return false }
        let ok = encoder.appendMetal(keep: keep, assets: assets) { output in
            guard let luma = Surface(output, .r8Unorm, cache, write: true),
                  let chroma = Surface(output, .rg8Unorm, cache, plane: 1, write: true),
                  let command = queue.makeCommandBuffer(),
                  let compute = command.makeComputeCommandEncoder() else { return nil }
            let resources = [plate.surface, planes.first ?? plate.surface,
                             planes.count >= 2 ? planes[1] : plate.surface, luma, chroma,
                             planes.count == 4 ? planes[2] : plate.surface,
                             planes.count == 4 ? planes[3] : plate.surface]
            compute.setComputePipelineState(pipeline)
            for (index, surface) in resources.enumerated() { compute.setTexture(surface.texture, index: index) }
            compute.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            compute.dispatchThreads(MTLSize(width: width / 2, height: height / 2, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
            compute.endEncoding()
            // The texture cache needs its CV wrappers alive even if the next frame evicts the plate.
            command.addCompletedHandler { _ in withExtendedLifetime((plate, resources)) {} }
            return command
        }
        if ok {
            frames += 1
            if frames.isMultiple(of: 32) { CVMetalTextureCacheFlush(cache, 0) }
        }
        return ok
    }

    private func flatten(ops: [Op], painter: Painter) -> Plate? {
        guard let ctx = painter.ctx else { return nil }
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        var image = CIImage(color: .black).cropped(to: canvas)
        for (i, key) in keys.enumerated() {
            let op = ops[i]
            if key.shape == .movie {
                if i > 0 && keys[i - 1].shape == .movie { continue }
                let mask = painter.clip(CIImage(color: .white), painter.rect(key.bounds), key.radius)
                let cut = CIFilter.sourceOutCompositing()
                cut.inputImage = image
                cut.backgroundImage = painter.finish(mask, op)
                guard let result = cut.outputImage else { return nil }
                image = result
            } else {
                guard let item = painter.sprite(op) ?? painter.draw(op) else { return nil }
                image = painter.finish(item, op).composited(over: image)
            }
        }

        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_64RGBAHalf, attrs as CFDictionary, &pb)
                == kCVReturnSuccess, let pb, let surface = Surface(pb, .rgba16Float, cache)
        else { return nil }
        ctx.render(image.cropped(to: canvas), to: pb, bounds: canvas, colorSpace: SRGB)
        return Plate(pixels: pb, surface: surface)
    }

    // Each thread owns all four luma samples and their one shared chroma
    // sample. There is no full-resolution RGB output or second conversion pass.
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    \(VideoColor.metalSource)

    // The browser scales RGB after decoding chroma. Interpolating Y and UV
    // separately would blur saturated edges even in a 1:1 video.
    inline float3 decoded(texture2d<float, access::sample> y, texture2d<float, access::sample> uv, int2 pt) {
        uint2 c = uint2(clamp(pt, int2(0), int2(y.get_width(), y.get_height()) - 1));
        return fmRGB709(y.read(c).r, uv.read(c >> 1).rg);
    }

    inline float3 videoPixel(texture2d<float, access::sample> y, texture2d<float, access::sample> uv, float2 pos) {
        float2 px = pos * float2(y.get_width(), y.get_height()) - 0.5f;
        int2 a = int2(floor(px));
        float2 ab = fract(px);
        float3 from = decoded(y, uv, a);
        if (all(ab == 0.0f)) return from;
        return mix(mix(from, decoded(y, uv, a + int2(1, 0)), ab.x),
                   mix(decoded(y, uv, a + int2(0, 1)), decoded(y, uv, a + 1), ab.x), ab.y);
    }

    inline float3 sampleShot(texture2d<float, access::sample> y, texture2d<float, access::sample> uv,
                             float2 point, float4 crop, float4 options) {
        constexpr sampler bilinear(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 pos = (point - crop.xy) / crop.zw;
        if (options.z > 0) return videoPixel(y, uv, pos);
        float light = (y.sample(bilinear, pos).r * 255 - 16) / 219;
        float2 cc = (uv.sample(bilinear, pos).rg * 255 - 128) / 224;
        float3 color = options.y > 0
            ? float3(1.402f * cc.y, -0.344136f * cc.x - 0.714136f * cc.y, 1.772f * cc.x)
            : float3(1.5748f * cc.y, -0.187324f * cc.x - 0.468124f * cc.y, 1.8556f * cc.x);
        return saturate(color + light);
    }

    struct Settings { float4 video, rect, fill, options, inset, insetCrop, insetOptions; };

    kernel void compose420(texture2d<half, access::read> plate [[texture(0)]],
                           texture2d<float, access::sample> y [[texture(1)]],
                           texture2d<float, access::sample> uv [[texture(2)]],
                           texture2d<float, access::write> luma [[texture(3)]],
                           texture2d<float, access::write> chroma [[texture(4)]],
                           texture2d<float, access::sample> frontY [[texture(5)]],
                           texture2d<float, access::sample> frontUV [[texture(6)]],
                           constant Settings &p [[buffer(0)]],
                           uint2 tid [[thread_position_in_grid]]) {
        const float3 weights = float3(0.2126f, 0.7152f, 0.0722f);
        float2 accum = 0;
        for (uint i = 0; i < 4; i++) {
            uint2 pixel = tid * 2 + uint2(i & 1, i >> 1);
            float2 point = float2(pixel) + 0.5f;
            float4 layer = float4(plate.read(pixel));
            float3 rgb = layer.rgb;
            if (layer.a < 1.0f && p.video.z > 0) {
                float3 shot = sampleShot(y, uv, point, p.video, p.options);
                if (p.insetOptions.x > 0 && all(point >= p.inset.xy) && all(point < p.inset.xy + p.inset.zw)) {
                    float3 front = sampleShot(frontY, frontUV, point, p.insetCrop, p.insetOptions);
                    shot = mix(shot, front, p.insetOptions.x);
                }
                rgb += shot * (1 - layer.a);
            }
            if (p.fill.a > 0 && all(p.rect.zw > 0)) {
                float2 size = p.rect.zw * 0.5f;
                float r = clamp(p.options.x, 0.0f, min(size.x, size.y));
                float2 q = abs(point - p.rect.xy - size) - size + r;
                float d = length(max(q, 0.0f)) + min(max(q.x, q.y), 0.0f) - r;
                rgb = mix(rgb, p.fill.rgb, saturate(0.5f - d) * p.fill.a);
            }
            float brightness = dot(rgb, weights);
            luma.write(float4((16 + 219 * brightness) / 255), pixel);
            accum += (rgb.br - brightness) / float2(1.8556f, 1.5748f);
        }
        chroma.write(float4((128 + 56 * accum) / 255, 0, 0), tid);
    }
    """
}
