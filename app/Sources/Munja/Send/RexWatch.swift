import AppKit
import ApplicationServices

/// Notices when the Rex app's window goes to another thread, so Munja asks
/// Rex which one it shows only then (for ⌘J's Recent: the threads you
/// went to), and never on a timer.
///
/// No server knows which session a Rex window shows, and Rex sends nothing
/// when that changes. But its window's title is "tab - session", and
/// Accessibility says when a title changes. So this observes the Rex app
/// (found by its bundle ID; it needn't be in front) and reports a change when
/// the title is different but for an agent's spinner. All of it happens on a
/// thread of its own: a Rex too busy to answer never holds up typing.
///
/// What it can't see (two tabs of one session with the same name, another
/// pane in the same tab) RexLive does: the session's own events say when its
/// active tab or focused pane changes.
final class RexWatch {
    /// Main thread: Rex's window shows something else now, or Rex opened or quit.
    var onChange: (() -> Void)?

    /// The shortest time between two readings of the title. A working agent
    /// turns the spinner in its tab's name several times a second.
    static let gap = 0.25

    private var loop: CFRunLoop?
    private var started = false

    // Only the thread touches these.
    private var observer: AXObserver?
    private var app: AXUIElement?
    private var pid: pid_t = 0
    /// The windows asked for their title changes.
    private var windows: [AXUIElement] = []
    private var title: String?
    private var lastRead = 0.0
    private var readTimer: CFRunLoopTimer?
    private var retryTimer: CFRunLoopTimer?

    private let lock = NSLock()
    private var stats = Stats()

    private struct Stats {
        var state = "not started"
        var pid: pid_t = 0
        /// How registering for each notification went (0: fine).
        var registered: [String: Int] = [:]
        var notes: [String: Int] = [:]
        var reads = 0
        var changes = 0
        var title = ""
    }

    private static let appNotes = [kAXMainWindowChangedNotification, kAXFocusedWindowChangedNotification, kAXWindowCreatedNotification]

