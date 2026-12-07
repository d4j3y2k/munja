import AppKit
import QuartzCore
import os

/// Turns "something changed" into "the refresh that showed it".
///
/// - A run-loop observer ordered after Core Animation's commit observer stamps
///   the moment a change has been laid out, drawn and committed.
/// - A CADisplayLink on the panel's display gives the refresh grid. The change
///   is shown on the first refresh at or after its commit, so that time minus
///   the input event's timestamp is "event → frame". (That is a lower bound:
///   it assumes the window server composites the commit on that refresh. The
///   240 fps slow-mo test is the ground truth.)
/// - The same observers time each live-resize / move iteration end to end.
///
/// All of this is a handful of loads and stores per run-loop turn, and the
/// display link pauses itself when nothing is waiting on it.
final class FrameClock: NSObject {
    static let shared = FrameClock()

    private struct Pending {
        let start: CFTimeInterval
        let commitMetric: Metric?
        let frameMetric: Metric
        var commitTime: CFTimeInterval?
        let name: StaticString
        let state: OSSignpostIntervalState
    }

    private var link: CADisplayLink?
    private var pending: [Pending] = []
    private var idleTicks = 0
    private var iterationStart: CFTimeInterval = 0
    private var liveWork: Metric?
    private var observersInstalled = false

    private let signposter = Metrics.shared.signposter

    /// The vsync grid from the most recent tick.
    private(set) var lastVsync: CFTimeInterval = 0
    private(set) var period: CFTimeInterval = 1.0 / 60.0

    /// The link follows a screen rather than the panel's view, so it keeps
    /// ticking while the panel is ordered out (to time hide → gone).
    func attach(to screen: NSScreen) {
        guard screen != attachedScreen || link == nil else { return }
        attachedScreen = screen
        link?.invalidate()
        let l = screen.displayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        l.isPaused = true
        link = l
        installObservers()
    }

    private weak var attachedScreen: NSScreen?

    /// Call right after making a change that should reach the screen.
    /// `start` is the input event's timestamp (seconds since boot, the same
    /// clock as CACurrentMediaTime).
    func expectFrame(_ frameMetric: Metric, commit commitMetric: Metric?, since start: CFTimeInterval, name: StaticString) {
        let state = signposter.beginInterval(name, id: signposter.makeSignpostID())
        pending.append(Pending(start: start, commitMetric: commitMetric, frameMetric: frameMetric,
                               commitTime: nil, name: name, state: state))
        if pending.count > 64 { pending.removeFirst(pending.count - 64) }
        wake()
    }

    /// Called from window move / resize callbacks during a live drag.
    func noteLiveFrame(_ m: Metric) {
        liveWork = m
    }

    func wake() {
        idleTicks = 0
        if let l = link, l.isPaused { l.isPaused = false }
    }

    func sleep() {
        link?.isPaused = true
    }

    private func installObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let rl = CFRunLoopGetMain()

        // Iteration start: right after the run loop wakes for an event.
        let start = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault,
            CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.entry.rawValue, true, -1_000_000) { [unowned self] _, _ in
            self.iterationStart = CACurrentMediaTime()
        }
        CFRunLoopAddObserver(rl, start, .commonModes)

        // After AppKit's display pass and Core Animation's commit (order 2,000,000).
        let end = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault,
            CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue, true, 3_000_000) { [unowned self] _, _ in
            self.afterCommit()
        }
        CFRunLoopAddObserver(rl, end, .commonModes)
    }

    private func afterCommit() {
        if pending.isEmpty && liveWork == nil { return }
        let now = CACurrentMediaTime()
        var any = false
        for i in pending.indices where pending[i].commitTime == nil {
            pending[i].commitTime = now
            any = true
            if let cm = pending[i].commitMetric {
                Metrics.shared.record(cm, ms: (now - pending[i].start) * 1000)
            }
        }
        if let lw = liveWork {
            liveWork = nil
            let ms = (now - iterationStart) * 1000
            Metrics.shared.record(lw, ms: ms)
            signposter.emitEvent(lw == .resizeFrame ? "ResizeFrame" : "DragFrame", "\(ms, format: .fixed(precision: 2)) ms")
        }
        if any { wake() }
    }

    @objc private func tick(_ l: CADisplayLink) {
        let ts = l.timestamp
        let target = l.targetTimestamp
        let p = target - ts
        if p > 0.002 && p < 0.1 {
            period = p
            Metrics.shared.refreshPeriod = p
        }
        lastVsync = ts

        guard !pending.isEmpty else {
            idleTicks += 1
            if idleTicks > 30 { l.isPaused = true }
            return
        }
        idleTicks = 0
        var keep: [Pending] = []
        for item in pending {
            guard let c = item.commitTime else { keep.append(item); continue }
            // First refresh at or after the commit.
            let present: CFTimeInterval
            if c <= ts {
                let k = floor((ts - c) / period)
                present = ts - k * period
            } else {
                present = target
            }
            Metrics.shared.record(item.frameMetric, ms: max(0, present - item.start) * 1000)
            signposter.endInterval(item.name, item.state)
        }
        pending = keep
    }
}
