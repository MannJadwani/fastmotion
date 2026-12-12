import CoreImage
import CoreVideo
import Foundation

/// Owned by one painter and accessed on the ordered frame consumer only.
/// Keep clips and opacity outside the textures. Eligible static backgrounds
/// can also share one texture when their entire draw order stays the same.
final class LayerCache {
    private struct Shadow: Hashable {
        let x, y, blur, spread: Double
        let color: String
        let inset: Bool

        init(_ shadow: [String: Any]) {
            x = shadow["x"] as? Double ?? 0
            y = shadow["y"] as? Double ?? 0
            blur = shadow["b"] as? Double ?? 0
            spread = shadow["s"] as? Double ?? 0
            color = shadow["c"] as? String ?? ""
            inset = shadow["ic"] as? Bool ?? false
        }
    }

    // Only values read by Painter.box or applyFilters belong here. Dictionary
    // descriptions are unstable across JS workers and can collide on punctuation.
    struct SpriteKey: Hashable {
        private let bounds: [Double]
        private let radius: Double
        private let ellipse: Bool
        private let background, gradient, borderColor: String?
        private let borderWidth: Double?
        private let shadows: [Shadow]
        private let filters: [String]

        init(_ local: [String: Any]) {
            bounds = local["b"] as! [Double]
            radius = local["r"] as? Double ?? 0
            ellipse = local["ellipse"] as? Bool ?? false
            background = local["bg"] as? String
            gradient = local["gi"] as? String
            let border = local["br"] as? [String: Any]
            borderWidth = border?["w"] as? Double
            borderColor = border?["c"] as? String
            shadows = (local["sh"] as? [[String: Any]] ?? []).map(Shadow.init)
            filters = local["fl"] as? [String] ?? []
        }
    }

    private enum Content: Hashable {
        case box(Double, String?, String?, Double?, String?)
        case text(Data, String, Double, Double, Int, String, Double, TextStroke?, Double?)
    }

    private struct Key: Hashable {
        let bounds: [Double]
        let content: Content
        let shadows: [Shadow]

        init?(_ op: [String: Any]) {
            guard let type = op["t"] as? String, type == "r" || type == "x",
                  op["m"] == nil, op["ellipse"] == nil, op["bf"] == nil, op["bm"] == nil, op["fl"] == nil,
                  let b = op["b"] as? [Double], b.count == 4 else { return nil }
            bounds = b
            if type == "r" {
                // The upstream sprite path already covers small boxes, and
                // plain fills are inexpensive to draw during compositing.
                guard b[2] * b[3] > 320 * 320,
                      op["sh"] != nil || op["br"] != nil || op["gi"] != nil else { return nil }
                let border = op["br"] as? [String: Any]
                content = .box(op["r"] as? Double ?? 0, op["bg"] as? String, op["gi"] as? String,
                               border?["w"] as? Double, border?["c"] as? String)
            } else {
                guard let text = op["s"] as? String, let color = op["col"] as? String else { return nil }
                content = .text(Data(text.utf8), op["ff"] as? String ?? "", op["fw"] as? Double ?? 400,
                                op["fs"] as? Double ?? 16, op["fi"] as? Int ?? 0, color, op["ls"] as? Double ?? 0, TextStroke(op), op["asc"] as? Double)
            }
            shadows = (op[type == "r" ? "sh" : "ts"] as? [[String: Any]] ?? []).map(Shadow.init)
        }
    }

    private struct Entry {
        let image: CIImage
        let size: Int
        var used: Int
    }

    private let budget = 96 << 20
    private let limit = 128
    private var entries = [Key: Entry]()
    private var previous = Set<Key>()
    private var current = Set<Key>()
    private var prefix = [Key]()
    private var repeats = 0
    private var background: Entry?
    private var tick = 0
    private(set) var bytes = 0
    private(set) var hits = 0
    private(set) var stores = 0

    func invalidate() {
        entries.removeAll()
        prefix.removeAll()
        repeats = 0
        background = nil
        previous.removeAll()
        current.removeAll()
        bytes = 0
    }

    func beginFrame() {
        swap(&previous, &current)
        current.removeAll(keepingCapacity: true)
    }

    /// Nil delegates to the original draw path, including video and WebKit.
    func layer(_ op: [String: Any], painter: Painter) -> CIImage? {
        guard let key = Key(op), let ctx = painter.ctx else { return nil }
        tick += 1
        if let entry = entries[key] {
            entries[key]?.used = tick
            hits += 1
            return entry.image
        }
        // A one-off animation value must not force a synchronous GPU render.
        guard current.count < limit, current.insert(key).inserted, previous.contains(key),
              let raw = painter.draw(op) else { return nil }
        guard let entry = persist(raw, context: ctx) else { return raw }
        entries[key] = entry
        return entry.image
    }

    // A run of unchanged layers at the back of the scene can share one
    // texture. Leave clipped and translucent elements in the normal path.
    func backdrop(_ ops: [[String: Any]], painter: Painter, image: inout CIImage) -> Int {
        guard let ctx = painter.ctx else { return 0 }
        var keys = [Key]()
        for op in ops.prefix(32) {
            guard op["o"] as? Double == 1, (op["c"] as? [[Double]])?.isEmpty == true,
                  let key = Key(op) else { break }
            keys.append(key)
        }
        if prefix != keys {
            prefix = keys
            repeats = 0
            if let background { bytes -= background.size }
            background = nil
            return 0
        }
        repeats += 1
        guard keys.count >= 3, repeats >= 3,
              !ops.contains(where: { $0["bf"] != nil }) else { return 0 }
        if let background {
            image = background.image
            hits += 1
            return keys.count
        }
        guard repeats == 3 else { return 0 }
        var flat = image
        for op in ops.prefix(keys.count) {
            guard let part = layer(op, painter: painter) ?? painter.draw(op) else { return 0 }
            flat = part.composited(over: flat)
        }
        guard let result = persist(flat.cropped(to: image.extent), context: ctx) else { return 0 }
        background = result
        image = result.image
        return keys.count
    }

    private func persist(_ raw: CIImage, context ctx: CIContext) -> Entry? {
        let extent = raw.extent
        let rect = extent.integral
        guard !rect.isInfinite, !rect.isNull, rect.width > 0, rect.height > 0,
              rect.width * rect.height <= Double(budget / 8) else { return nil }

        var buffer: CVPixelBuffer?
        let props: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        guard CVPixelBufferCreate(nil, Int(rect.width), Int(rect.height), kCVPixelFormatType_64RGBAHalf,
                                  props as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        let size = CVPixelBufferGetDataSize(buffer)
        guard size > 0, size <= budget else { return nil }
        let local = raw.transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
        ctx.render(local, to: buffer, bounds: CGRect(origin: .zero, size: rect.size), colorSpace: SRGB)
        let image = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: SRGB])
            .transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
            .cropped(to: extent)
        while bytes + size > budget || entries.count >= limit - 1 {
            guard let oldest = entries.min(by: { $0.value.used < $1.value.used }) else { return nil }
            bytes -= oldest.value.size
            entries.removeValue(forKey: oldest.key)
        }
        bytes += size
        stores += 1
        return Entry(image: image, size: size, used: tick)
    }
}
