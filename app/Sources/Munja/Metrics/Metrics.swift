import Foundation
import QuartzCore
import os

/// Every latency number Munja shows in the HUD. Recording a sample is a few
/// stores into a fixed ring buffer: nothing here allocates on the hot path.
enum Metric: Int, CaseIterable {
    case keyHandler      // time inside NSTextView.keyDown (input, edit, styling)
    case keyToCommit     // NSEvent.timestamp -> Core Animation commit of that change
    case keyToFrame      // NSEvent.timestamp -> the display refresh that shows it
    case summonToFrame   // hotkey event -> panel on screen, key, caret ready
    case escToHidden     // Esc / hotkey event -> panel ordered out, next refresh
    case sendToTarget    // ⌘↵ event -> text in the target (milestone 3)
    case dragFrame       // app-side work per window-move frame
    case resizeFrame     // app-side work per live-resize frame (relayout + draw)
    case pickSearch      // ⌘P: searching everything for what's typed (main thread)
    case pickKeyToFrame  // ⌘P: a keystroke in its field -> the refresh showing the new results

    var label: String {
        switch self {
        case .keyHandler: return "key handler"
        case .keyToCommit: return "key → commit"
        case .keyToFrame: return "key → frame"
        case .summonToFrame: return "summon → frame"
        case .escToHidden: return "hide → gone"
        case .sendToTarget: return "⌘↵ → target"
        case .dragFrame: return "drag frame"
        case .resizeFrame: return "resize frame"
        case .pickSearch: return "⌘P search"
        case .pickKeyToFrame: return "⌘P key → frame"
        }
    }

    var key: String {
        switch self {
        case .keyHandler: return "keyHandler"
        case .keyToCommit: return "keyToCommit"
        case .keyToFrame: return "keyToFrame"
        case .summonToFrame: return "summonToFrame"
        case .escToHidden: return "hideToGone"
        case .sendToTarget: return "sendToTarget"
        case .dragFrame: return "dragFrame"
        case .resizeFrame: return "resizeFrame"
        case .pickSearch: return "pickSearch"
        case .pickKeyToFrame: return "pickKeyToFrame"
        }
    }
}

struct SampleRing {
    static let capacity = 1024
    private var values = [Double](repeating: 0, count: SampleRing.capacity)
    private(set) var count = 0
    private var head = 0
    private(set) var last: Double = 0
    private(set) var overBudget = 0

    mutating func add(_ v: Double, budget: Double?) {
        values[head] = v
        head = (head + 1) % SampleRing.capacity
        count = min(count + 1, SampleRing.capacity)
        last = v
        if let b = budget, v > b { overBudget += 1 }
    }

    mutating func reset() { count = 0; head = 0; last = 0; overBudget = 0 }

    struct Summary { var last, p50, p95, max: Double; var n: Int; var overBudget: Int }

    func summary() -> Summary? {
        guard count > 0 else { return nil }
        let start = count < SampleRing.capacity ? 0 : head
        var sorted = [Double](); sorted.reserveCapacity(count)
        for i in 0..<count { sorted.append(values[(start + i) % SampleRing.capacity]) }
        sorted.sort()
        func pct(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int((p * Double(sorted.count - 1)).rounded()))] }
        return Summary(last: last, p50: pct(0.5), p95: pct(0.95), max: sorted.last!, n: count, overBudget: overBudget)
    }
}

final class Metrics {
    static let shared = Metrics()

    let signposter = OSSignposter(subsystem: "com.davidkim.munja", category: "Latency")
    private var rings = [SampleRing](repeating: SampleRing(), count: Metric.allCases.count)

    /// Refresh period of the panel's display, updated by FrameClock (seconds).
    var refreshPeriod: Double = 1.0 / 60.0
    /// Design budget: one 120 Hz frame, so it holds on any Mac.
    let designBudgetMs: Double = 1000.0 / 120.0

    /// Set if NSTextView ever falls back to TextKit 1. Shown in the HUD.
    var textKit1Fallback = false

    func record(_ m: Metric, ms: Double) {
        let budget: Double?
        switch m {
        case .keyHandler, .keyToCommit, .dragFrame, .resizeFrame, .pickSearch: budget = designBudgetMs
        default: budget = nil
        }
        rings[m.rawValue].add(ms, budget: budget)
    }

    func summary(_ m: Metric) -> SampleRing.Summary? { rings[m.rawValue].summary() }

    func reset() { for i in rings.indices { rings[i].reset() } }

    func json() -> String {
        var parts: [String] = []
        for m in Metric.allCases {
            if let s = summary(m) {
                parts.append(String(format: "\"%@\":{\"last\":%.3f,\"p50\":%.3f,\"p95\":%.3f,\"max\":%.3f,\"n\":%d,\"over\":%d}",
                                    m.key, s.last, s.p50, s.p95, s.max, s.n, s.overBudget))
            }
        }
        parts.append(String(format: "\"refreshHz\":%.1f", 1.0 / refreshPeriod))
        parts.append("\"textKit1Fallback\":\(textKit1Fallback)")
        return "{" + parts.joined(separator: ",") + "}"
    }
}

/// A small in-memory log readable over the control socket (`munjactl log`).
enum DebugLog {
    private(set) static var lines: [String] = []
    static func add(_ s: @autoclosure () -> String) {
        #if MUNJA_CONTROL
        lines.append(String(format: "%.3f ", CACurrentMediaTime()) + s())
        if lines.count > 400 { lines.removeFirst(lines.count - 400) }
        #endif
    }
}
