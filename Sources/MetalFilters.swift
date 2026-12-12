import CoreImage
import Foundation
import Metal
import simd

/// GPU implementations of the sRGB SVG primitives used by FilterGraph.
/// CI owns the render command buffer. A layer can be clipped to a tile of
/// the final frame, so reads are always relative to each input's own region.
final class MetalFilters {
    struct Parameters {
        var op = SIMD4<Float>.zero
        var coeff = Array(repeating: Float(0), count: 20)
    }

    private final class Pipeline {
        let device: MTLDevice
        let filter: MTLComputePipelineState
        let noise: MTLComputePipelineState
        init?() {
            guard let gpu = MTLCreateSystemDefaultDevice() else { return nil }
            do {
                let compiled = try gpu.makeLibrary(source: MetalFilters.code, options: nil)
                guard let stage = compiled.makeFunction(name: "fmEffect"),
                      let field = compiled.makeFunction(name: "fmNoise") else { return nil }
                device = gpu
                filter = try gpu.makeComputePipelineState(function: stage)
                noise = try gpu.makeComputePipelineState(function: field)
            } catch {
                log("Metal filter unavailable: \(error)")
                return nil
            }
        }
    }

    private static let pipeline = Pipeline()
    var available: Bool { Self.pipeline != nil }
    private var seeds = [Int: Data]()

    /// The SVG turbulence specification defines a shared permutation and
    /// independent normalized gradient vectors for red, green, blue and alpha.
    private func gradients(_ seed: Int) -> Data {
        if let cached = seeds[seed] { return cached }
        var state = min(2_147_483_646, seed <= 0 ? 1 - seed % 2_147_483_646 : seed)
        func next() -> Int {
            state = (16807 * state) % 2_147_483_647
            return state
        }
        var values = Array(repeating: SIMD4<Float>.zero, count: 3 * 256)
        for channel in 0..<4 {
            for i in 0..<256 {
                let v = SIMD2<Float>(Float(next() % 512 - 256), Float(next() % 512 - 256))
                let gradient = v == .zero ? .zero : simd_normalize(v)
                values[256+i][channel] = gradient.x
                values[512+i][channel] = gradient.y
            }
        }
        var p = Array(0...255)
        for i in (1...255).reversed() { p.swapAt(i, next() % 256) }
        for i in 0..<256 { values[i].x = Float(p[i]) }
        let buffer = values.withUnsafeBytes { Data($0) }
        if seeds.count >= 32 { seeds.removeAll(keepingCapacity: true) }
        seeds[seed] = buffer
        return buffer
    }

    func noise(area: CGRect, frequency: SIMD2<Float>, octaves: Int, seed: Int, origin: CGPoint) -> CIImage? {
        guard available else { return nil }
        var p = Parameters()
        p.op = SIMD4(0, frequency.x, frequency.y, Float(octaves))
        var args = arguments(p, area)
        args["gradients"] = gradients(seed)
        args["origin"] = NSValue(point: origin)
        return try? Stage.apply(withExtent: area, inputs: nil, arguments: args)
    }

    func process(_ a: CIImage, _ b: CIImage?, params: Parameters, area: CGRect) -> CIImage? {
        guard available, params.op.x > 0 else { return nil }
        return try? Stage.apply(withExtent: area, inputs: b.map { [a, $0] } ?? [a], arguments: arguments(params, area))
    }

    // The arguments contribute to Core Image's content digest. Opaque Swift
    // objects here can collapse distinct branches sharing the same input,
    // e.g. two colour matrices reading a single convolution result.
    private func arguments(_ params: Parameters, _ area: CGRect) -> [String: Any] {
        ["op": withUnsafeBytes(of: params.op) { Data($0) },
         "coefficients": params.coeff.withUnsafeBytes { Data($0) },
         "bounds": NSValue(rect: area)]
    }

    private final class Stage: CIImageProcessorKernel {
        override class var outputFormat: CIFormat { .BGRA8 }
        override class var synchronizeInputs: Bool { false }
        override class func formatForInput(at index: Int32) -> CIFormat { .BGRA8 }

        override class func roi(forInput index: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
            guard let data = arguments?["op"] as? Data, let bounds = arguments?["bounds"] as? NSValue else { return outputRect }
            let op = data.withUnsafeBytes { $0.loadUnaligned(as: SIMD4<Float>.self) }
            let pad = index != 0 ? 0.0 : op.x == 1 ? ceil(abs(Double(op.y)) / 2) : op.x == 2 ? 1.0 : 0.0
            return outputRect.insetBy(dx: -pad, dy: -pad).intersection(bounds.rectValue)
        }

