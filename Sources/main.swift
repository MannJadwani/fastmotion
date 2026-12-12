import Foundation
import CQueue

typealias RenderError = JSRuntime.RuntimeError
typealias Composition = JSRuntime.Composition

struct Options {
    let bundle: URL
    let id: String
    let props: String
    let output: URL
    let workers: Int
    let codec: String
    let bitrate: String?
    let range: String?

    init(_ args: [String]) throws {
        let names = ["--bundle", "--comp", "--out", "--workers", "--codec", "--bitrate", "--frames", "--props"]
        var fields: [String: String] = [:]
        var iter = args.makeIterator()
        while let key = iter.next() {
            guard names.contains(key), let value = iter.next(), !value.hasPrefix("--"),
                  fields[key] == nil else { throw RenderError("Invalid or duplicate option \(key)") }
            fields[key] = value
        }
        guard let path = fields["--bundle"], let comp = fields["--comp"], let out = fields["--out"],
              let n = Int(fields["--workers"] ?? "4"), (1...16).contains(n) else {
            throw RenderError("Specify --bundle DIR --comp ID --out FILE.mp4 and optionally --workers 1...16")
        }
        bundle = URL(fileURLWithPath: path)
        id = comp
        props = fields["--props"] ?? "{}"
        output = URL(fileURLWithPath: out)
        workers = n
        codec = fields["--codec"] ?? "x264"
        guard ["x264", "h264", "hevc"].contains(codec) else { throw RenderError("Expected x264, h264 or hevc") }
        if let raw = fields["--bitrate"] {
            let scale: Double = raw.hasSuffix("M") ? 1e6 : raw.hasSuffix("k") ? 1e3 : 1
            guard let number = Double(scale == 1 ? raw : String(raw.dropLast())),
                  (1...Double(Int32.max)).contains(number * scale) else {
                throw RenderError("Invalid bitrate. Use bits per second, 6000k or 6M")
            }
            bitrate = String(Int(number * scale))
        } else {
            bitrate = nil
        }
        guard out.lowercased().hasSuffix(".mp4") else { throw RenderError("Use an .mp4 output path") }
        guard (try? JSONSerialization.jsonObject(with: Data(props.utf8))) is [String: Any] else {
            throw RenderError("Expected a JSON object for --props")
        }
        range = fields["--frames"]
    }

    func frames(_ duration: Int) throws -> ClosedRange<Int> {
        guard duration > 0 else { throw RenderError("Empty composition") }
        guard let range else { return 0...(duration - 1) }
        let parts = range.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count <= 2, let start = Int(parts[0]), let end = Int(parts.last!),
              start >= 0, start <= end, end < duration else {
            throw RenderError("Expected an inclusive range within 0...\(duration - 1)")
        }
        return start...end
    }

    func runtime() throws -> JSRuntime {
        let vm = try JSRuntime(bundleDir: bundle)
        try vm.loadBundle(inputProps: props, initialFrame: 0)
        return vm
    }
}

// Each worker belongs to one Rust thread for the whole render.
final class Worker {
    private var vm: JSRuntime?
    init(_ initial: JSRuntime? = nil) { vm = initial }

    func render(_ frame: Int, job: Job) throws -> Sample {
        let runtime: JSRuntime
        if let vm { runtime = vm }
        else {
            runtime = try job.options.runtime()
            try runtime.mount(job.comp)
            vm = runtime
        }
        let result = try runtime.renderFrame(frame, compId: job.comp.id)
        return Sample(frame: result, fonts: runtime.drainFonts())
    }
}

struct Sample {
    let frame: JSRuntime.Frame
    let fonts: [[String: Any]]
}

final class Packet {
    let result: Result<Sample, Error>
    init(_ produce: () throws -> Sample) { result = Result(catching: produce) }
}

final class Job {
    let options: Options
    let comp: Composition
    let frames: ClosedRange<Int>
    let workers: [Worker]
    let front: NativeFrontEnd
    let painter: Painter
    let encoder: FrameEncoder
    private var fontsSeen = Set<Data>()
    private var lastTree: String?
    private var ops: [[String: Any]] = []
    private(set) var failure: Error?
    private(set) var layoutSeconds = 0.0

