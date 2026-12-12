import CoreImage
import CoreGraphics
import Foundation
import ImageIO

/// A filter is accepted as a unit. Unknown primitives, filter spaces or
/// references must go back to WebKit with the original definitions in scope.
struct FilterGraph {
    typealias Attr = [String: String]
    struct Node {
        let kind: String
        let attr: Attr
    }
    /// For a CSS group, rotated and translated children can paint outside
    /// the parent layout box. Include that visible ink before resolving the
    /// filter percentages. Absolute user-space filters retain their own crop.
    func bounds(_ size: CGSize, including ops: [[String: Any]]) -> CGRect? {
        let attr = attributes
        let units = attr["filterUnits"] ?? "objectBoundingBox"
        guard units == "objectBoundingBox" || units == "userSpaceOnUse" else { return nil }
        var content = CGRect(origin: .zero, size: size)
        if units == "objectBoundingBox" {
            for op in ops {
                guard let b = op["b"] as? [Double], b.count == 4,
                      b.allSatisfy({ $0.isFinite }) else { continue }
                var ink = CGRect(x: b[0], y: b[1], width: b[2], height: b[3])
                for clip in op["c"] as? [[Double]] ?? [] where clip.count >= 4 {
                    ink = ink.intersection(CGRect(x: clip[0], y: clip[1], width: clip[2], height: clip[3]))
                }
                if !ink.isEmpty { content = content.union(ink) }
            }
        }
        let viewport = content.size
        func unit(_ raw: String?, _ size: Double) -> Double? {
            guard let raw else { return nil }
            if raw.hasSuffix("%"), let n = Double(raw.dropLast()), n.isFinite { return n / 100 * size }
            guard let n = Double(raw), n.isFinite else { return nil }
            return units == "objectBoundingBox" ? n * size : n
        }
        guard let x = unit(attr["x"] ?? "-10%", viewport.width),
              let y = unit(attr["y"] ?? "-10%", viewport.height),
              let w = unit(attr["width"] ?? "120%", viewport.width),
              let h = unit(attr["height"] ?? "120%", viewport.height), w > 0, h > 0 else { return nil }
        guard [x,y,w,h].allSatisfy({ $0.isFinite && abs($0) <= 16384 }) else { return nil }
        let box = CGRect(x: x + content.minX, y: y + content.minY, width: w, height: h).integral
        guard box.width <= 8192, box.height <= 8192, box.width * box.height <= 4096 * 2160 else { return nil }
        return box
    }
    var attributes: Attr
    var nodes = [Node]()
    var valid = true
}

private final class GraphParser: NSObject, XMLParserDelegate {
    private var filter: FilterGraph?
    private var result = [String: FilterGraph]()
    private var depth = 0
    func read(_ markup: String) -> [String: FilterGraph] {
        guard markup.utf8.count < 2 << 20, !markup.contains("<!") else { return [:] }
        let parser = XMLParser(data: Data(markup.utf8))
        parser.delegate = self
        parser.externalEntityResolvingPolicy = .never
        return parser.parse() ? result : [:]
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes attrs: [String: String]) {
        if depth > 0 {
            if depth > 1 || (filter?.nodes.count ?? 0) >= 32 {
                filter?.valid = false
            } else {
                filter?.nodes.append(.init(kind: name, attr: attrs))
            }
            depth += 1
        } else if name == "filter" {
            filter = FilterGraph(attributes: attrs)
            depth = 1
        }
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard depth > 0 else { return }
        depth -= 1
        guard depth == 0, let graph = filter else { return }
        if graph.valid, let id = graph.attributes["id"], result[id] == nil { result[id] = graph }
        filter = nil
    }
}

final class LayerEffects {
    private static let enabled = ProcessInfo.processInfo.environment["FASTMOTION_METAL"] != "off"
    private lazy var vectors = Self.enabled ? VectorMetal { [fonts] family, weight, size in
        fonts.attributed("M", family, weight, size, false, CGColor(gray: 0, alpha: 1), 0).1
    } : nil
    private let fonts: FontRegistry
    private var sources = [String]()
    private var graphs = [String: FilterGraph]()
    private let parsed = ByteLRU<[String: FilterGraph]>(maxBytes: 4 << 20, maxCount: 64)
    private let images = ByteLRU<CIImage>(maxBytes: 96 << 20, maxCount: 48)
    private let filters = MetalFilters()
    private(set) var vectorCount = 0, filterCount = 0
    private(set) var vectorSeconds = 0.0, filterSeconds = 0.0

