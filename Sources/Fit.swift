import CoreGraphics

/// CSS object-position is relative to the free space after object-fit.
/// A cover crop has negative free space. Keep percentages until decode
/// gives us the actual size of the image or video.
struct MediaPosition {
    private struct Axis {
        var fraction = 0.5
        var pixels = 0.0

        func resolve(_ space: Double) -> Double { fraction * space + pixels }
    }

    private let x, y: Axis

    init?(_ raw: String, _ context: CSS.Ctx, sx: Double, sy: Double) {
        var parts = CSS.splitSpaces(raw.lowercased())
        guard (1...4).contains(parts.count) else { return nil }
        let horizontal = ["left", "right"], vertical = ["top", "bottom"]

        func length(_ text: String) -> Axis? {
            // Keep percentages in simple calc sums relative to the object.
            let terms = text.hasPrefix("calc(") && text.hasSuffix(")")
                ? CSS.splitSpaces(String(text.dropFirst(5).dropLast())) : [text]
            var result = Axis(fraction: 0)
            var sign = 1.0
            guard !terms.isEmpty, terms.count % 2 == 1 else { return nil }
            for (i, term) in terms.enumerated() {
                if !i.isMultiple(of: 2) {
                    guard term == "+" || term == "-" else { return nil }
                    sign = term == "+" ? 1 : -1
                } else if term.hasSuffix("%"), let n = Double(term.dropLast()) {
                    result.fraction += sign * n / 100
                } else if let n = CSS.px(term, context) {
                    result.pixels += sign * n
                } else { return nil }
            }
            return result.fraction.isFinite && result.pixels.isFinite ? result : nil
        }

        // Normalize one or two coordinates and edge offsets to x, y.
        if parts.count == 1 {
            parts.insert("center", at: vertical.contains(parts[0]) ? 0 : 1)
        }
        var coordinates = [(String, Axis?)]()
        let edgeOffsets = parts.count > 2
        for part in parts {
            if edgeOffsets, let n = length(part) {
                guard let last = coordinates.last, last.1 == nil, last.0 != "center" else { return nil }
                coordinates[coordinates.count - 1].1 = n
            } else {
                coordinates.append((part, nil))
            }
        }
        guard coordinates.count == 2 else { return nil }
        if vertical.contains(coordinates[0].0) || horizontal.contains(coordinates[1].0) {
            coordinates.swapAt(0, 1)
        }
        func axis(_ pair: (String, Axis?), _ edges: [String], _ scale: Double) -> Axis? {
            let (name, offset) = pair
            if name == "center" { return Axis() }
            var value: Axis
            if edges.contains(name) {
                value = offset ?? Axis(fraction: 0)
                if name == edges[1] {
                    value.fraction = 1 - value.fraction
                    value.pixels = -value.pixels
                }
            } else if !edgeOffsets, let n = length(name) { value = n }
            else { return nil }
            value.pixels *= scale
            return value
        }
        guard let x = axis(coordinates[0], horizontal, sx),
              let y = axis(coordinates[1], vertical, sy) else { return nil }
        self.x = x
        self.y = y
    }

    /// Top-left offset in the painted content box, in CSS coordinates.
    func offset(_ freeWidth: Double, _ freeHeight: Double) -> CGPoint {
        CGPoint(x: x.resolve(freeWidth), y: y.resolve(freeHeight))
    }
}
