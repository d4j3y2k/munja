import AppKit
import QuartzCore

/// ⌘J's Recent is the threads you went to in Rex, not the ones whose
/// agents have the latest news (a worker you never look at reports all day).
/// A visit is:
/// - the thread Rex shows staying in front for a couple of seconds, with Rex
///   the app you're in (so one you only passed on the way isn't, nor a tab an
///   agent opened while you were in another app, until you're back and on it);
/// - a thread picked or jumped to in ⌘J;
/// - a thread sent to.
///
/// Which thread Rex shows is worked out without asking anything on a timer:
/// - The session the Rex window is on: asked of the Rex app (one Apple
///   event) only when its window's title changed (RexWatch), and learnt
///   again for nothing each time ⌘↵'s target is checked.
/// - The pane within it: the session's active tab and focused pane, which
///   RexLive already follows from the server's events.
/// Nothing changes, nothing runs. If Rex can't be asked, Recent has what the
/// picks and sends recorded.
extension MunjaController {
    /// How long Rex must show a thread before that counts as going there.
    static let visitDwell = 2.0

    /// The threads you went to, the latest first (tests keep their own).
    var rexVisits: [RexVisit] {
        get {
            #if MUNJA_CONTROL
            if Rex.testFence != nil { return testRexVisits }
            #endif
            return storedRexVisits
        }
        set {
            #if MUNJA_CONTROL
            if Rex.testFence != nil { testRexVisits = newValue; return }
            #endif
            storedRexVisits = newValue
        }
    }

    /// You went to this thread (see above): it's the latest in ⌘J's Recent.
    func visited(_ pane: Rex.Pane) {
        rexVisits = RexVisit.adding(pane, at: Date().timeIntervalSinceReferenceDate, to: rexVisits)
    }

    func startVisits() {
        rexWatch.onChange = { [weak self] in self?.askRexWhatItShows() }
        rexWatch.start()
        // Back in Rex with a thread in front that you hadn't been looking at: from now, you are.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] note in
            guard let self, self.dwellWaiting,
                  (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == Rex.appBundleID
            else { return }
            self.startDwell()
        }
    }

    /// Rex's window went somewhere else (or Rex opened or quit): which session is it on?
    func askRexWhatItShows() {
        #if MUNJA_CONTROL
        // Tests never ask your Rex what it shows.
        if Rex.testFence != nil { rexWhereChanged(); return }
        #endif
        guard !askingShown else { askShownAgain = true; return }
        askingShown = true
        Rex.shownSession { [weak self] sid in
            guard let self else { return }
            self.askingShown = false
            // It moved again meanwhile: only the latest answer counts.
            if self.askShownAgain {
                self.askShownAgain = false
                self.shownTries = 0
                self.askRexWhatItShows()
                return
            }
            // No answer from a Rex that's open (busy, most likely): asked twice more,
            // a second apart, before where it is counts as unknown.
            if sid == nil, self.shownTries < 2, !NSRunningApplication.runningApplications(withBundleIdentifier: Rex.appBundleID).isEmpty {
                self.shownTries += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.askRexWhatItShows() }
                return
            }
            self.shownTries = 0
            self.rexShows(session: sid)
        }
    }

    /// The Rex app is on this session (nil: it didn't say, or isn't open).
    func rexShows(session sid: String?) {
        #if MUNJA_CONTROL
        if Rex.testFence != nil { return }
        #endif
        guard sid != rexShown else { return }
        rexShown = sid
        rexWhereChanged()
    }

    /// The pane Rex shows, as far as is known without asking: its window's
    /// session, and the pane focused in that session's active tab.
    var rexShownPane: (session: String, block: String, agent: Rex.AgentPane?)? {
        #if MUNJA_CONTROL
        if Rex.testFence != nil {
            guard let f = Rex.testFront else { return nil }
            return (f.session, f.block, root.picker.rex.panes.first { $0.pane.session == f.session && $0.pane.block == f.block })
        }
        #endif
        guard let sid = rexShown, let at = root.picker.rex.shown(session: sid) else { return nil }
        return (sid, at.block, at.agent)
    }

    /// The thread you are on changed, or may have (Rex's window moved, a
    /// session's focus moved, an agent started in the pane in front): if it's
    /// another one now, it has to stay a moment to count as a visit.
    func rexWhereChanged() {
        let here = rexShownPane
        // The footer names where ⌘↵ goes: with Munja on screen, it follows you there now
        // (asked once for each move, whatever the answer), not only when Munja next takes the keyboard.
        let at = here.map { $0.session + "/" + $0.block }
        if at != rexShownAt {
            rexShownAt = at
            if panel.isVisible, targetIsRex, !pickHolds, here?.block != frontPane?.block || here?.session != frontPane?.session { followRex() }
        }
        let key = here?.agent?.pane.key
        guard key != dwellKey else { return }
        dwellKey = key
        dwellWork?.cancel()
        dwellWork = nil
        dwellWaiting = false
        if key != nil { startDwell() }
    }

    private func startDwell() {
        dwellWaiting = false
        dwellWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.dwellEnded() }
        dwellWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + MunjaController.visitDwell, execute: work)
    }

    private func dwellEnded() {
        dwellWork = nil
        guard let here = rexShownPane?.agent?.pane, here.key == dwellKey else { return }
        // In another app meanwhile: it counts once you're back in Rex and it's still in front.
        guard lookingAtRex else { dwellWaiting = true; return }
        visited(here)
        DebugLog.add("rex visit: \(here.label)\(here.onMac)")
    }

    /// Rex is the app you are in. (With Munja up over it, it still is: Munja's panel doesn't activate.)
    private var lookingAtRex: Bool {
        #if MUNJA_CONTROL
        // A test's front pane is nobody's window.
        if Rex.testFence != nil { return true }
        #endif
        return NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Rex.appBundleID
    }
}