    init(_ fonts: FontRegistry) { self.fonts = fonts }

    func vector(_ box: Box, size: CGSize, matrix: CGAffineTransform, viewport: CGSize) -> CIImage? {
        guard box.tag == "svg", let svg = box.markup, let vectors else { return nil }
        let start = ProcessInfo.processInfo.systemUptime
        defer { vectorSeconds += ProcessInfo.processInfo.systemUptime - start }
        guard let layer = vectors.render(svg: svg, size: size, matrix: matrix, viewport: viewport) else { return nil }
        vectorCount += 1
        return layer
    }

    func definition(_ value: String?, in defs: [String]) -> FilterGraph? {
        guard Self.enabled, let value, value.hasPrefix("url(#"), value.hasSuffix(")"),
              filters.available else { return nil }
        if defs != sources {
            sources = defs
            graphs.removeAll(keepingCapacity: true)
            for svg in defs {
                if let cache = parsed.get(svg) { graphs.merge(cache) { first, _ in first }; continue }
                let parts = GraphParser().read(svg)
                parsed.set(svg, parts, cost: svg.utf8.count * 4)
                graphs.merge(parts) { first, _ in first }
            }
        }
        return graphs[String(value.dropFirst(5).dropLast())]
    }

    static func inset(_ value: String, _ bounds: CGSize, _ cx: CSS.Ctx) -> CGRect? {
        guard value.hasPrefix("inset("), value.hasSuffix(")") else { return nil }
        let part = String(value.dropFirst(6).dropLast())
        guard !part.contains("round"), CSS.splitSpaces(part).count <= 4,
              let sides = CSS.box4(part), sides.count == 4 else { return nil }
        func length(_ i: Int) -> Double? {
            CSS.resolve(CSS.length(sides[i], cx), i % 2 == 0 ? bounds.height : bounds.width)
        }
        guard let top = length(0), let right = length(1), let bottom = length(2), let left = length(3) else { return nil }
        return CGRect(x: left, y: top, width: max(0, bounds.width - left - right),
                      height: max(0, bounds.height - top - bottom))
    }

    private func asset(_ href: String) -> CIImage? {
        if let old = images.get(href) { return old }
        guard let url = URL(string: href), url.isFileURL, let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        let image = CIImage(cgImage: cg)
        images.set(href, image, cost: cost(image))
        return image
    }