    init(_ options: Options) throws {
        self.options = options
        let primary = try options.runtime()
        JSRuntimeBridge.resolve = { primary.resolve($0) }
        let c = try primary.selectComposition(options.id)
        comp = c
        frames = try options.frames(c.durationInFrames)
        try primary.mount(c)
        workers = (0..<min(frames.count, options.workers)).map { Worker($0 == 0 ? primary : nil) }
        let context = makeCIContext()
        let fonts = FontRegistry(directory: nil)
        let w = Double(c.width), h = Double(c.height)
        painter = Painter(width: w, height: h, fonts: fonts)
        painter.ctx = context
        front = NativeFrontEnd(width: w, height: h, fonts: fonts, fallback: WebFallback())
        try FileManager.default.createDirectory(at: options.output.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        encoder = try FrameEncoder(ctx: context, width: c.width, height: c.height, fps: c.fps,
                                   out: options.output, codec: options.codec, bitrate: options.bitrate)
    }

    // Only the calling thread touches native caches, video decoding and the writer.
    func consume(_ packet: Packet) -> Bool {
        do {
            let sample = try packet.result.get()
            for face in sample.fonts {
                let key = try JSONSerialization.data(withJSONObject: face, options: .sortedKeys)
                if fontsSeen.insert(key).inserted {
                    front.addFont(face)
                    lastTree = nil
                }
            }
            // A VM's change flag compares with its own previous frame, which
            // can be several frames old. Compare adjacent frames in output order.
            let tree = sample.frame.tree
            if lastTree?.utf8.elementsEqual(tree.utf8) != true {
                let start = ProcessInfo.processInfo.systemUptime
                ops = front.displayList(tree)
                layoutSeconds += ProcessInfo.processInfo.systemUptime - start
                lastTree = tree
            }
            painter.retained.removeAll(keepingCapacity: true)
            let image = painter.frame(ops)
            encoder.append(image, keep: painter.retained, assets: sample.frame.assets)
            return true
        } catch {
            failure = error
            return false
        }
    }
}

func borrow<T: AnyObject>(_ handle: UInt) -> T {
    Unmanaged<T>.fromOpaque(UnsafeRawPointer(bitPattern: handle)!).takeUnretainedValue()
}

func run(_ job: Job) throws {
    let handle = UInt(bitPattern: Unmanaged.passUnretained(job).toOpaque())
    let ok = fm_run(handle, UInt(job.frames.count), UInt(job.workers.count), { ctx, lane, offset in
        autoreleasepool {
            let job: Job = borrow(ctx)
            let packet = Packet { try job.workers[Int(lane)].render(job.frames.lowerBound + Int(offset), job: job) }
            return UInt(bitPattern: Unmanaged.passRetained(packet).toOpaque())
        }
    }, { ctx, _, ptr in
        autoreleasepool {
            let job: Job = borrow(ctx)
            return job.consume(borrow(ptr))
        }
    }, { ptr in
        Unmanaged<Packet>.fromOpaque(UnsafeRawPointer(bitPattern: ptr)!).release()
    })
    if let error = job.failure { throw error }
    guard ok else { throw RenderError("Frame queue stopped") }
    let result = try blocking { try await job.encoder.finish(audio: true) }
    guard result.frames == job.frames.count else { throw RenderError("Unexpected frame count") }
    print("Wrote \(result.frames) frames with \(job.workers.count) workers and \(result.audioClips) audio clips")
    print(String(format: "Layout %.3f s | %@", job.layoutSeconds, Monitor.shared.summary()))
    Diagnostics.report()
}

if CommandLine.arguments.dropFirst().first == "--help" {
    print("""
    fastmotion --bundle DIR --comp ID --out FILE.mp4
               [--workers 1...16] [--codec x264|h264|hevc] [--bitrate 6M]
               [--frames FIRST-LAST] [--props JSON]
    """)
    exit(0)
}

let startTime = ProcessInfo.processInfo.systemUptime
do {
    let options = try Options(Array(CommandLine.arguments.dropFirst()))
    Session.begin(background: false, limits: .from(args: [:], flags: []))
    try run(Job(options))
    print(String(format: "Total %.3f s", ProcessInfo.processInfo.systemUptime - startTime))
} catch { fail(String(describing: error)) }
