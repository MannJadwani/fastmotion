import AVFoundation
import CoreImage
import Metal

/// Match the 8-bit RGB pixels used by Remotion's FFmpeg frame extractor before
/// compositing. The ARM converter uses a different path for 16-aligned widths.
enum VideoColor {
    static let enabled: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["FASTMOTION_COLOR"] != "system" && env["FASTMOTION_METAL"] != "off"
    }()

    static func supports(_ description: CMFormatDescription) -> Bool {
        guard enabled, CMFormatDescriptionGetMediaSubType(description) == kCMVideoCodecType_H264 else { return false }
        func value(_ key: CFString) -> Any? { CMFormatDescriptionGetExtension(description, extensionKey: key) }
        // AVAssetReader can also turn 10-bit and full-range sources into 420v.
        // Check the encoded H.264 profile and metadata before requesting a match.
        guard let atoms = value(kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
              let avcC = atoms["avcC"] as? Data, avcC.count >= 2, avcC[0] == 1,
              [66, 77, 88, 100].contains(avcC[1]),
              value(kCMFormatDescriptionExtension_FullRangeVideo) as? Bool == false,
              value(kCMFormatDescriptionExtension_YCbCrMatrix) as? String == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
        else { return false }
        // Some clips specify only the YUV matrix. The RGB24 conversion still
        // uses that matrix. Require the decoded buffer to confirm all three
        // tags in matches(), and reject any explicit conflicting metadata.
        let transfer = value(kCMFormatDescriptionExtension_TransferFunction)
        let primaries = value(kCMFormatDescriptionExtension_ColorPrimaries)
        if transfer != nil || primaries != nil {
            guard transfer as? String == kCVImageBufferTransferFunction_ITU_R_709_2 as String,
                  primaries as? String == kCVImageBufferColorPrimaries_ITU_R_709_2 as String
            else { return false }
        }
        let size = CMVideoFormatDescriptionGetDimensions(description)
        return size.width % 16 != 0 && size.width % 2 == 0 && size.height % 2 == 0
    }

    static func matches(_ pb: CVPixelBuffer) -> Bool {
        let width = CVPixelBufferGetWidth(pb)
        return enabled && width % 16 != 0 && width % 2 == 0 && CVPixelBufferGetHeight(pb) % 2 == 0
            && CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            && CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) as? String == kCVImageBufferTransferFunction_ITU_R_709_2 as String
            && CVBufferCopyAttachment(pb, kCVImageBufferColorPrimariesKey, nil) as? String == kCVImageBufferColorPrimaries_ITU_R_709_2 as String
            && CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? String == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
    }

    // 16.16 fixed-point BT.709 conversion. Round chroma offsets separately,
    // then index the limited-range luma ramp, as in the scalar RGB24 path.
    static let metalSource = """
    inline int fmChroma(int c, int x) {
        return ((c * x) >> 16) - ((c * 128) >> 16);
    }
    inline float3 fmRGB709(float y, float2 uv) {
        int luma = int(round(y * 255.0f)) - 16;
        int2 c = int2(round(uv * 255.0f));
        int3 delta(fmChroma(100903, c.y),
                   fmChroma(-12002, c.x) + fmChroma(-29994, c.y),
                   fmChroma(118894, c.x));
        int3 rgb = ((luma + delta) * 76309 - 83900) >> 16;
        return float3(clamp(rgb, 0, 255)) * (1.0f / 255.0f);
    }

    """

    private static let gpu = Converter()

    static func image(_ pb: CVPixelBuffer) -> CIImage? {
        guard matches(pb), let gpu, let frame = Frame(pb, gpu) else { return nil }
        let extent = CGRect(x: 0, y: 0, width: frame.y.width, height: frame.y.height)
        // Both planes are real image inputs. Core Image may otherwise merge
        // equal-sized sources in a split screen before the kernels run.
        let options: [CIImageOption: Any] = [.colorSpace: NSNull()]
        guard let y = CIImage(mtlTexture: frame.y, options: options),
              let uv = CIImage(mtlTexture: frame.uv, options: options) else { return nil }
        return try? Convert.apply(withExtent: extent, inputs: [y.oriented(.downMirrored), uv.oriented(.downMirrored)],
                                  arguments: ["frame": frame])
    }

    private final class Converter {
        let pipeline: MTLComputePipelineState
        let cache: CVMetalTextureCache

        init?() {
            let source = "#include <metal_stdlib>\nusing namespace metal;\n" + metalSource + """
            kernel void fmConvert(texture2d<float, access::read> y [[texture(0)]],
                                  texture2d<float, access::read> uv [[texture(1)]],
                                  texture2d<float, access::write> out [[texture(2)]],
                                  constant int4 &origin [[buffer(0)]],
                                  uint2 pixel [[thread_position_in_grid]]) {
                uint2 p = uint2(int2(pixel) + origin.xy);
                if (p.x >= y.get_width() || p.y >= y.get_height()) { out.write(float4(0), pixel); return; }
                out.write(float4(fmRGB709(y.read(p).r, uv.read(uint2((int2(pixel) + origin.zw) >> 1)).rg), 1), pixel);
            }
            """
            var cache: CVMetalTextureCache?
            guard let device = MTLCreateSystemDefaultDevice(),
                  CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache,
                  let library = try? device.makeLibrary(source: source, options: nil),
                  let function = library.makeFunction(name: "fmConvert"),
                  let pipeline = try? device.makeComputePipelineState(function: function) else { return nil }
            self.pipeline = pipeline
            self.cache = cache
        }
    }

    private final class Frame: NSObject {
        let pb: CVPixelBuffer
        let yRef, uvRef: CVMetalTexture
        let y, uv: MTLTexture
        let pipeline: MTLComputePipelineState

        init?(_ pb: CVPixelBuffer, _ gpu: Converter) {
            func plane(_ index: Int, _ format: MTLPixelFormat) -> CVMetalTexture? {
                var ref: CVMetalTexture?
                let status = CVMetalTextureCacheCreateTextureFromImage(nil, gpu.cache, pb, nil, format,
                    CVPixelBufferGetWidthOfPlane(pb, index), CVPixelBufferGetHeightOfPlane(pb, index), index, &ref)
                return status == kCVReturnSuccess ? ref : nil
            }
            guard let yr = plane(0, .r8Unorm), let y = CVMetalTextureGetTexture(yr),
                  let uvr = plane(1, .rg8Unorm), let uv = CVMetalTextureGetTexture(uvr) else { return nil }
            self.pb = pb
            self.yRef = yr
            self.uvRef = uvr
            self.y = y
            self.uv = uv
            self.pipeline = gpu.pipeline
        }
    }

    /// Encode on Core Image's command buffer so the CPU never waits on the conversion.
    private final class Convert: CIImageProcessorKernel {
        override class var outputFormat: CIFormat { .BGRA8 }
        override class var outputIsOpaque: Bool { true }
        override class var synchronizeInputs: Bool { false }

        override class func formatForInput(at index: Int32) -> CIFormat { index == 0 ? .R8 : .RG8 }
        override class func roi(forInput index: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
            index == 0 ? outputRect : outputRect.applying(CGAffineTransform(scaleX: 0.5, y: 0.5)).integral
        }

        override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?,
                                    output: CIImageProcessorOutput) throws {
            guard let frame = arguments?["frame"] as? Frame,
                  let inputs, inputs.count == 2, let y = inputs[0].metalTexture, let uv = inputs[1].metalTexture,
                  let command = output.metalCommandBuffer, let destination = output.metalTexture,
                  let encoder = command.makeComputeCommandEncoder() else {
                throw NSError(domain: "FastMotion.VideoColor", code: 1)
            }
            // Core Image regions start at the bottom left, NV12 rows at the top left.
            let region = output.region
            let full = inputs[0].region, half = inputs[1].region
            var origin = SIMD4<Int32>(Int32(region.minX - full.minX), Int32(full.maxY - region.maxY),
                                      Int32(region.minX - half.minX * 2), Int32(half.maxY * 2 - region.maxY))
            encoder.setComputePipelineState(frame.pipeline)
            encoder.setTexture(y, index: 0)
            encoder.setTexture(uv, index: 1)
            encoder.setTexture(destination, index: 2)
            encoder.setBytes(&origin, length: MemoryLayout.size(ofValue: origin), index: 0)
            encoder.dispatchThreads(MTLSize(width: Int(region.width), height: Int(region.height), depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            encoder.endEncoding()
            command.addCompletedHandler { _ in withExtendedLifetime(frame) {} }
        }
    }
}