    func start() {
        guard !started else { return }
        started = true
        let ready = DispatchSemaphore(value: 0)
        let t = Thread { [self] in
            loop = CFRunLoopGetCurrent()
            // A run loop with nothing to wait for returns at once: this never fires, and wakes nothing.
            let keep = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 1e10, 1e10, 0, 0) { _ in }
            CFRunLoopAddTimer(loop, keep, .defaultMode)
            ready.signal()
            CFRunLoopRun()
        }
        t.name = "com.davidkim.munja.rex.watch"
        t.qualityOfService = .utility
        t.start()
        ready.wait()

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  a.bundleIdentifier == Rex.appBundleID else { return }
            let pid = a.processIdentifier
            self?.perform { $0.attach(pid, tries: 5) }
        }
        ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  a.bundleIdentifier == Rex.appBundleID else { return }
            let pid = a.processIdentifier
            self?.perform { if $0.pid == pid { $0.detach(); $0.changed() } }
        }
        if let a = NSRunningApplication.runningApplications(withBundleIdentifier: Rex.appBundleID).first {
            let pid = a.processIdentifier
            perform { $0.attach(pid, tries: 5) }
        } else {
            note { $0.state = "Rex isn't open" }
        }
    }

    /// Run on the watch's thread.
    private func perform(_ work: @escaping (RexWatch) -> Void) {
        guard let loop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
            if let self { work(self) }
        }
        CFRunLoopWakeUp(loop)
    }

    private func note(_ change: (inout Stats) -> Void) {
        lock.lock()
        change(&stats)
        lock.unlock()
    }

    private func changed() {
        note { $0.changes += 1 }
        DispatchQueue.main.async { [weak self] in self?.onChange?() }
    }

    // MARK: On the thread

    private func attach(_ pid: pid_t, tries: Int) {
        detach()
        guard AXIsProcessTrusted() else {
            // Without Accessibility there's nothing to observe (⌘↵ asks for it, the first time).
            note { $0.state = "no Accessibility permission" }
            return
        }
        var made: AXObserver?
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard AXObserverCreate(pid, { _, _, name, refcon in
            guard let refcon else { return }
            Unmanaged<RexWatch>.fromOpaque(refcon).takeUnretainedValue().noted(name as String)
        }, &made) == .success, let made else {
            note { $0.state = "couldn't observe Rex" }
            return
        }
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, 1)
        var results: [String: Int] = [:]
        for n in RexWatch.appNotes { results[n] = Int(AXObserverAddNotification(made, el, n as CFString, me).rawValue) }
        guard results.values.contains(0) else {
            // Just launched, and not answering yet: try again in a moment.
            note { $0.state = "Rex isn't answering Accessibility yet"; $0.registered = results }
            if tries > 1 {
                let t = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 2, 0, 0, 0) { [weak self] _ in
                    self?.retryTimer = nil
                    self?.attach(pid, tries: tries - 1)
                }
                retryTimer = t
                CFRunLoopAddTimer(loop, t, .defaultMode)
            }
            return
        }
        CFRunLoopAddSource(loop, AXObserverGetRunLoopSource(made), .defaultMode)
        observer = made
        app = el
        self.pid = pid
        note { $0.state = "watching"; $0.pid = pid; $0.registered = results }
        watchWindows()
        read()
    }

    private func detach() {
        for t in [readTimer, retryTimer] { if let t { CFRunLoopTimerInvalidate(t) } }
        readTimer = nil
        retryTimer = nil
        if let observer { CFRunLoopRemoveSource(loop, AXObserverGetRunLoopSource(observer), .defaultMode) }
        observer = nil
        app = nil
        pid = 0
        windows = []
        title = nil
        note { $0.state = "Rex isn't open"; $0.pid = 0; $0.title = "" }
    }

    private func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    /// A title change is only reported by the window whose title it is.
    private func watchWindows() {
        guard let observer, let app else { return }
        let now = (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        let me = Unmanaged.passUnretained(self).toOpaque()
        for w in now where !windows.contains(where: { CFEqual($0, w) }) {
            let r = AXObserverAddNotification(observer, w, kAXTitleChangedNotification as CFString, me)
            note { $0.registered[kAXTitleChangedNotification] = Int(r.rawValue) }
        }
        windows = now
    }

    private func noted(_ name: String) {
        note { $0.notes[name, default: 0] += 1 }
        if name == kAXWindowCreatedNotification { watchWindows() }
        let wait = RexWatch.gap - (CFAbsoluteTimeGetCurrent() - lastRead)
        if wait <= 0 { read(); return }
        // Read lately: once more when the gap is up, however many more come before then.
        guard readTimer == nil else { return }
        let t = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + wait, 0, 0, 0) { [weak self] _ in
            self?.readTimer = nil
            self?.read()
        }
        readTimer = t
        CFRunLoopAddTimer(loop, t, .defaultMode)
    }

    /// Read the title of the window Rex shows; report it if it changed.
    private func read() {
        guard let app else { return }
        lastRead = CFAbsoluteTimeGetCurrent()
        let window = (attr(app, kAXMainWindowAttribute) ?? attr(app, kAXFocusedWindowAttribute)).map { $0 as! AXUIElement } ?? windows.first
        let now = window.flatMap { attr($0, kAXTitleAttribute) as? String }.map(RexWatch.bare) ?? ""
        note { $0.reads += 1; $0.title = now }
        guard now != title else { return }
        title = now
        changed()
    }

    /// A window title without the spinner or mark an agent puts before its
    /// tab's name, which turns while it works.
    static func bare(_ title: String) -> String { Rex.bareTitle(title) }

    #if MUNJA_CONTROL
    var debugState: [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return ["state": stats.state, "pid": Int(stats.pid), "registered": stats.registered, "notes": stats.notes,
                "reads": stats.reads, "changes": stats.changes, "title": stats.title]
    }
    #endif
}
