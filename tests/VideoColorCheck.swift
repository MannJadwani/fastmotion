import AVFoundation
import CoreImage
import Metal

/// Compare Metal against FFmpeg before blending, resizing or encoding adds noise.
@main struct VideoColorCheck {
    static func main() async throws {
        let args = CommandLine.arguments
        let asset = AVURLAsset(url: URL(fileURLWithPath: args[1]))
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { fatalError("Missing video track") }
        let description = try await track.load(.formatDescriptions).first!
        let expected = args.count == 3
        precondition(VideoColor.supports(description) == expected, "Unexpected source eligibility for \(args[1])")
        guard expected else { return }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ])
        reader.add(output)
        precondition(reader.startReading())
        let color = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CIContext(mtlDevice: MTLCreateSystemDefaultDevice()!,
                                options: [.workingColorSpace: color, .workingFormat: CIFormat.RGBAh, .cacheIntermediates: false])
        let rgb = try Data(contentsOf: URL(fileURLWithPath: args[2]))
        var offset = 0
        var first: CIImage?
        while let sample = output.copyNextSampleBuffer(), let pb = CMSampleBufferGetImageBuffer(sample) {
            guard let image = VideoColor.image(pb) else { fatalError("No Metal conversion") }
            let w = Int(image.extent.width), h = Int(image.extent.height)
            // Use an odd offset and nonsymmetric crop to catch wrong UV indices and vertical flips.
            for rect in [image.extent, CGRect(x: 27, y: 19, width: 237, height: 39)] {
                let stride = Int(rect.width) * 4
                var data = [UInt8](repeating: 0, count: stride * Int(rect.height))
                context.render(image, toBitmap: &data, rowBytes: stride, bounds: rect, format: .RGBA8, colorSpace: color)
                for y in 0..<Int(rect.height) {
                    let row = offset + ((h - Int(rect.maxY) + y) * w + Int(rect.minX)) * 3
                    for x in 0..<Int(rect.width) {
                        let start = y * stride + x * 4
                        for c in 0..<3 {
                            precondition(data[start + c] == rgb[row + x * 3 + c], "RGB mismatch at \(x), \(y), channel \(c)")
                        }
                        precondition(data[start + 3] == 255)
                    }
                }
            }
            if let first {
                // Two different camera frames of the same size must stay distinct
                // when Core Image compiles both into a single rendering graph.
                let split = first.cropped(to: CGRect(x: 0, y: 0, width: w / 2, height: h)).composited(over: image)
                var pixels = [UInt8](repeating: 0, count: w * h * 4)
                context.render(split, toBitmap: &pixels, rowBytes: w * 4, bounds: image.extent, format: .RGBA8, colorSpace: color)
                for i in 0..<(w * h) {
                    let base = (i % w < w / 2 ? 0 : offset) + i * 3
                    for c in 0..<3 { precondition(pixels[i * 4 + c] == rgb[base + c], "Aliased camera input") }
                }
            } else { first = image }
            offset += w * h * 3
            CVBufferRemoveAttachment(pb, kCVImageBufferYCbCrMatrixKey)
            precondition(VideoColor.image(pb) == nil, "An untagged frame should use the system converter")
        }
        precondition(offset > 0 && offset == rgb.count)
        print("Metal matched all \(offset) RGB values and the cropped frames.")
    }
}
