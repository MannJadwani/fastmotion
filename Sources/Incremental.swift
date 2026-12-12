import Foundation
import CYoga
import CQueue

/// A record owns the commands of one box only. Descendants are visited in
/// stacking order, so a changed child can never be hidden by an ancestor hit.
struct PaintRecord {
    let frame: CGRect
    let own: [[String: Any]]
    let children: [Box]
    let transform: CGAffineTransform
    let context: NativeFrontEnd.PaintCtx
}

/// One live Yoga tree, owned exclusively by the ordered output thread.
final class LayoutState {
    var boxes = [Box]()
    var root: YGNodeRef?
    private var edits = [FMChange](repeating: FMChange(), count: 128)
    private(set) var incremental = 0
    private(set) var rebuilds = 0
    var reused = 0
    var usedFallback = false

    deinit { clear() }

    func clear() {
        if let root { YGNodeFreeRecursive(root) }
        root = nil
        boxes.removeAll(keepingCapacity: true)
        usedFallback = false
    }

    func start(_ node: YGNodeRef) {
        root = node
        rebuilds += 1
    }

    /// Rust validates the entire old/new pair. If any edit does not map to a
    /// live box, the caller drops this tree before making a new display list.
    func update(from previous: String, to current: String) -> Bool {
        guard root != nil, !usedFallback else { return false }
        var before = previous, after = current
        let count = before.withUTF8 { a in
            after.withUTF8 { b in
                edits.withUnsafeMutableBufferPointer { dst in
                    fm_diff(a.baseAddress!, UInt(a.count), b.baseAddress!, UInt(b.count),
                            dst.baseAddress!, UInt(dst.count))
                }
            }
        }
        guard count >= 0 else { return false }
        return apply(edits.prefix(count))
    }

    func apply<C: Collection>(_ changes: C) -> Bool where C.Element == FMChange {
        guard let root, !usedFallback else { return false }
        var resized = false
        for edit in changes {
            let index = Int(edit.node)
            guard index > 0, index < boxes.count else { return false }
            let box = boxes[index]
            guard let node = box.node else { return false }
            box.paintRecord = nil
            let value = edit.value
            switch Int(edit.property) {
            case FM_TIME:
                guard box.attrs["video"] is String else { return false }
                box.attrs["time"] = value
            case FM_OPACITY:
                box.style["opacity"] = String(value)
            default:
                // Intrinsic media and grid tracks need the original layout
                // builder. Only edit native, non-replaced leaf dimensions.
                guard box.tag == "div", box.children.isEmpty, box.markup == nil,
                      box.paragraph == nil, Float(value).isFinite else { return false }
                var ancestor: Box? = box
                while let current = ancestor {
                    if current.display.contains("grid") { return false }
                    ancestor = current.parent
                }
                let percent = edit.percent != 0
                let v = Float(value)
                let property: String
                switch Int(edit.property) {
                case FM_WIDTH:
                    property = "width"
                    if percent { YGNodeStyleSetWidthPercent(node, v) } else { YGNodeStyleSetWidth(node, v) }
                case FM_HEIGHT:
                    property = "height"
                    if percent { YGNodeStyleSetHeightPercent(node, v) } else { YGNodeStyleSetHeight(node, v) }
                case FM_LEFT, FM_TOP:
                    let left = Int(edit.property) == FM_LEFT
                    property = left ? "left" : "top"
                    let edge: YGEdge = left ? .left : .top
                    if percent { YGNodeStyleSetPositionPercent(node, edge, v) }
                    else { YGNodeStyleSetPosition(node, edge, v) }
                default: return false
                }
                box.style[property] = String(value) + (percent ? "%" : "px")
                resized = true
            }
        }
        if resized {
            YGNodeCalculateLayout(root, Float(width), Float(height), .LTR)
        }
        incremental += 1
        return true
    }

    let width, height: Double
    init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}
