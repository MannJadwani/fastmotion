import AVFoundation
import CQueue
import CryptoKit
import Foundation

/// The bundle compiler emits expressions and their element bindings. React
/// supplies the real tree at the first requested frame and each text change.
final class Animation {
    struct Node: Decodable {
        let tag: String
        let parent: Int
        let active: Int?
    }
    struct Track: Decodable {
        let node, expr: Int
        let name, prefix, suffix: String
        let percent: Bool
    }
    struct Plan: Decodable {
        let nodes: [Node]
        let tracks: [Track]
        let guards: [Int]
    }

    private let plan: Plan
    private let program: OpaquePointer
    private var previous: [Double]?
    private var values: [Double]
    private var indices: [Int] = []
    private var edits = [FMChange]()
    private var silent = Set<String>()
    private let comp: Composition
    private let kinds = ["time": FM_TIME, "opacity": FM_OPACITY, "width": FM_WIDTH,
                         "height": FM_HEIGHT, "left": FM_LEFT, "top": FM_TOP]

    init?(bundle: URL, comp: Composition) {
        guard let data = try? Data(contentsOf: bundle.appendingPathComponent("fastmotion.json")),
              data.count <= 4 << 20,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String:Any],
              root["version"] as? Int == 1, let plans = root["plans"] as? [String:Any],
              let fields = plans[comp.id] as? [String:Any],
              let source = try? Data(contentsOf: bundle.appendingPathComponent("bundle.js")),
              root["digest"] as? String == SHA256.hash(data: source).map({ String(format:"%02x",$0) }).joined(),
              let json = try? JSONSerialization.data(withJSONObject: fields),
              let plan = try? JSONDecoder().decode(Plan.self, from: json),
              let ir = fields["expressions"] as? [Any], (1...256).contains(ir.count),
              let bytes = try? JSONSerialization.data(withJSONObject: ir),
              (1...128).contains(plan.tracks.count), !plan.nodes.isEmpty,
              plan.tracks.allSatisfy({ plan.nodes.indices.contains($0.node) && ir.indices.contains($0.expr) }),
              plan.guards.allSatisfy(ir.indices.contains),
              let code = bytes.withUnsafeBytes({ fm_compile($0.bindMemory(to: UInt8.self).baseAddress!, UInt(bytes.count)) })
        else { return nil }
        self.program = code
        self.plan = plan
        self.values = Array(repeating: 0, count: ir.count)
        self.comp = comp
    }

    deinit { fm_destroy(program) }

    enum Step { case react, native, stop }
    func evaluate(_ frame: Int) -> Step {
        let count = UInt(values.count)
        guard fm_evaluate(program, UInt(frame), UInt(comp.fps), UInt(comp.durationInFrames), &values, count)
            else { return .stop }
        guard let previous, !plan.guards.contains(where: { previous[$0] != values[$0] }) else { return .react }
        return .native
    }

    private func isSilent(_ src: String) -> Bool {
        if silent.contains(src) { return true }
        let asset = AVURLAsset(url: URL(fileURLWithPath: src))
        guard (try? blocking {
            let video = try await asset.loadTracks(withMediaType: .video)
            let audio = try await asset.loadTracks(withMediaType: .audio)
            return !video.isEmpty && audio.isEmpty
        }) == true else { return false }
        silent.insert(src)
        return true
    }

    // The runtime can wrap a composition. Bind the plan to the actual tree
    // before skipping any React calls. Refuse unrecognized media and layouts.
    func bind(_ state: LayoutState, assets: [[String: Any]]) -> Bool {
        guard !state.usedFallback, state.root != nil else { return false }
        // React inserts and removes Sequence wrappers. Rebind the original
        // element numbers to the visible subtree whenever a window changes.
        var visible = 0
        indices = Array(repeating: -1, count: plan.nodes.count)
        for (i, node) in plan.nodes.enumerated() {
            guard node.parent >= -1, node.parent < i else { return false }
            if node.parent >= 0 && indices[node.parent] < 0 { continue }
            if let active = node.active {
                guard values.indices.contains(active) else { return false }
                if values[active] == 0 { continue }
            }
            indices[i] = visible
            visible += 1
        }
        let boxes = state.boxes
        let offset = boxes.count - visible
        guard offset > 0, offset <= 8 else { return false }
        for i in 0..<offset {
            guard boxes[i].tag == "div", i == 0 || boxes[i].parent === boxes[i-1] else { return false }
        }
        for (i,node) in plan.nodes.enumerated() where indices[i] >= 0 {
            indices[i] += offset
            let box = boxes[indices[i]]
            let parent = node.parent < 0 ? offset - 1 : indices[node.parent]
            guard box.tag == node.tag, box.parent === boxes[parent] else { return false }
        }
        for track in plan.tracks where indices[track.node] >= 0 {
            let box = boxes[indices[track.node]]
            guard box.node != nil else { return false }
            let actual: Double?
            if track.name == "time" {
                guard let src = box.attrs["video"] as? String, isSilent(src) else { return false }
                actual = box.attrs["time"] as? Double
            } else {
                guard let style = box[track.name] else { return false }
                if track.name == "transform" {
                    guard style.hasPrefix(track.prefix), style.hasSuffix(track.suffix) else { return false }
                    actual = Double(style.dropFirst(track.prefix.count).dropLast(track.suffix.count))
                } else if track.name == "opacity" {
                    actual = Double(style)
                } else {
                    let unit = track.percent ? "%" : "px"
                    guard kinds[track.name] != nil, style.hasSuffix(unit), box.children.isEmpty,
                          box.tag == "div" else { return false }
                    actual = Double(style.dropLast(unit.count))
                }
            }
            guard let actual, abs(actual - values[track.expr]) < 1e-7 else { return false }
        }
        guard assets.allSatisfy({ silent.contains($0["src"] as? String ?? "") }) else { return false }
        previous = values
        return true
    }

    func apply(_ state: LayoutState) -> Bool {
        guard let previous else { return false }
        edits.removeAll(keepingCapacity: true)
        for track in plan.tracks where values[track.expr] != previous[track.expr] {
            let index = indices[track.node]
            if index < 0 { continue }
            let value = values[track.expr]
            if track.name == "transform" {
                let box = state.boxes[index]
                box.style["transform"] = track.prefix + String(value) + track.suffix
                box.paintRecord = nil
                continue
            }
            guard let kind = kinds[track.name] else { return false }
            edits.append(FMChange(node: UInt(index), property: UInt32(kind),
                                  percent: track.percent ? 1 : 0, value: value))
        }
        self.previous = values
        return state.apply(edits)
    }
}