        override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?,
                                    output: CIImageProcessorOutput) throws {
            guard let pipeline = MetalFilters.pipeline,
                  let data = arguments?["op"] as? Data, let bounds = arguments?["bounds"] as? NSValue,
                  let coeff = arguments?["coefficients"] as? Data, let command = output.metalCommandBuffer,
                  let destination = output.metalTexture, let encoder = command.makeComputeCommandEncoder() else {
                throw NSError(domain: "FastMotion.SVG", code: 1)
            }
            defer { encoder.endEncoding() }

            encoder.setTexture(destination, index: 0)
            var op = data.withUnsafeBytes { $0.loadUnaligned(as: SIMD4<Float>.self) }
            encoder.setBytes(&op, length: 16, index: 0)
            let r = output.region
            if let raw = arguments?["gradients"] as? Data {
                guard let table = raw.withUnsafeBytes({ pipeline.device.makeBuffer(bytes: $0.baseAddress!,
                        length: $0.count, options: .storageModeShared) }) else {
                    throw NSError(domain: "FastMotion.SVG", code: 3)
                }
                encoder.setComputePipelineState(pipeline.noise)
                let start = (arguments?["origin"] as? NSValue)?.pointValue ?? .zero
                var offset = SIMD2<Float>(Float(start.x + r.minX), Float(start.y + bounds.rectValue.maxY - r.maxY))
                encoder.setBuffer(table, offset: 0, index: 1)
                encoder.setBytes(&offset, length: 8, index: 2)
            } else {
                guard let inputs, let a = inputs.first, let b = inputs.last,
                      let src = a.metalTexture, let second = b.metalTexture else {
                    throw NSError(domain: "FastMotion.SVG", code: 2)
                }
                encoder.setComputePipelineState(pipeline.filter)
                var origin = SIMD4<Int32>(Int32(r.minX - a.region.minX), Int32(a.region.maxY - r.maxY),
                                          Int32(r.minX - b.region.minX), Int32(b.region.maxY - r.maxY))
                var size = SIMD2<Int32>(Int32(a.region.width), Int32(a.region.height))
                encoder.setTexture(src, index: 1)
                encoder.setTexture(second, index: 2)
                encoder.setBytes(&origin, length: 16, index: 1)
                encoder.setBytes(&size, length: 8, index: 2)
                coeff.withUnsafeBytes { buf in
                    encoder.setBytes(buf.baseAddress!, length: buf.count, index: 3)
                }
            }
            encoder.dispatchThreads(MTLSize(width: Int(r.width), height: Int(r.height), depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        }
    }

    private static let code = """
    #include <metal_stdlib>
    using namespace metal;

    inline float4 straight(float4 c) {
        return c.a > 0.0f ? float4(c.rgb / c.a, c.a) : 0.0f;
    }

    inline float4 validColor(float4 c) {
        c = saturate(c);
        return float4(min(c.rgb, c.aaa), c.a);
    }

    inline float4 samplePoint(texture2d<float, access::read> frame, int2 pos, int2 size, bool clampEdge) {
        if (clampEdge) pos = clamp(pos, int2(0), size - 1);
        if (any(pos < 0) || any(pos >= size)) return 0.0f;
        return frame.read(uint2(pos));
    }

    kernel void fmEffect(texture2d<float, access::write> out [[texture(0)]],
                         texture2d<float, access::read> image [[texture(1)]],
                         texture2d<float, access::read> other [[texture(2)]],
                         constant float4 &op [[buffer(0)]], constant int4 &origin [[buffer(1)]],
                         constant int2 &size [[buffer(2)]], constant float *c [[buffer(3)]],
                         uint2 pixel [[thread_position_in_grid]]) {
        int2 p = int2(pixel) + origin.xy;
        uint2 q = uint2(int2(pixel) + origin.zw);
        float4 r;
        switch (int(op.x)) {
            case 1: {
                float4 map = straight(other.read(q));
                float2 shift = (float2(map[int(op.z)], map[int(op.w)]) - 0.5f) * op.y;
                r = samplePoint(image, p + int2(floor(shift + 0.5f)), size, false);
                break;
            }
            case 2: {
                r = op.z;
                for (int i=0; i<9; ++i) {
                    int2 pos = p + int2(i % 3 - 1, i / 3 - 1);
                    r += samplePoint(image, pos, size, op.y > 0.0f) * c[i];
                }
                break;
            }
            case 3: {
                float4 v = straight(image.read(uint2(p)));
                for (int j=0; j<4; ++j) {
                    int k = j * 5;
                    r[j] = saturate(dot(v, float4(c[k], c[k+1], c[k+2], c[k+3])) + c[k+4]);
                }
                r.rgb *= r.a;
                break;
            }
            default: {
                float4 a = image.read(uint2(p));
                float4 b = other.read(q);
                r = op.x == 4 ? c[0]*a*b + c[1]*a + c[2]*b + c[3] : op.x == 5 ? a*b.a : a+b*(1-a.a);
            }
        }
        out.write(validColor(r), pixel);
    }

    inline float4 corner(constant float4 *lut, int2 cell, float2 delta) {
        int index = (int(lut[cell.x & 255].x) + cell.y) & 255;
        int k = int(lut[index].x);
        return lut[256+k] * delta.x + lut[512+k] * delta.y;
    }

    inline float4 field(constant float4 *lut, float2 position) {
        float2 v = fract(position);
        float2 s = v * v * (3.0f - 2.0f * v);
        int2 lo = int2(floor(position));
        float4 a = corner(lut, lo, v);
        float4 b = corner(lut, lo + int2(1,0), v - float2(1,0));
        float4 c = corner(lut, lo + int2(0,1), v - float2(0,1));
        float4 d = corner(lut, lo + 1, v - 1);
        return mix(mix(a,b,s.x), mix(c,d,s.x), s.y);
    }

    kernel void fmNoise(texture2d<float, access::write> out [[texture(0)]],
                        constant float4 &op [[buffer(0)]], constant float4 *lut [[buffer(1)]],
                        constant float2 &origin [[buffer(2)]], uint2 pixel [[thread_position_in_grid]]) {
        float2 point = (float2(pixel) + origin + 1.0f) * op.yz;
        float4 result = 0.5f;
        float amp = 0.5f;
        for (int k=0; k<int(op.w); ++k) {
            result += field(lut, point) * amp;
            point *= 2.0f;
            amp *= 0.5f;
        }
        result = saturate(result);
        result.rgb *= result.a;
        out.write(result, pixel);
    }
    """
}
