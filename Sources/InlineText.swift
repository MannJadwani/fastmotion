// CSS text effects shared by paragraph layout, the painter and its texture caches.
import Foundation
import CoreGraphics
import CoreText

struct TextStroke: Hashable {
    var width = 0.0
    var color: String?
    var behind = false

    mutating func cascade(_ box: Box, _ context: CSS.Ctx) {
        func length(_ raw: String) -> Double? {
            guard case let .px(px) = CSS.length(raw, context), px.isFinite, px >= 0 else { return nil }
            return px
        }
        if let raw = box["WebkitTextStroke"] ?? box["textStroke"], raw != "inherit" {
            width = 0
            color = nil
            for token in CSS.splitSpaces(raw) {
                if let px = length(token) { width = px }
                else if let c = CSS.color(token) { color = CSS.computed(c) }
            }
        }
        if let raw = box["WebkitTextStrokeWidth"] ?? box["textStrokeWidth"] {
            if raw == "initial" { width = 0 }
            else if let px = length(raw) { width = px }
        }
        if let raw = box["WebkitTextStrokeColor"] ?? box["textStrokeColor"], raw != "inherit" {
            color = CSS.color(raw).map(CSS.computed)
        }
        if let order = box["paintOrder"], order != "inherit" {
            behind = CSS.splitSpaces(order).first { $0 == "fill" || $0 == "stroke" } == "stroke"
        }
    }

    init() {}

    // Omit inactive strokes from the key. Stroke colour defaults to currentColor.
    init?(_ op: [String: Any]) {
        guard let w = op["sw"] as? Double, w.isFinite, w > 0 else { return nil }
        width = w
        color = op["sc"] as? String
        behind = op["so"] as? String == "stroke"
    }
}

// Positions are UTF-16 offsets in the collapsed, transformed paragraph. A span may
// contain several shaped runs (including a fallback font) or cross a line break.
struct InlineDecoration {
    let start: Int
    var end: Int
    let color: String?
    let radius: CSS.Len?
    let left, right, top, bottom: Double
    let before, after: Double

    init?(_ box: Box, at start: Int, context: CSS.Ctx) {
        let raw = box["backgroundColor"] ?? box["background"]
        guard raw != nil || box.style.keys.contains(where: { $0.hasPrefix("margin") || $0.hasPrefix("padding") }) else { return nil }
        var ctx = context
        ctx.fontSize = box.cs.fontSize
        func edge(_ name: String, _ side: String, _ fallback: String?) -> Double {
            let value = box[name + side] ?? fallback
            guard case let .px(px) = CSS.length(value, ctx), px.isFinite else {
                if let value, value != "auto" { Diagnostics.warn("Unsupported inline \(name) value \(value)") }
                return 0
            }
            return name == "margin" ? px : max(0, px)
        }
        self.start = start
        self.end = start
        func sides(_ raw: String?) -> [String]? {
            guard let values = CSS.box4(raw), values.count == 4 else { return nil }
            return values
        }
        let p = sides(box["padding"]), m = sides(box["margin"])
        left = edge("padding", "Left", p?[3])
        right = edge("padding", "Right", p?[1])
        top = edge("padding", "Top", p?[0])
        bottom = edge("padding", "Bottom", p?[2])
        before = left + edge("margin", "Left", m?[3])
        after = right + edge("margin", "Right", m?[1])
        radius = CSS.length(box["borderRadius"], ctx)
        let bg = CSS.color(raw, current: CSS.computed(box.cs.color))
        if let raw, bg == nil, raw != "none" { Diagnostics.warn("Unsupported inline background \(raw)") }
        color = bg.flatMap { box.cs.visible && $0.a > 0 ? CSS.computed($0) : nil }
        if color == nil, before == 0, after == 0, left == 0, right == 0 { return nil }
    }

    // Only the leading and trailing fragments get horizontal padding/margins.
    func advance(from a: Int, to b: Int, includeOpening: Bool = false) -> Double {
        let open = start >= a && (start < b || (includeOpening && start == b))
        return (open ? before : 0) + (end > a && end <= b ? after : 0)
    }

    func bounds(_ runs: [Paragraph.PlacedRun], in line: Paragraph.Line) -> CGRect? {
        guard start < line.end, end > line.start else { return nil }
        var rect = CGRect.null
        for run in runs where run.offset >= start && run.offset < end {
            rect = rect.union(CGRect(x: run.x, y: -run.ascent, width: run.width, height: run.ascent + run.descent))
        }
        guard !rect.isNull else { return nil }
        let l = start >= line.start ? left : 0, r = end <= line.end ? right : 0
        return CGRect(x: rect.minX - l, y: rect.minY - top,
                      width: rect.width + l + r, height: rect.height + top + bottom)
    }
}

extension Paragraph {
    // Core Text can kern a punctuation mark with the space in the next
    // element, even across attribute runs. CSS padding and margins interrupt
    // shaping, including when a negative margin cancels the padding. Measure
    // those fragments independently, keeping UTF-16 positions in the paragraph.
    static func inlineOffsets(_ text: NSAttributedString, _ boxes: [InlineDecoration],
                              breaks: Set<Int>) -> [Double] {
        var boundaries = Set<Int>()
        for box in boxes {
            if box.left != 0 || box.before != 0 { boundaries.insert(box.start) }
            if box.right != 0 || box.after != 0 { boundaries.insert(box.end) }
        }
        boundaries.remove(0)
        boundaries.remove(text.length)
        guard !boundaries.isEmpty else { return [] }
        boundaries.formUnion(breaks)
        boundaries.insert(text.length)
        var offsets = [Double](repeating: 0, count: text.length + 1)
        var start = 0
        for end in boundaries.sorted() where end > start && end <= text.length {
            let segment = text.attributedSubstring(from: NSRange(location: start, length: end - start))
            let line = CTLineCreateWithAttributedString(segment)
            // Preserve Core Text's full-paragraph bidi reordering for mixed scripts.
            guard !hasRTL(line) else { return [] }
            for i in (start + 1)..<end {
                offsets[i] = offsets[start] + Double(CTLineGetOffsetForStringIndex(line, i - start, nil))
            }
            offsets[end] = offsets[start] + CTLineGetTypographicBounds(line, nil, nil, nil)
            start = end
        }
        return offsets
    }
}
