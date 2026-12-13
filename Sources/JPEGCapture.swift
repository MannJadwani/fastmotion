import CMovie
import CoreVideo
import Foundation

/// For comparisons against Chromium. JPEG conversion runs on the render queue,
/// while the single encoder consumer writes completed frames in timeline order.
final class JPEGCapture {
    static let executable = ProcessInfo.processInfo.environment["FASTMOTION_JPEG_FFMPEG"]
    private let encoder = Process()
    private let input = Pipe()

    init(executable: String, out: URL, fps: Int, bitrate: Int) throws {
        guard movie_has_jpeg() != 0 else {
            throw RenderError("Install Homebrew jpeg-turbo and run ./build.sh to use JPEG capture")
        }
        let env = ProcessInfo.processInfo.environment
        let path = URL(fileURLWithPath: executable)
        encoder.executableURL = path
        var child = env
        child["DYLD_LIBRARY_PATH"] = path.deletingLastPathComponent().path
        encoder.environment = child
        var args = ["-nostdin", "-v", "error", "-f", "image2pipe", "-framerate", String(fps),
                    "-c:v", "mjpeg", "-i", "pipe:0", "-an", "-c:v", "libx264"]
        if env["FASTMOTION_JPEG_COLOR"] != "bt601" {
            args += ["-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709",
                     "-color_range", "tv", "-vf", "zscale=matrix=709:range=limited:primariesin=709:primaries=709:transferin=709:transfer=709"]
        }
        if let crf = env["FASTMOTION_JPEG_CRF"] { args += ["-crf", crf] }
        else { args += ["-b:v", String(bitrate)] }
        args += ["-preset", env["FASTMOTION_JPEG_PRESET"] ?? "medium", "-pix_fmt", "yuv420p", out.path]
        encoder.arguments = args
        encoder.standardInput = input
        try encoder.run()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    static func compress(_ pixels: CVPixelBuffer) -> Data {
        var length: UInt = 0
        guard let ptr = movie_jpeg(pixels, &length) else { fail("JPEG capture failed") }
        return Data(bytesNoCopy: ptr, count: Int(length), deallocator: .custom { ptr, _ in
            movie_free_jpeg(ptr.assumingMemoryBound(to: UInt8.self))
        })
    }

    func write(_ data: Data) {
        do { try input.fileHandleForWriting.write(contentsOf: data) }
        catch { fail("JPEG pipe failed: \(error)") }
    }

    func finish() throws {
        try input.fileHandleForWriting.close()
        encoder.waitUntilExit()
        guard encoder.terminationStatus == 0 else { throw RenderError("JPEG encoder failed") }
    }

    func cancel() {
        try? input.fileHandleForWriting.close()
        if encoder.isRunning { encoder.terminate() }
    }
}
