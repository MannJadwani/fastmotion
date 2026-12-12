import simd
import Foundation
import CoreText
import CoreImage
import Metal

/// A narrow native route for animated SVG artwork. Reject the entire SVG if
/// any paint operation is unsupported, so fallback can preserve draw order.
final class VectorMetal {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let wind, parity, fill: MTLDepthStencilState
    private static let shader = """
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 vectorPoint(uint id [[vertex_id]],
                                  device const float2 *points [[buffer(0)]],
                                  constant float2 &scale [[buffer(1)]]) {
            return float4(points[id] * scale - 1.0, 0, 1);
        }
        fragment float4 vectorColor(constant float4 &color [[buffer(0)]]) { return color; }
        """

    typealias FontResolver = (String, Double, Double) -> CTFont
    private let font: FontResolver?

    init?(font: FontResolver? = nil) {
        self.font = font
        guard let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.apple4), device.supportsTextureSampleCount(4),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shader, options: nil) else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "vectorPoint")
        desc.fragmentFunction = library.makeFunction(name: "vectorColor")
        desc.rasterSampleCount = 4
        desc.stencilAttachmentPixelFormat = .stencil8
        let color = desc.colorAttachments[0]!
        color.pixelFormat = .bgra8Unorm
        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .one
        color.sourceAlphaBlendFactor = .one
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        // Each fan increments front faces and decrements back faces without
        // writing color. The cover rectangle paints and clears nonzero samples.
        func state(_ front: MTLStencilOperation, _ back: MTLStencilOperation) -> MTLDepthStencilState? {
            func face(_ op: MTLStencilOperation) -> MTLStencilDescriptor {
                let face = MTLStencilDescriptor()
                face.stencilCompareFunction = op == .zero ? .notEqual : .never
                face.stencilFailureOperation = op
                face.depthStencilPassOperation = .zero
                return face
            }
            let d = MTLDepthStencilDescriptor()
            d.frontFaceStencil = face(front)
            d.backFaceStencil = face(back)
            return device.makeDepthStencilState(descriptor: d)
        }
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc),
              let wind = state(.incrementWrap, .decrementWrap),
              let parity = state(.invert, .invert),
              let fill = state(.zero, .zero) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        self.wind = wind
        self.parity = parity
        self.fill = fill
    }

    func render(svg: String, size: CGSize, matrix: CGAffineTransform, viewport: CGSize) -> CIImage? {
        guard size.width >= 1, size.height >= 1, size.width <= 8192, size.height <= 8192,
              size.width * size.height <= 4096 * 2160, size.width.rounded() == size.width,
              size.height.rounded() == size.height, viewport.width > 0, viewport.height > 0,
              viewport.width.isFinite, viewport.height.isFinite, svg.utf8.count <= 4 << 20,
              !svg.contains("<!"), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let scene = VectorScene(matrix, viewport, size, font)
        let parser = XMLParser(data: Data(svg.utf8))
        parser.delegate = scene
        parser.externalEntityResolvingPolicy = .never
        guard parser.parse(), scene.valid else { return nil }
        if scene.draws.isEmpty { return CIImage(color: .clear).cropped(to: CGRect(origin: .zero, size: size)) }
        let w = Int(size.width), h = Int(size.height)
        func texture(_ format: MTLPixelFormat, resolve: Bool = false) -> MTLTexture? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            desc.usage = resolve ? [.renderTarget, .shaderRead] : [.renderTarget]
            desc.storageMode = resolve ? .private : .memoryless
            desc.textureType = resolve ? .type2D : .type2DMultisample
            desc.sampleCount = resolve ? 1 : 4
            return device.makeTexture(descriptor: desc)
        }
        guard let output = texture(.bgra8Unorm, resolve: true), let ms = texture(.bgra8Unorm),
              let stencil = texture(.stencil8), let command = queue.makeCommandBuffer(),
              let vertices = device.makeBuffer(bytes: scene.points, length: scene.points.count * MemoryLayout<SIMD2<Float>>.stride) else { return nil }
        let pass = MTLRenderPassDescriptor()
        let attachment = pass.colorAttachments[0]!
        attachment.texture = ms
        attachment.resolveTexture = output
        attachment.loadAction = .clear
        attachment.clearColor = MTLClearColorMake(0, 0, 0, 0)
        attachment.storeAction = .multisampleResolve
        pass.stencilAttachment.texture = stencil
        pass.stencilAttachment.loadAction = .clear
        pass.stencilAttachment.storeAction = .dontCare
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(vertices, offset: 0, index: 0)
        // Metal textures enter Core Image bottom-up. Map CSS y=0 to NDC -1.
        var scale = SIMD2<Float>(2 / Float(w), 2 / Float(h))
        encoder.setVertexBytes(&scale, length: MemoryLayout.size(ofValue: scale), index: 1)
        var previous = CGRect.null
        for draw in scene.draws {
            let clip = draw.clip
            if previous != clip {
                encoder.setScissorRect(MTLScissorRect(x: Int(clip.minX), y: h - Int(clip.maxY),
                                                      width: Int(clip.width), height: Int(clip.height)))
                previous = clip
            }
            var color = draw.color
            encoder.setFragmentBytes(&color, length: MemoryLayout.size(ofValue: color), index: 0)
            encoder.setDepthStencilState(draw.evenOdd ? parity : wind)
            encoder.drawPrimitives(type: .triangle, vertexStart: draw.start, vertexCount: draw.end - draw.start)
            encoder.setDepthStencilState(fill)
            encoder.drawPrimitives(type: .triangle, vertexStart: draw.end, vertexCount: 6)
        }
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { return nil }
        return CIImage(mtlTexture: output, options: [.colorSpace: space])
    }
}