    /// All computations use sRGB premultiplied pixels in the element's local space.
    /// The parent transform, opacity and clip are applied only after its final node.
    func apply(_ graph: FilterGraph, source: CIImage, region: CGRect) -> CIImage? {
        let attr = graph.attributes
        let area = source.extent
        guard attr["color-interpolation-filters"] == "sRGB",
              (attr["primitiveUnits"] ?? "userSpaceOnUse") == "userSpaceOnUse",
              attr["filterRes"] == nil, attr["href"] == nil, !graph.nodes.isEmpty,
              area.origin == .zero, area.width <= 8192, area.height <= 8192,
              area.width * area.height <= 4096 * 2160 else { return nil }
        let start = ProcessInfo.processInfo.systemUptime
        defer { filterSeconds += ProcessInfo.processInfo.systemUptime - start }
        func number(_ s: String?) -> Float? {
            guard let s, let n = Float(s), n.isFinite, abs(n) < 1_000_000 else { return nil }
            return n
        }
        func numbers(_ s: String?) -> [Float]? {
            guard let s else { return nil }
            let words = s.split { $0 == "," || $0.isWhitespace }
            let values = words.compactMap { number(String($0)) }
            return values.count == words.count ? values : nil
        }
        let alpha = source.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0)])
        var named = ["SourceGraphic": source, "SourceAlpha": alpha]
        var previous = source
        for node in graph.nodes {
            let a = node.attr
            guard a["color-interpolation-filters"] == nil || a["color-interpolation-filters"] == "sRGB",
                  a["style"] == nil, a["primitiveUnits"] == nil else { return nil }
            if node.kind != "feImage", ["x", "y", "width", "height"].contains(where: { a[$0] != nil }) { return nil }
            guard let input = a["in"].map({ named[$0] }) ?? previous else { return nil }
            var params = MetalFilters.Parameters()
            var second: CIImage?
            var image: CIImage?
            switch node.kind {
            case "feTurbulence":
                guard a["type"] == "fractalNoise", (a["stitchTiles"] ?? "noStitch") == "noStitch",
                      let freq = numbers(a["baseFrequency"]), (1...2).contains(freq.count),
                      freq.allSatisfy({ $0 >= 0 && $0 <= 8 }), let seed = number(a["seed"] ?? "0"),
                      let octaves = Int(a["numOctaves"] ?? "1"), (1...8).contains(octaves) else { return nil }
                image = filters.noise(area: area, frequency: SIMD2(freq[0], freq.last!),
                                      octaves: octaves, seed: Int(seed), origin: region.origin)
            case "feDisplacementMap":
                guard let ref = a["in2"], let map = named[ref], let s = number(a["scale"] ?? "0"),
                      abs(s) <= 1024, let xc = ["R","G","B","A"].firstIndex(of: a["xChannelSelector"] ?? "A"),
                      let yc = ["R","G","B","A"].firstIndex(of: a["yChannelSelector"] ?? "A") else { return nil }
                second = map
                params.op = SIMD4(1, s, Float(xc), Float(yc))
            case "feConvolveMatrix":
                guard let kernel = numbers(a["kernelMatrix"]), kernel.count == 9,
                      ["3","3 3"].contains(a["order"] ?? "3"),
                      a["kernelUnitLength"] == nil, (a["targetX"] ?? "1") == "1", (a["targetY"] ?? "1") == "1",
                      (a["preserveAlpha"] ?? "false") == "false",
                      ["none","duplicate"].contains(a["edgeMode"] ?? "duplicate"),
                      let bias = number(a["bias"] ?? "0") else { return nil }
                let total = kernel.reduce(0, +)
                guard let divisor = number(a["divisor"] ?? String(total == 0 ? 1 : total)), divisor != 0 else { return nil }
                params.op = SIMD4(2, a["edgeMode"] == "none" ? 0 : 1, bias, 0)
                for i in 0..<9 { params.coeff[i] = kernel[8-i] / divisor }
            case "feColorMatrix":
                guard (a["type"] ?? "matrix") == "matrix", let v = numbers(a["values"]), v.count == 20 else { return nil }
                params.op.x = 3
                params.coeff = v
            case "feComposite":
                guard let ref = a["in2"], let other = named[ref] else { return nil }
                second = other
                switch a["operator"] ?? "over" {
                case "arithmetic":
                    params.op.x = 4
                    for j in 0..<4 {
                        guard let k = number(a["k\(j+1)"] ?? "0") else { return nil }
                        params.coeff[j] = k
                    }
                case "in": params.op.x = 5
                case "over": params.op.x = 6
                default: return nil
                }
            case "feImage":
                guard let src = a["href"] ?? a["xlink:href"], let tile = asset(src), a["preserveAspectRatio"] == "none",
                      let left = number(a["x"] ?? "0"), let top = number(a["y"] ?? "0"),
                      let width = number(a["width"]), let height = number(a["height"]), width > 0, height > 0 else { return nil }
                let scale = CGAffineTransform(scaleX: Double(width) / tile.extent.width,
                                              y: Double(height) / tile.extent.height)
                image = tile.transformed(by: scale).transformed(by: CGAffineTransform(
                    translationX: Double(left) - region.minX, y: region.maxY - Double(height + top))).cropped(to: area)
            default: return nil
            }
            guard let output = image ?? filters.process(input, second, params: params, area: area) else { return nil }
            previous = output
            if let id = a["result"] { named[id] = output }
        }
        filterCount += 1
        return previous.cropped(to: area)
    }
}
