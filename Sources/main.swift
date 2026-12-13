import Foundation
import Metal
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
    let muted: Bool

    init(_ args: [String]) throws {
        let names = ["--bundle", "--comp", "--out", "--workers", "--codec", "--bitrate", "--frames", "--props"]
        var fields: [String: String] = [:]
        var iter = args.makeIterator()
        while let key = iter.next() {
            if key == "--muted", fields[key] == nil {
                fields[key] = "true"
                continue
            }
            guard names.contains(key), let value = iter.next(), !value.hasPrefix("--"),
                  fields[key] == nil else { throw RenderError("Invalid or duplicate option \(key)") }
            fields[key] = value
        }
        guard let path = fields["--bundle"], let comp = fields["--comp"], let out = fields["--out"],
              let n = Int(fields["--workers"] ?? "4"), (1...16).contains(n) else {
            throw RenderError("Specify --bundle DIR --comp ID --out FILE.mp4 and optionally --workers 1...16")
        }
        muted = fields["--muted"] != nil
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
        if let mode = ProcessInfo.processInfo.environment["FASTMOTION_X264"],
           !["fast", "classic"].contains(mode) {
            throw RenderError("FASTMOTION_X264 must be fast or classic")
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
    let direct: DirectMetal?
    let animation: Animation?
    private(set) var nativeFrames = 0
    private(set) var completed = 0
    private var fontsSeen = Set<Data>()
    private var lastTree: String?
    private var ops: [[String: Any]] = []
    private(set) var failure: Error?
    private(set) var layoutSeconds = 0.0
    private(set) var paintSeconds = 0.0
    private(set) var submitSeconds = 0.0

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
        front.layerPainter = painter
        let cache = ProcessInfo.processInfo.environment["FASTMOTION_CACHE"] ?? "all"
        guard ["off", "layout", "gpu", "all"].contains(cache) else {
            throw RenderError("FASTMOTION_CACHE must be off, layout, gpu or all")
        }
        if cache == "layout" || cache == "all" { front.state = LayoutState(width: w, height: h) }
        if cache == "gpu" || cache == "all" { painter.layerCache = LayerCache() }
        let metal = ProcessInfo.processInfo.environment["FASTMOTION_METAL"] ?? "auto"
        let native = ProcessInfo.processInfo.environment["FASTMOTION_NATIVE"] ?? "auto"
        guard ["auto", "off"].contains(metal), ["auto", "off"].contains(native) else {
            throw RenderError("FASTMOTION_METAL and FASTMOTION_NATIVE must be auto or off")
        }
        animation = native == "auto" && front.state != nil ? Animation(bundle: options.bundle, comp: c) : nil
        direct = JPEGCapture.executable == nil && metal == "auto" && options.codec == "x264" && painter.layerCache != nil
            ? DirectMetal(width: c.width, height: c.height) : nil
        try FileManager.default.createDirectory(at: options.output.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        encoder = try FrameEncoder(ctx: context, width: c.width, height: c.height, fps: c.fps,
                                   out: options.output, codec: options.codec, bitrate: options.bitrate,
                                   inFlight: direct != nil ? 12 : 6,
                                   encoderThreads: direct != nil ? min(12, ProcessInfo.processInfo.activeProcessorCount) : 8)
    }

    // Only the calling thread touches native caches, video decoding and the writer.
    func consume(_ packet: Packet) -> Bool {
        do {
            let sample = try packet.result.get()
            for face in sample.fonts {
                let key = try JSONSerialization.data(withJSONObject: face, options: .sortedKeys)
                if fontsSeen.insert(key).inserted {
                    front.addFont(face)
                    painter.layerCache?.invalidate()
                    direct?.invalidate()
                    lastTree = nil
                }
            }
            // A VM's change flag compares with its own previous frame, which
            // can be several frames old. Compare adjacent frames in output order.
            let tree = sample.frame.tree
            if lastTree?.utf8.elementsEqual(tree.utf8) != true {
                let start = ProcessInfo.processInfo.systemUptime
                ops = front.displayList(tree, previous: lastTree)
                layoutSeconds += ProcessInfo.processInfo.systemUptime - start
                lastTree = tree
            } else if painter.layerCache != nil {
                let start = ProcessInfo.processInfo.systemUptime
                if encoder.appendHeld(assets: sample.frame.assets) {
                    submitSeconds += ProcessInfo.processInfo.systemUptime - start
                    completed += 1
                    return true
                }
            }
            draw(sample.frame.assets)
            return true
        } catch {
            failure = error
            return false
        }
    }

    private func draw(_ assets: [[String: Any]]) {
        let paintStart = ProcessInfo.processInfo.systemUptime
        painter.retained.removeAll(keepingCapacity: true)
        if direct?.append(ops: ops, painter: painter, encoder: encoder, assets: assets) == true {
            submitSeconds += ProcessInfo.processInfo.systemUptime - paintStart
        } else {
            let image = painter.frame(ops)
            let submitStart = ProcessInfo.processInfo.systemUptime
            paintSeconds += submitStart - paintStart
            encoder.append(image, keep: painter.retained, assets: assets)
            submitSeconds += ProcessInfo.processInfo.systemUptime - submitStart
        }
        completed += 1
    }

    /// Stop at the first unsupported frame. The ordered queue resumes at
    /// exactly that frame, without duplicating earlier output or audio.
    func renderCompiled() throws {
        guard let state = front.state, let animation else { return }
        for frame in frames {
            let keepGoing = try autoreleasepool { () throws -> Bool in
                switch animation.evaluate(frame) {
                case .stop: return false
                case .react:
                    let sample = try workers[0].render(frame, job: self)
                    lastTree = nil
                    guard consume(Packet { sample }) else { throw failure ?? RenderError("Frame failed") }
                    return animation.bind(state, assets: sample.frame.assets)
                case .native:
                    let begin = ProcessInfo.processInfo.systemUptime
                    guard animation.apply(state), let commands = front.repaint() else { return false }
                    layoutSeconds += ProcessInfo.processInfo.systemUptime - begin
                    ops = commands
                    lastTree = nil
                    draw([])
                    nativeFrames += 1
                    return true
                }
            }
            if !keepGoing {
                lastTree = nil
                log("Using React for remaining frames after checking frame \(frame)")
                return
            }
        }
    }

}

func borrow<T: AnyObject>(_ handle: UInt) -> T {
    Unmanaged<T>.fromOpaque(UnsafeRawPointer(bitPattern: handle)!).takeUnretainedValue()
}

final class QueueJob {
    let job: Job
    let first: Int
    init(job: Job, first: Int) { self.job = job; self.first = first }
}

func run(_ job: Job) throws {
    let loopStart = ProcessInfo.processInfo.systemUptime
    try job.renderCompiled()
    let first = job.frames.lowerBound + job.completed
    let remaining = job.frames.count - job.completed
    let context = QueueJob(job: job, first: first)
    let contextHandle = UInt(bitPattern: Unmanaged.passRetained(context).toOpaque())
    defer { Unmanaged<QueueJob>.fromOpaque(UnsafeRawPointer(bitPattern: contextHandle)!).release() }
    let ok = fm_run(contextHandle, UInt(remaining), UInt(job.workers.count), { ctx, lane, offset in
        autoreleasepool {
            let context: QueueJob = borrow(ctx)
            let job = context.job
            let packet = Packet { try job.workers[Int(lane)].render(context.first + Int(offset), job: job) }
            return UInt(bitPattern: Unmanaged.passRetained(packet).toOpaque())
        }
    }, { ctx, _, ptr in
        autoreleasepool {
            let context: QueueJob = borrow(ctx)
            let job = context.job
            return job.consume(borrow(ptr))
        }
    }, { ptr in
        Unmanaged<Packet>.fromOpaque(UnsafeRawPointer(bitPattern: ptr)!).release()
    })
    let loop = ProcessInfo.processInfo.systemUptime - loopStart
    let wait = loop - job.paintSeconds - job.layoutSeconds - job.submitSeconds
    print(String(format: "Consumer loop %.3f s | Paint %.3f s | Submission %.3f s | Wait and overhead %.3f s",
                 loop, job.paintSeconds, job.submitSeconds, wait))
    if let error = job.failure { throw error }
    guard ok else { throw RenderError("Frame queue stopped") }
    if let web = job.front.fallback, web.failures > 0 {
        throw RenderError("Failed to draw \(web.failures) layers")
    }
    let result = try blocking { try await job.encoder.finish(audio: !job.options.muted) }
    guard result.frames == job.frames.count else { throw RenderError("Unexpected frame count") }
    print("Wrote \(result.frames) frames with \(result.audioClips) audio clips")
    if let device = MTLCreateSystemDefaultDevice() { print("Metal device: \(device.name)") }
    print("Native frames: \(job.nativeFrames) | React frames: \(result.frames - job.nativeFrames)")
    print("Direct Metal frames: \(job.direct?.frames ?? 0) | Static textures built: \(job.direct?.rebuilds ?? 0)")
    if JPEGCapture.executable != nil && job.options.codec == "x264" { print("JPEG capture: 80") }
    print("Held frames: \(job.encoder.heldFrames)")
    let fx = job.front.effects
    print(String(format: "Metal vectors: %d (%.3f s) | Filter groups: %d (%.3f s CPU setup)",
                 fx.vectorCount, fx.vectorSeconds, fx.filterCount, fx.filterSeconds))
    if let web = job.front.fallback {
        print("WebKit loads: \(web.navigations) | Snapshots: \(web.renders) | Reused: \(web.hits) | Failures: \(web.failures)")
        print(String(format: "WebKit %.3f s (snapshot %.3f s) | Paint %.3f s | Submit %.3f s",
                     web.seconds, web.snapshotSeconds, job.paintSeconds, job.submitSeconds))

    }
    print(String(format: "Layout %.3f s | %@", job.layoutSeconds - (job.front.fallback?.seconds ?? 0), Monitor.shared.summary()))
    let state = job.front.state
    let layers = job.painter.layerCache
    print("Incremental layouts: \(state?.incremental ?? 0) | Rebuilds: \(state?.rebuilds ?? 0) | Reused boxes: \(state?.reused ?? 0)")
    print("GPU hits: \(layers?.hits ?? 0) | Stored: \(layers?.stores ?? 0) | Bytes: \(layers?.bytes ?? 0)")
    Diagnostics.report()
}

if CommandLine.arguments.dropFirst().first == "--help" {
    print("""
    fastmotion --bundle DIR --comp ID --out FILE.mp4
               [--workers 1...16] [--codec x264|h264|hevc] [--bitrate 6M]
               [--frames FIRST-LAST] [--props JSON] [--muted]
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