// The reel's brushes are sampled polylines. Read those as UTF-8 directly,
// leaving curves and arcs to the full SVG renderer.
private struct VectorPath {
    let bytes: [UInt8]
    var i = 0
    var index: UInt8 { i < bytes.count ? bytes[i] : 0 }
    mutating func spaces() {
        while index == 32 || index == 9 || index == 10 || index == 13 { i += 1 }
    }
    mutating func number(separator: Bool = true) -> Double? {
        spaces()
        if separator && index == 44 { i += 1; spaces() }
        let negative = index == 45
        if negative || index == 43 { i += 1 }
        var value = 0.0, unit = 1.0
        let start = i
        while index >= 48 && index <= 57 { value = value * 10 + Double(index - 48); i += 1 }
        if index == 46 {
            i += 1
            while index >= 48 && index <= 57 {
                value = value * 10 + Double(index - 48)
                unit *= 10
                i += 1
            }
        }
        guard i > start, !(i == start + 1 && bytes[start] == 46), (value / unit) <= 1e6 else { return nil }
        return (negative ? -value : value) / unit
    }

    mutating func read() -> CGPath? {
        let path = CGMutablePath()
        var command: UInt8 = 0
        var point = CGPoint.zero, start = CGPoint.zero, count = 0
        spaces()
        guard index == 77 || index == 109 else { return nil }
        while i < bytes.count {
            let explicit = index >= 65
            if explicit { command = index; i += 1 }
            let relative = command >= 97
            switch command {
            case 77, 109, 76, 108: // M and L
                guard let x = number(separator: !explicit), let y = number() else { return nil }
                point = CGPoint(x: x + (relative ? point.x : 0), y: y + (relative ? point.y : 0))
                if command == 77 || command == 109 {
                    start = point
                    path.move(to: point)
                    command = relative ? 108 : 76
                } else { path.addLine(to: point) }
            case 72, 104, 86, 118: // H and V
                guard let x = number(separator: !explicit) else { return nil }
                if command == 72 || command == 104 { point.x = x + (relative ? point.x : 0) }
                else { point.y = x + (relative ? point.y : 0) }
                path.addLine(to: point)
            case 90, 122:
                path.closeSubpath()
                point = start
                command = 0
            default: return nil
            }
            count += 1
            guard count <= 16_384 else { return nil }
            spaces()
        }
        return path
    }
}

private final class VectorScene: NSObject, XMLParserDelegate {
    typealias Color = SIMD4<Float>
    typealias Vertex = SIMD2<Float>
    struct Draw {
        let start, end: Int
        let color: Color
        let evenOdd: Bool
        let clip: CGRect
    }
    private struct Style {
        var matrix: CGAffineTransform
        var clip: CGRect
        var tag = "svg"
        var fill = Color(0, 0, 0, 1), stroke = Color.zero
        var fillAlpha: Float = 1, strokeAlpha: Float = 1
        var width = 1.0
        var cap: CGLineCap = .butt
        var join: CGLineJoin = .miter
        var evenOdd = false
    }
    private let matrix: CGAffineTransform, viewport: CGSize
    private var stack = [Style]()
    private let font: VectorMetal.FontResolver?
    private var clips = [String: CGRect]()
    private var clipID = ""
    private var label: Label?
    private var clip: CGRect
    var valid = true
    var points = [Vertex]()
    var draws = [Draw]()
    init(_ matrix: CGAffineTransform, _ viewport: CGSize, _ size: CGSize, _ font: VectorMetal.FontResolver?) {
        self.font = font
        self.matrix = matrix
        self.viewport = viewport
        clip = CGRect(origin: .zero, size: size)
    }

    private func add(_ path: CGPath, _ matrix: CGAffineTransform, _ color: Color,
                     evenOdd: Bool = false) -> Bool {
        guard let clip = stack.last?.clip, color.w > 0, !clip.isEmpty else { return true }
        let start = points.count
        var first = Vertex.zero, last = Vertex.zero, count = 0
        var lo = Vertex(repeating: .infinity), hi = -lo
        path.applyWithBlock { ptr in
            guard self.valid else { return }
            let e = ptr.pointee
            if e.type == .closeSubpath { count = 0; return }
            guard e.type == .moveToPoint || e.type == .addLineToPoint,
                  self.points.count < 2_000_000 else { self.valid = false; return }
            let p = e.points[0].applying(matrix)
            guard abs(p.x) < 1e6, abs(p.y) < 1e6 else { self.valid = false; return }
            let v = Vertex(Float(p.x), Float(p.y))
            lo = simd_min(lo, v)
            hi = simd_max(hi, v)
            if e.type == .moveToPoint { count = 0 }
            if count == 0 { first = v }
            if count >= 2 {
                self.points.append(first)
                self.points.append(last)
                self.points.append(v)
            }
            last = v
            count += 1
        }
        guard valid else { return false }
        guard points.count > start else { return true }
        if lo.x >= Float(clip.maxX) || lo.y >= Float(clip.maxY) || hi.x <= Float(clip.minX) || hi.y <= Float(clip.minY) {
            points.removeLast(points.count - start)
            return true
        }
        let end = points.count
        draws.append(Draw(start: start, end: end, color: color * Color(color.w, color.w, color.w, 1), evenOdd: evenOdd, clip: clip))
        points.append(contentsOf: [lo, Vertex(hi.x, lo.y), hi, lo, hi, Vertex(lo.x, hi.y)])
        return true
    }

    private func values(_ value: String) -> [Double]? {
        var result = [Double]()
        for part in value.split(whereSeparator: { $0 == "," || $0.isWhitespace }) {
            guard let n = Double(part), abs(n) <= 1e6, result.count < 6 else { return nil }
            result.append(n)
        }
        return result
    }

    private func transform(_ raw: String, _ parent: CGAffineTransform) -> CGAffineTransform? {
        var result = parent
        var rest = raw[...]
        while !rest.isEmpty {
            guard let open = rest.firstIndex(of: "("), let close = rest[open...].firstIndex(of: ")"),
                  let v = values(String(rest[rest.index(after: open)..<close])) else { return nil }
            let op = rest[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
            switch (op, v.count) {
            case ("translate", 1...2): result = result.translatedBy(x: v[0], y: v.count == 1 ? 0 : v[1])
            case ("scale", 1...2): result = result.scaledBy(x: v[0], y: v.last!)
            case ("rotate", 1), ("rotate", 3):
                if v.count == 3 { result = result.translatedBy(x: v[1], y: v[2]) }
                result = result.rotated(by: v[0] * .pi / 180)
                if v.count == 3 { result = result.translatedBy(x: -v[1], y: -v[2]) }
            case ("matrix", 6):
                result = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]).concatenating(result)
            default: return nil
            }
            rest = rest[rest.index(after: close)...].drop(while: { $0.isWhitespace || $0 == "," })
        }
        return result
    }

    private func parseColor(_ value: String) -> Color? {
        switch value {
        case "none", "transparent": return .zero
        case "black": return Color(0, 0, 0, 1)
        case "white": return Color(repeating: 1)
        case "red": return Color(1, 0, 0, 1)
        case "blue": return Color(0, 0, 1, 1)
        default: break
        }
        guard value.hasPrefix("#") else { return nil }
        let hex = value.dropFirst()
        guard var n = UInt32(hex, radix: 16) else { return nil }
        switch hex.utf8.count {
        case 3, 4:
            if hex.utf8.count == 3 { n = n << 4 | 15 }
            return Color(Float(n >> 12), Float(n >> 8 & 15), Float(n >> 4 & 15), Float(n & 15)) / 15
        case 6, 8:
            if hex.utf8.count == 6 { n = n << 8 | 255 }
            return Color(Float(n >> 24), Float(n >> 16 & 255), Float(n >> 8 & 255), Float(n & 255)) / 255
        default: return nil
        }
    }

    private func root(_ attrs: inout [String: String]) -> Style? {
        let overflow = attrs.removeValue(forKey: "overflow") ?? "hidden"
        guard overflow == "visible" || overflow == "hidden" else { return nil }
        if overflow == "hidden" {
            guard matrix.b == 0, matrix.c == 0 else { return nil }
            clip = clip.intersection(CGRect(origin: .zero, size: viewport).applying(matrix))
            guard clip.isEmpty || clip.integral == clip else { return nil }
        }
        var m = matrix
        let aspect = attrs.removeValue(forKey: "preserveAspectRatio") ?? "xMidYMid meet"
        if let viewBox = attrs.removeValue(forKey: "viewBox") {
            guard let v = values(viewBox), v.count == 4, v[2] > 0, v[3] > 0 else { return nil }
            var sx = viewport.width / v[2], sy = viewport.height / v[3]
            if aspect == "xMidYMid meet" || aspect == "xMidYMid" {
                sx = min(sx, sy)
                sy = sx
                m = m.translatedBy(x: (viewport.width - v[2] * sx) / 2, y: (viewport.height - v[3] * sy) / 2)
            } else if aspect != "none" { return nil }
            m = m.scaledBy(x: sx, y: sy).translatedBy(x: -v[0], y: -v[1])
        }
        for name in ["xmlns", "width", "height", "position", "top", "left", "bottom", "right"] { attrs[name] = nil }
        return Style(matrix: m, clip: clip)
    }

    private func push(_ element: String, _ attributes: [String: String]) -> Bool {
        guard stack.count < 64 else { return false }
        var attrs = attributes
        if let style = attrs.removeValue(forKey: "style") {
            for item in style.split(separator: ";") {
                guard let colon = item.firstIndex(of: ":") else { return false }
                let name = item[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
                let value = item[item.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                // CSS transforms and root opacity are applied by layout.
                if stack.isEmpty && ["transform", "transform-origin", "opacity"].contains(name) { continue }
                attrs[name] = value
            }
        }
        var style: Style
        if stack.isEmpty {
            guard element == "svg", let base = root(&attrs) else { return false }
            style = base
        } else {
            guard let parent = stack.last else { return false }
            style = parent
            style.tag = element
            if ["defs", "clipPath", "rect"].contains(element) {
                guard defineClip(parent.tag, element, attrs) else { return false }
                stack.append(style)
                return true
            }
            guard ["svg", "g"].contains(parent.tag), ["g", "path", "text"].contains(element) else { return false }
            if element == "text" {
                guard let label = Label(&attrs) else { return false }
                self.label = label
            }
        }
        let d = element == "path" ? attrs.removeValue(forKey: "d") : nil
        let clipPath = attrs.removeValue(forKey: "clip-path")
        var opacity: Float = 1
        for (name, value) in attrs {
            switch name {
            case "id", "aria-hidden", "role": continue
            case "transform":
                guard let m = transform(value, style.matrix) else { return false }
                style.matrix = m
            case "fill", "stroke":
                guard let c = parseColor(value) else { return false }
                if name == "fill" { style.fill = c } else { style.stroke = c }
            case "fill-rule":
                guard value == "nonzero" || value == "evenodd" else { return false }
                style.evenOdd = value == "evenodd"
            case "fill-opacity", "stroke-opacity", "opacity":
                guard let a = Float(value), a >= 0, a <= 1 else { return false }
                if name == "opacity" { opacity = a }
                else if name == "fill-opacity" { style.fillAlpha = a }
                else { style.strokeAlpha = a }
            case "stroke-width":
                guard let w = Double(value), w >= 0, w <= 4096 else { return false }
                style.width = w
            case "stroke-linecap":
                guard let cap = ["round": CGLineCap.round, "butt": .butt, "square": .square][value] else { return false }
                style.cap = cap
            case "stroke-linejoin":
                guard let join = ["round": CGLineJoin.round, "bevel": .bevel, "miter": .miter][value] else { return false }
                style.join = join
            default: return false
            }
        }
        if let ref = clipPath {
            guard ref.hasPrefix("url(#"), ref.hasSuffix(")"),
                  let rect = clips[String(ref.dropFirst(5).dropLast())],
                  style.matrix.b == 0, style.matrix.c == 0 else { return false }
            style.clip = style.clip.intersection(rect.applying(style.matrix))
            guard style.clip.isEmpty || style.clip.integral == style.clip else { return false }
        }
        // Group opacity applies after compositing overlapping children.
        guard opacity == 1 || (element == "path" && (style.fill.w == 0 || style.stroke.w == 0)) else { return false }
        stack.append(style)
        guard let d, !d.isEmpty else { return true }
        var reader = VectorPath(bytes: Array(d.utf8))
        guard let path = reader.read() else { return false }
        var fill = style.fill, stroke = style.stroke
        fill.w *= style.fillAlpha * opacity
        stroke.w *= style.strokeAlpha * opacity
        guard add(path, style.matrix, fill, evenOdd: style.evenOdd) else { return false }
        if stroke.w > 0, style.width > 0 {
            let m = style.matrix
            let scale = max(hypot(m.a, m.b), hypot(m.c, m.d))
            guard scale <= 64 else { return false }
            let outline = path.copy(strokingWithWidth: style.width, lineCap: style.cap, lineJoin: style.join, miterLimit: 4)
            return add(outline.flattened(threshold: 0.1 / max(scale, 1)), m, stroke)
        }
        return true
    }

    // Only plain user-space rectangle masks are exact Metal scissors.
    private func defineClip(_ parent: String, _ node: String, _ attrs: [String: String]) -> Bool {
        switch (parent, node) {
        case ("svg", "defs"), ("g", "defs"): return attrs.isEmpty
        case ("defs", "clipPath"):
            guard attrs.count == 1, let id = attrs["id"], !id.isEmpty, clips[id] == nil else { return false }
            clipID = id
        case ("clipPath", "rect"):
            guard clips[clipID] == nil, attrs.keys.allSatisfy({ ["x","y","width","height"].contains($0) }),
                  let x = Double(attrs["x"] ?? "0"), let y = Double(attrs["y"] ?? "0"),
                  let w = Double(attrs["width"] ?? ""), let h = Double(attrs["height"] ?? ""),
                  x.isFinite, y.isFinite, w.isFinite, h.isFinite, w >= 0, h >= 0 else { return false }
            clips[clipID] = CGRect(x: x, y: y, width: w, height: h)
        default: return false
        }
        return true
    }

    private struct Label {
        let x, y, weight, size, spacing, anchor: Double
        let family: String
        var text = ""
        init?(_ a: inout [String: String]) {
            guard let x = Double(a.removeValue(forKey: "x") ?? "0"),
                  let y = Double(a.removeValue(forKey: "y") ?? "0"),
                  let size = Double(a.removeValue(forKey: "font-size") ?? ""),
                  let weight = Double(a.removeValue(forKey: "font-weight") ?? "400"),
                  let spacing = Double(a.removeValue(forKey: "letter-spacing") ?? "0"),
                  let family = a.removeValue(forKey: "font-family"),
                  let anchor = ["start": 0.0, "middle": 0.5, "end": 1.0][a.removeValue(forKey: "text-anchor") ?? "start"],
                  x.isFinite, y.isFinite, size > 0, size <= 1024, weight >= 1, weight <= 1000,
                  abs(spacing) <= 1024 else { return nil }
            self.x = x
            self.y = y
            self.size = size
            self.weight = weight
            self.spacing = spacing
            self.family = family
            self.anchor = anchor
        }
    }

    private func paintLabel(_ label: Label) -> Bool {
        guard let font, let style = stack.last, style.stroke.w == 0,
              label.text.utf8.allSatisfy({ (32...126).contains($0) }) else { return false }
        let face = font(label.family, label.weight, label.size)
        let text = label.text.split(separator: " ").joined(separator: " ")
        var attrs = [NSAttributedString.Key(kCTFontAttributeName as String): face as Any]
        if label.spacing != 0 { attrs[NSAttributedString.Key(kCTKernAttributeName as String)] = label.spacing }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let x = label.x - label.anchor * CTLineGetTypographicBounds(line, nil, nil, nil)
        var color = style.fill
        color.w *= style.fillAlpha
        let path = CGMutablePath()
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(), &glyphs)
            CTRunGetPositions(run, CFRange(), &positions)
            let runFont = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
            for i in glyphs.indices {
                guard let glyph = CTFontCreatePathForGlyph(runFont, glyphs[i], nil) else { continue }
                let pos = positions[i]
                let t = CGAffineTransform(translationX: x + pos.x, y: label.y - pos.y).scaledBy(x: 1, y: -1)
                path.addPath(glyph, transform: t)
            }
        }
        return add(path.flattened(threshold: 0.06), style.matrix, color)
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        if !push(name, attributes) { valid = false; parser.abortParsing() }
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if elementName == "text", let label {
            if !paintLabel(label) { valid = false; parser.abortParsing() }
            self.label = nil
        }
        _ = stack.popLast()
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if label != nil, label!.text.utf8.count + string.utf8.count <= 1024 {
            label?.text += string
        } else if !string.allSatisfy({ $0.isWhitespace }) {
            valid = false
            parser.abortParsing()
        }
    }
}
