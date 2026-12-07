import AppKit
import Carbon.HIToolbox
import QuartzCore

/// Owns the panel, the editor, the hotkey, storage and the HUD, and wires them.
final class MunjaController: NSObject, NSWindowDelegate, EditorSurfaceDelegate {
    let store = Store()
    private(set) var state: AppState
    private let isFirstLaunch: Bool
    private(set) var typography: Typography

    let panel: MunjaPanel
    let root: PanelRootView
    let editor: EditorSurface
    let hud = HUDController()
    let sender = Sender()
    private var hotkey: HotKey?
    /// Esc, claimed system-wide only while Munja is on screen but another app
    /// has the keyboard (see updateEscCatcher).
    private var escCatcher: HotKey?
    private var escCatcherUpdateQueued = false
    private(set) var hotkeySpec = HotkeySpec.load()
    private(set) var hotkeyStatus: OSStatus = noErr
    /// ⌘J from anywhere (nil: turned off; see HotkeySpec.loadSessions).
    private var sessionsHotkey: HotKey?
    private(set) var sessionsHotkeySpec = HotkeySpec.loadSessions()
    private(set) var sessionsHotkeyStatus: OSStatus = noErr
    /// ⌘J's list is open because the system-wide ⌘J brought Munja up for it:
    /// esc then puts Munja away again, not only the list.
    var sessionsSummoned = false

    /// The app that was frontmost when Munja was summoned: where ⌘↵ will paste.
    private(set) var target: NSRunningApplication?

    // The note the draft is, if it is one (⌘S). Every edit saves to it too.
    var noteURL: URL?
    var noteMTime: Double?
    var noteBookmark: Data?
    /// Edits not yet written to the note.
    var noteDirty = false
    /// A ⌘S save (or rename/move) is on the I/O queue: hold other note writes.
    private var noteSaving = false
    /// Bumped whenever the draft is replaced wholesale (⌘A and type, ⌘N, send,
    /// opening something): a save that finishes after that must not make the
    /// new draft its note.
    var draftGeneration = 0
    /// ⌘P: a note is being read to open it; another ↵ waits.
    var openingPick = false
    /// ⌘P: notes ⌘⌫ moved to the Trash while it's open, the last one last (⌘Z puts it back).
    var trashed: [TrashedNote] = []
    /// A send to a Rex pane is on its way (where to, for the footer); another ⌘↵ waits.
    var rexSendingTo: String?
    /// ⌘J's pick is being shown in Rex: Rex is on its way there (`rexJumping`,
    /// for as long as that takes: a thread on another Mac can take seconds),
    /// or has just got there (until `rexShowUntil`: it may come forward a
    /// moment after it answers). Meanwhile (`pickHolds`) the pick is where
    /// ⌘↵ goes and what the footer names, without asking Rex, which may not
    /// be there yet; and if Rex comes forward, the keyboard stays in Munja
    /// and ⌘↵'s cursor target doesn't move. Afterwards Rex is asked again.
    var rexJumping = false
    var rexShowUntil: CFTimeInterval = 0
    /// Counts ⌘J's picks, so an earlier jump's answer doesn't end a later one's time.
    var rexJump = 0
    var pickHolds: Bool { rexJumping || CACurrentMediaTime() < rexShowUntil }

    /// No pick is being shown any more (whatever a jump still on its way answers).
    func endPickHold() {
        rexJump += 1
        rexJumping = false
        rexShowUntil = 0
    }

    /// ⌘↵ while a send to Rex is on its way: no second send, and the footer says why.
    func stillSending() -> Bool {
        guard let to = rexSendingTo else { return false }
        root.footer.toast("Still sending to \(to)")
        return true
    }
    /// While the cursor was in Rex: the pane Rex shows, where ⌘↵ goes. Asked
    /// again whenever Munja takes the keyboard and before each send, so it
    /// follows you from thread to thread (by ⌘J or in Rex itself).
    var frontPane: Rex.Pane?
    var targetIsRex: Bool { target?.bundleIdentifier == Rex.appBundleID }
    /// Rex said why it can't say which thread it shows (once a launch).
    private var frontProblemShown = false
    /// The thread as the footer shows it now, so Rex's news redraws it only when it changes.
    var threadShown: FooterThread?

    /// Ask Rex which thread it shows, for the footer.
    func followRex() {
        guard targetIsRex else {
            if frontPane != nil { frontPane = nil; updateFooter() }
            return
        }
        // Just picked in ⌘J: Rex may still be on its way there.
        if pickHolds { return }
        // Until Rex answers (some 25 ms): where it's known to be already, so the footer
        // and ⌘J's ✓ don't name the thread you were on the last time Munja asked.
        // (Only what's shown: a send always asks Rex first.)
        if let at = rexShownPane, at.session != frontPane?.session || at.block != frontPane?.block {
            setFront(at.agent?.pane)
        }
        Rex.frontPane { [weak self] front in
            guard let self, self.targetIsRex, !self.pickHolds else { return }
            self.setFront(front.pane)
            if let p = front.pane { self.rexShows(session: p.session) }
            if case .unasked(let problem) = front, !self.frontProblemShown {
                self.frontProblemShown = true
                self.root.footer.toast(problem, seconds: 6)
            }
        }
    }

    /// The thread Rex shows is this one (nil: not one ⌘↵ can go into): the
    /// footer names it, by the name ⌘J lists it under, and ⌘J's ✓ moves to it.
    func setFront(_ pane: Rex.Pane?) {
        let p = pane.map { root.picker.rex.current($0) ?? $0 }
        guard p != frontPane else { return }
        frontPane = p
        updateFooter()
        root.picker.sessionsChanged()
    }

    // ⌘J's Recent: where you are in Rex, and the threads you went to (MunjaController+Visits).
    let rexWatch = RexWatch()
    /// The session the Rex app's window is on, as it last said.
    var rexShown: String?
    var askingShown = false
    var askShownAgain = false
    /// Times in a row Rex didn't say which session it shows.
    var shownTries = 0
    /// The pane last known to be in front (session/block), so each move is followed once.
    var rexShownAt: String?
    /// The thread in front that hasn't been there long enough to count yet, or has (its key).
    var dwellKey: String?
    var dwellWork: DispatchWorkItem?
    /// It stayed in front, but you were in another app: it counts once you're back in Rex.
    var dwellWaiting = false
    var testRexVisits: [RexVisit] = []
    /// The threads you went to, as kept in state.json (see `rexVisits`).
    var storedRexVisits: [RexVisit] {
        get { state.rexVisits ?? [] }
        set { state.rexVisits = newValue; scheduleSave() }
    }

    // Coalesced saving
    var textDirty = false
    var lastEdit: CFTimeInterval = 0
    private var saveScheduled = false

    /// Set while the control hook simulates a resize, so frames are timed.
    var simulatingResize = false

    override init() {
        let loaded = store.loadState()
        isFirstLaunch = loaded == nil
        state = loaded ?? AppState()
        // What an older version kept for ⌘J's Recent: its picks and sends were visits.
        if state.rexVisits == nil, let old = state.rexTouched { state.rexVisits = RexVisit.from(touched: old) }
        state.rexTouched = nil
        Look.current = Look.named(state.look)
        typography = Typography(mono: state.mono, lookID: Look.current.id)
        let frame = MunjaController.restoredFrame(state.frame)
        panel = MunjaPanel(contentRect: frame)
        let ed = TextKit2Editor(typography: typography)
        editor = ed
        root = PanelRootView(editor: ed, typography: typography)
        super.init()
        panel.contentView = root
        panel.setFrame(frame, display: false)
        panel.delegate = self
        editor.delegate = self
        if let p = state.notePath {
            noteURL = URL(fileURLWithPath: p)
            noteMTime = state.noteMTime
            noteBookmark = state.noteBookmark
        }
    }

    func start() {
        let draft = store.loadDraft() ?? SampleDraft.text
        editor.load(text: draft, selection: NSRange(location: state.selectionLocation, length: state.selectionLength),
                    attachments: state.attachments ?? [])
        panel.makeFirstResponder(editor.focusView)
        FrameClock.shared.attach(to: panel.screen ?? NSScreen.main ?? NSScreen.screens[0])
        installKeyCommands()
        installSaveSheet()
        installPicker()
        installUsage()
        observeActiveApp()
        startVisits()
        updateFooter()
        panel.apply(Look.current)
        root.apply(Look.current)

        hotkey = HotKey(keyCode: hotkeySpec.keyCode, carbonModifiers: hotkeySpec.carbonModifiers) { [weak self] t in
            self?.hotkeyPressed(at: t)
        }
        hotkeyStatus = hotkey?.status ?? -1
        if hotkeyStatus != noErr {
            NSLog("Munja: could not register \(hotkeySpec.display) (status \(hotkeyStatus)). Another app may own it.")
        }
        // ⌘J from anywhere, unless it's turned off (or is the summon key itself).
        if let spec = sessionsHotkeySpec, spec.keyCode != hotkeySpec.keyCode || spec.carbonModifiers != hotkeySpec.carbonModifiers {
            let hk = HotKey(keyCode: spec.keyCode, carbonModifiers: spec.carbonModifiers) { [weak self] t in
                self?.sessionsHotkeyPressed(at: t)
            }
            sessionsHotkeyStatus = hk.status
            if hk.status == noErr { sessionsHotkey = hk }
            else { NSLog("Munja: could not register \(spec.display) (status \(hk.status)). Another app may own it.") }
        }

        // Warm the panel: lay out and draw it once, invisibly, so the first
        // summon is as fast as every other one.
        if !(isFirstLaunch || state.visible) {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            panel.displayIfNeeded()
            restoreScroll()
            panel.displayIfNeeded()
            panel.orderOut(nil)
            panel.alphaValue = 1
        } else {
            // Shown after a relaunch, but not key: your terminal keeps focus
            // until you press the summon key (⇧⌘Space).
            captureTarget()
            panel.orderFrontRegardless()
            panel.displayIfNeeded()
            restoreScroll()
            panel.displayIfNeeded()
            root.setActive(false)
            state.visible = true
        }
        if state.hud { hud.setVisible(true, on: panel.screen) }
        updateEscCatcher()

        #if MUNJA_CONTROL
        ControlServer.shared.start(controller: self, socketPath: store.dir.appendingPathComponent("control.sock").path)
        #endif
    }

    private func restoreScroll() {
        if let loc = state.scrollAnchorLocation, let d = state.scrollAnchorDelta {
            editor.restoreScroll(location: loc, delta: d)
        }
    }

    // MARK: Summon / hide

    /// Summon key (⇧⌘Space): hidden → show and focus; visible but not key → focus; key → hide.
    func hotkeyPressed(at eventTime: CFTimeInterval) {
        if !panel.isVisible { show(eventTime: eventTime) }
        else if !panel.isKeyWindow { focus(eventTime: eventTime) }
        else { hide(eventTime: eventTime) }
    }

    /// ⌘J, pressed anywhere (the system-wide key; `sessionsList` is what it
    /// does in the panel, and the panel's own ⌘J ends there too: with the
    /// system-wide key registered, the panel doesn't see ⌘J as a key):
    /// - Munja hidden: it comes up as for the summon key, straight into the
    ///   list of the agents in Rex, the keyboard in its field. Esc there puts
    ///   Munja away again (`sessionsSummoned`).
    /// - On screen without the keyboard: it takes the keyboard, the list open.
    /// - With the keyboard: what ⌘J has always done there (the list opens, or closes).
    /// `passive` (tests): the same without taking the keyboard from you.
    func sessionsHotkeyPressed(at eventTime: CFTimeInterval, passive: Bool = false) {
        sessionsHotkeyAt = CACurrentMediaTime()
        if !panel.isVisible {
            if passive {
                captureTarget()
                panel.orderFrontRegardless()
                state.visible = true
                updateEscCatcher()
            } else {
                show(eventTime: eventTime)
            }
            // The list opens on the thread Rex shows now (✓), not the one it showed at the last summon.
            followRex()
            sessionsList()
            sessionsSummoned = root.picker.isOpen && root.picker.mode == .sessions
        } else if !panel.isKeyWindow, !passive {
            focus(eventTime: eventTime)
            if !(root.picker.isOpen && root.picker.mode == .sessions) { sessionsList() }
        } else {
            sessionsList()
        }
    }

    /// When the system-wide ⌘J last fired.
    private var sessionsHotkeyAt: CFTimeInterval = 0

    /// ⌘J as a key in the panel (the system-wide key is another one, turned
    /// off, or taken by another app). Should the same press ever arrive both
    /// ways, it counts once.
    func sessionsKey() {
        if CACurrentMediaTime() - sessionsHotkeyAt < 0.15 { return }
        sessionsList()
    }

    /// What ⌘J does in the panel: the list of the agents in Rex opens (from
    /// the draft, from ⌘P, from ⌘U), or closes if it's the one open. Behind
    /// the save sheet, nothing.
    private func sessionsList() {
        if root.usage.isOpen { usageToPicker(.sessions) }
        else if !root.sheet.isOpen { toggleSessions() }
    }

    func show(eventTime: CFTimeInterval) {
        captureTarget()
        moveToActiveScreenIfNeeded()
        panel.orderFrontRegardless()
        panel.makeKey()
        takeKeyboard()
        FrameClock.shared.expectFrame(.summonToFrame, commit: nil, since: eventTime, name: "Summon")
        state.visible = true
        afterSummon()
        updateEscCatcher()
    }

    /// The editor gets the keys, or the save sheet's or picker's field while one is open.
    func takeKeyboard() {
        if root.sheet.isOpen { root.sheet.refocus() }
        else if root.picker.isOpen { root.picker.refocus() }
        else if root.usage.isOpen { root.usage.refocus() }
        else if panel.firstResponder !== editor.focusView { panel.makeFirstResponder(editor.focusView) }
    }

    /// Off the summon frame: snapshot the clipboard for ⌘↵, show any pending
    /// message, check whether another app changed the note.
    private func afterSummon() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.sender.prepare()
            self.checkNote()
            if let (msg, until) = self.pendingToast, CACurrentMediaTime() < until { self.root.footer.toast(msg, seconds: 3.5) }
            self.pendingToast = nil
        }
    }

    private var pendingToast: (String, CFTimeInterval)?

    func focus(eventTime: CFTimeInterval) {
        captureTarget()
        panel.makeKey()
        takeKeyboard()
        FrameClock.shared.expectFrame(.summonToFrame, commit: nil, since: eventTime, name: "Summon")
        afterSummon()
    }

    func hide(eventTime: CFTimeInterval) {
        guard panel.isVisible else { return }
        if root.sheet.isOpen { root.sheet.close(); sheetClosed() }
        if root.picker.isOpen { closePicker() }
        if root.usage.isOpen { closeUsage() }
        panel.orderOut(nil)
        FrameClock.shared.expectFrame(.escToHidden, commit: nil, since: eventTime, name: "Hide")
        state.visible = false
        updateEscCatcher()
        flush()
    }

    /// While Munja is on screen but another app has the keyboard (you clicked
    /// into the terminal to read an agent's output, or Munja came back after a
    /// relaunch), Esc would go to that app: in Claude Code or Codex it
    /// interrupts the agent. So in that state Munja claims Esc system-wide and
    /// it hides Munja instead. Focused, Munja handles Esc itself (after the
    /// input method); hidden, Esc goes through as usual.
    ///
    /// Coalesced to the end of the run-loop turn: focus and visibility settle
    /// in several steps (orderOut resigns key while the panel still reports
    /// visible), and the catcher must not unregister from inside its own press.
    func updateEscCatcher() {
        guard !escCatcherUpdateQueued else { return }
        escCatcherUpdateQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.escCatcherUpdateQueued = false
            // On screen, Rex's news shows as it happens; hidden, a few times a second is plenty.
            self.root.picker.rex.setVisible(self.panel.isVisible)
            let want = self.panel.isVisible && !self.panel.isKeyWindow
            if want, self.escCatcher == nil {
                let hk = HotKey(keyCode: kVK_Escape, carbonModifiers: 0) { [weak self] t in
                    guard let self, self.panel.isVisible, !self.panel.isKeyWindow else { return }
                    self.hide(eventTime: t)
                }
                if hk.status == noErr { self.escCatcher = hk }
                else { DebugLog.add("esc catcher: RegisterEventHotKey status \(hk.status)") }
            } else if !want, self.escCatcher != nil {
                self.escCatcher = nil
            }
        }
    }

    var escCatcherActive: Bool { escCatcher != nil }

    /// The last app activated other than Munja, kept current by workspace
    /// notifications so summoning never waits on a LaunchServices query.
    private var lastActiveApp: NSRunningApplication?
    /// The target before the last click-into-another-app retarget (this visit only).
    private var previousTarget: NSRunningApplication?

    private func observeActiveApp() {
        lastActiveApp = NSWorkspace.shared.frontmostApplication
        // Back in Munja (summoned, or clicked after a moment in Rex): which thread is Rex on now?
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: panel,
                                               queue: .main) { [weak self] _ in self?.followRex() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] note in
            guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  MunjaController.canTarget(app) else { return }
            self.lastActiveApp = app
            if app.bundleIdentifier == Rex.appBundleID, self.pickHolds {
                if self.panel.isVisible { self.panel.makeKey(); self.takeKeyboard() }
                return
            }
            // While Munja is open, clicking into another app retargets ⌘↵. Not
            // Finder: you go there to fetch a file to drop in, not to type.
            if self.panel.isVisible, app.bundleIdentifier != "com.apple.finder",
               app.processIdentifier != self.target?.processIdentifier {
                self.previousTarget = self.target
                self.setTarget(app)
            }
        }
    }

    private func captureTarget() {
        previousTarget = nil
        setTarget(lastActiveApp)
        // Double-check once this summon's frame is out (an activation that raced
        // the hotkey would otherwise name the wrong app).
        DispatchQueue.main.async { [weak self] in
            guard let self, let app = NSWorkspace.shared.frontmostApplication,
                  MunjaController.canTarget(app) else { return }
            self.lastActiveApp = app
            self.setTarget(app)
        }
    }

    /// Munja itself and system agents (Universal Control, while the pointer is
    /// on another Mac) are never paste targets.
    static func canTarget(_ app: NSRunningApplication) -> Bool {
        app.processIdentifier != ProcessInfo.processInfo.processIdentifier
            && app.activationPolicy == .regular
    }

    func setTarget(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != target?.processIdentifier else { return }
        target = app
        updateFooter()
        followRex()
    }

    func updateFooter() {
        let s = NSMutableAttributedString()
        let accent = Palette.fresh { Palette.rgb($0.accent) }
        func add(_ text: String, _ color: NSColor) {
            s.append(NSAttributedString(string: text, attributes: [.font: ChromeFont.label, .foregroundColor: color]))
        }
        let thread = threadNow
        if let t = thread {
            // The thread Rex shows: ⌘↵ goes into it. Then what its agent is doing, live
            // (before the session's name, so a narrow panel cuts the session first).
            // On another Mac, that comes first of all: "→ iMac › Audit · working".
            add("→ ", accent)
            if let mac = t.mac { add(mac + " › ", Palette.mute) }
            add(t.name, Palette.text)
            if !t.status.isEmpty { add(" · " + t.status, t.wantsYou ? accent : Palette.mute) }
            if t.session != t.name { add(" · " + t.session, Palette.mute) }
        } else if let name = target?.localizedName {
            add("→ ", accent)
            add(name, Palette.text)
        }
        threadShown = thread
        // A sheet or the picker has its own keys on the right while it's open.
        root.footer.set(left: s, right: root.picker.isOpen || root.sheet.isOpen || root.usage.isOpen ? nil : noteLabel ?? "⌘↵ send   ⇧⌘↵ submit")
    }

    /// What the footer says of the thread ⌘↵ goes to.
    struct FooterThread: Equatable {
        var name: String
        var session: String
        /// The Mac it's on, if it isn't this one.
        var mac: String?
        /// working, done, asks permission, has a question, ready; "" for a shell
        /// or an agent that hasn't said yet.
        var status = ""
        /// Done or waiting on you: in the accent color.
        var wantsYou = false
    }

    /// The thread Rex shows, with its agent's status from the live list (RexLive).
    var threadNow: FooterThread? {
        guard targetIsRex, let p = frontPane else { return nil }
        var t = FooterThread(name: p.label, session: p.sessionLabel, mac: p.host?.name)
        if let a = root.picker.rex.agent(in: p), a.state != "unknown" {
            let (_, words, wantsYou) = RexSessions.status(a, now: nil)
            t.status = words
            t.wantsYou = wantsYou
        }
        return t
    }

    /// The footer's name for the note the draft is: "ideas › Save feature ideas".
    var noteLabel: String? {
        guard let url = noteURL else { return nil }
        let folder = NoteLibrary.display(url.deletingLastPathComponent())
        let short = folder.components(separatedBy: " › ").last.map { ($0 as NSString).lastPathComponent } ?? folder
        return "\(short) › \(url.deletingPathExtension().lastPathComponent)"
    }

    /// Bring the panel to the display you are using (the one under the pointer),
    /// keeping its relative position. Over full-screen apps too.
    private func moveToActiveScreenIfNeeded() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) else { return }
        let f = panel.frame
        let vf = screen.visibleFrame
        if panel.screen == screen && vf.intersects(f) { return }
        let from = (panel.screen ?? screen).visibleFrame
        let rx = (f.minX - from.minX) / max(1, from.width - f.width)
        let ry = (f.minY - from.minY) / max(1, from.height - f.height)
        let w = min(f.width, vf.width), h = min(f.height, vf.height)
        let nf = NSRect(x: vf.minX + max(0, min(1, rx)) * (vf.width - w),
                        y: vf.minY + max(0, min(1, ry)) * (vf.height - h), width: w, height: h)
        movingProgrammatically = true
        panel.setFrame(nf.integral, display: false)
        movingProgrammatically = false
    }

    static func restoredFrame(_ saved: String?) -> NSRect {
        if let saved {
            let r = NSRectFromString(saved)
            if r.width >= 260, r.height >= 160, NSScreen.screens.contains(where: { $0.visibleFrame.intersects(r) }) {
                return r
            }
        }
        let vf = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let w: CGFloat = 560, h: CGFloat = 380
        return NSRect(x: (vf.midX - w / 2).rounded(), y: (vf.minY + vf.height * 0.62 - h / 2).rounded(), width: w, height: h)
    }

    // MARK: Commands

    private func installKeyCommands() {
        func send(_ sel: String) -> () -> Void {
            { NSApp.sendAction(Selector(sel), to: nil, from: nil) }
        }
        panel.keyCommands = [
            .cmd("a", Keys.a, [], send("selectAll:")),
            .cmd("c", Keys.c, [], send("copy:")),
            .cmd("x", Keys.x, [], send("cut:")),
            .cmd("v", Keys.v, [], send("paste:")),
            .cmd("z", Keys.z, [], send("undo:")),
            .cmd("z", Keys.z, [.shift], send("redo:")),
            .cmd("w", kVK_ANSI_W, []) { [weak self] in self?.hide(eventTime: NSApp.currentEvent?.timestamp ?? CACurrentMediaTime()) },
            .cmd("l", Keys.l, [.option]) { [weak self] in self?.toggleHUD() },
            .cmd("\r", Keys.returnKey, []) { [weak self] in self?.sendDraft(eventTime: NSApp.currentEvent?.timestamp ?? CACurrentMediaTime()) },
            .cmd("\r", Keys.returnKey, [.shift]) { [weak self] in
                self?.sendDraft(eventTime: NSApp.currentEvent?.timestamp ?? CACurrentMediaTime(), submit: true)
            },
            .cmd("b", Keys.b, []) { [weak self] in self?.editor.perform(.bold) },
            .cmd("i", Keys.i, []) { [weak self] in self?.editor.perform(.italic) },
            .cmd("e", Keys.e, []) { [weak self] in self?.editor.perform(.code) },
            .cmd("e", Keys.e, [.shift]) { [weak self] in self?.editor.perform(.codeBlock) },
            .cmd("x", Keys.x, [.shift]) { [weak self] in self?.editor.perform(.strike) },
            .cmd("k", kVK_ANSI_K, []) { [weak self] in self?.editor.perform(.link) },
            .cmd("1", kVK_ANSI_1, []) { [weak self] in self?.editor.perform(.h1) },
            .cmd("2", kVK_ANSI_2, []) { [weak self] in self?.editor.perform(.h2) },
            .cmd("3", kVK_ANSI_3, []) { [weak self] in self?.editor.perform(.h3) },
            .cmd("8", kVK_ANSI_8, [.shift]) { [weak self] in self?.editor.perform(.bullet) },
            .cmd("7", kVK_ANSI_7, [.shift]) { [weak self] in self?.editor.perform(.numbered) },
            .cmd("9", kVK_ANSI_9, [.shift]) { [weak self] in self?.editor.perform(.task) },
            .cmd(".", kVK_ANSI_Period, [.shift]) { [weak self] in self?.editor.perform(.quote) },
            .cmd("m", Keys.m, [.option]) { [weak self] in self?.toggleMono() },
            .cmd("t", kVK_ANSI_T, [.option]) { [weak self] in self?.cycleLook() },
            .cmd("s", Keys.s, [.option, .shift]) { [weak self] in self?.loadStressDocument() },
            .cmd("s", Keys.s, []) { [weak self] in self?.saveCommand() },
            .cmd("s", Keys.s, [.shift]) { [weak self] in self?.openSaveSheet() },
            .cmd("n", Keys.n, []) { [weak self] in self?.newDraft() },
            .cmd("p", Keys.p, []) { [weak self] in self?.togglePicker() },
            .cmd("j", kVK_ANSI_J, []) { [weak self] in self?.sessionsKey() },
            .cmd("u", kVK_ANSI_U, []) { [weak self] in self?.toggleUsage() },
        ]
    }

    // MARK: Look and type


    func setLook(_ look: Look) {
        Look.current = look
        state.look = look.id
        let next = Typography(mono: typography.mono, lookID: look.id)
        let fontsChanged = next != typography
        typography = next
        let t0 = CACurrentMediaTime()
        if fontsChanged { editor.setTypography(typography) }      // restyles everything once
        editor.refreshLook(restyle: !fontsChanged)
        root.typography = typography
        panel.apply(look)
        root.apply(look)
        updateFooter()
        root.footer.refresh()
        DebugLog.add(String(format: "look %@ applied in %.1f ms", look.id, (CACurrentMediaTime() - t0) * 1000))
        flush()
    }

    /// ⌘⌥T: try the next look.
    func cycleLook() {
        let all = Look.all
        let i = all.firstIndex(of: Look.current) ?? 0
        let next = all[(i + 1) % all.count]
        setLook(next)
        root.footer.toast("Look: \(next.name)  (\(all.firstIndex(of: next)! + 1) of \(all.count), ⌘⌥T for the next)", seconds: 3)
    }

    /// ⌘⌥M: all-monospace on or off.
    func toggleMono() {
        typography = Typography(mono: !typography.mono, lookID: Look.current.id)
        state.mono = typography.mono
        editor.setTypography(typography)
        root.typography = typography
        root.footer.toast(typography.mono ? "Monospace" : "Proportional")
        flush()
    }

    /// ⌘⌥⇧S: the 5,000-line stress document, as one undoable step (⌘Z puts the draft back).
    func loadStressDocument() {
        if root.sheet.isOpen || root.picker.isOpen { return }
        editor.replaceAll(with: StressDocument.text, actionName: "Stress Document")
        root.footer.toast("Stress document · ⌘Z brings your draft back", seconds: 4)
    }

    // MARK: Send (⌘↵), send and submit (⇧⌘↵)

    /// `pane`: a ⌘J row's agent, sent to directly (Rex may still be on its way there).
    func sendDraft(eventTime: CFTimeInterval, submit: Bool = false, pane: Rex.Pane? = nil) {
        guard let text = draftToSend() else { return }
        if let pane {
            sendToRex(text, pane: pane, submit: submit, eventTime: eventTime, agentOnly: true)
            return
        }
        if targetIsRex {
            if stillSending() { return }
            // Just picked in ⌘J, and Rex is still on its way there: the pick, which is
            // what the footer names. (As a send from ⌘J: you may not see that pane yet.)
            if let p = frontPane, pickHolds {
                sendToRex(text, pane: p, submit: submit, eventTime: eventTime, agentOnly: true)
                return
            }
            // The thread Rex shows now, asked again: you may have moved since.
            rexSendingTo = frontPane.map { "“\($0.label)”\($0.onMac)" } ?? "Rex"
            let asked = CACurrentMediaTime()
            Rex.frontPane { [weak self] front in
                guard let self else { return }
                self.rexSendingTo = nil
                DebugLog.add(String(format: "rex front%@: %.1f ms", front.pane?.onMac ?? "", (CACurrentMediaTime() - asked) * 1000))
                self.setFront(front.pane)
                switch front {
                case .pane(let p):
                    // You are looking at it: a shell there takes the draft too.
                    self.rexShows(session: p.session)
                    // (By the name ⌘J lists it under, for the message.)
                    self.sendToRex(text, pane: self.root.picker.rex.current(p) ?? p, submit: submit, eventTime: eventTime, agentOnly: false)
                case .elsewhere:
                    // Rex said which session it shows, and it's on a host Munja doesn't follow: paste, as into any app.
                    self.paste(text, submit: submit, eventTime: eventTime)
                case .unasked(let why), .unreachable(let why):
                    // Rex didn't say which thread it shows (a paste would go wherever the
                    // keyboard is by then), or it's on another Mac that has gone quiet.
                    self.root.footer.toast("Couldn't send: \(why). Your text is still here", seconds: 6)
                    DebugLog.add("rex send failed: \(why)")
                }
            }
            return
        }
        paste(text, submit: submit, eventTime: eventTime)
    }

    /// The draft, if it can go now; else nil, and the footer says why not.
    func draftToSend() -> String? {
        let text = editor.text
        guard !text.isEmpty else { root.footer.toast("Nothing to send"); return nil }
        // A promised file still on its way has no path yet; never block on it.
        if editor.hasPendingAttachments {
            root.footer.toast("Still receiving an attachment, try again in a moment")
            return nil
        }
        // Image and copy writes are milliseconds; make sure they are on disk.
        if !AttachmentStore.shared.waitForPending(timeout: 1.5) {
            root.footer.toast("Still saving an attachment, try again in a moment")
            return nil
        }
        return text
    }

    /// ⌘↵ into the app the cursor was in: the clipboard and ⌘V.
    private func paste(_ text: String, submit: Bool, eventTime: CFTimeInterval) {
        #if MUNJA_CONTROL
        if Rex.testFence != nil {
            root.footer.toast("Test mode: not pasting into another app")
            return
        }
        #endif
        guard let target, !target.isTerminated else {
            root.footer.toast("No target: click where the text should go, then \(hotkeySpec.display)")
            return
        }
        guard AXIsProcessTrusted() else {
            // The system prompt sends you to System Settings once; the draft stays.
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            root.footer.toast("Allow Munja in Privacy & Security › Accessibility, then ⌘↵ again", seconds: 6)
            return
        }
        let name = target.localizedName ?? "target"
        let sp = Metrics.shared.signposter.beginInterval("Send")
        sender.send(text, to: target.processIdentifier, submit: submit, hide: { [weak self] in
            guard let self else { return }
            self.panel.orderOut(nil)
            self.state.visible = false
            self.updateEscCatcher()
        }) { [weak self] outcome in
            guard let self else { return }
            Metrics.shared.signposter.endInterval("Send", sp)
            switch outcome {
            case .pasted(let readAt, let submitted):
                Metrics.shared.record(.sendToTarget, ms: (readAt - eventTime) * 1000)
                // Clear only if nothing was typed in the meantime. A note the
                // draft was keeps its text; the cleared editor is a new draft.
                if self.editor.text == text {
                    self.unlinkNote()
                    self.editor.replaceAll(with: "", actionName: "Send")
                }
                switch submitted {
                case .notAsked:
                    self.pendingToast = ("Sent to \(name) · ⌘Z brings it back", CACurrentMediaTime() + 60)
                case .pressed:
                    self.pendingToast = ("Sent and submitted to \(name) · ⌘Z brings it back", CACurrentMediaTime() + 60)
                case .skipped(let why):
                    self.pendingToast = ("Pasted into \(name) but not submitted: \(why)", CACurrentMediaTime() + 600)
                }
            case .notRead:
                self.pendingToast = ("\(name) didn't take the paste. Your text is still here.", CACurrentMediaTime() + 600)
            }
            self.flush()
        }
    }

    /// ⌘↵ with an agent picked in ⌘J: the draft goes into its Rex pane as one
    /// paste (⇧⌘↵ then presses Return). Munja stays where it is, so the next
    /// message can follow; ⌘Z brings the draft back.
    /// `agentOnly`: the pane was picked in ⌘J (see Rex.deliver).
    private func sendToRex(_ text: String, pane: Rex.Pane, submit: Bool, eventTime: CFTimeInterval, agentOnly: Bool) {
        if stillSending() { return }
        let name = pane.label
        // “Audit” on iMac: a thread on another Mac says which.
        let quoted = "“\(name)”\(pane.onMac)"
        rexSendingTo = quoted
        let t0 = CACurrentMediaTime()
        Rex.send(text, to: pane, submit: submit, agentOnly: agentOnly) { [weak self] sent in
            guard let self else { return }
            self.rexSendingTo = nil
            var notSubmitted: String?
            switch sent {
            case .failed(let why):
                self.root.footer.toast("Couldn't send to \(quoted): \(why). Your text is still here", seconds: 6)
                DebugLog.add(String(format: "rex send to %@%@ failed after %.0f ms: %@", name, pane.onMac, (CACurrentMediaTime() - t0) * 1000, why))
                return
            case .unsure(let why):
                // The draft stays, but not as something to send again unlooked.
                self.root.footer.toast("\(quoted) may have it: \(why)", seconds: 8)
                DebugLog.add(String(format: "rex send to %@%@ unsure after %.0f ms: %@", name, pane.onMac, (CACurrentMediaTime() - t0) * 1000, why))
                return
            case .pasted(_, let why):
                notSubmitted = why
            }
            let now = CACurrentMediaTime()
            // From the key (a test's keys carry no real time), and Rex's part of it.
            if now - eventTime >= 0, now - eventTime < 10 { Metrics.shared.record(.sendToTarget, ms: (now - eventTime) * 1000) }
            DebugLog.add(String(format: "rex send to %@%@%@: %.1f ms in Rex", name, pane.onMac, submit && notSubmitted == nil ? " (submitted)" : "", (now - t0) * 1000))
            self.visited(pane)
            let message = notSubmitted.map { "Pasted into \(quoted) but not submitted: \($0)" }
                ?? (submit ? "Sent and submitted to " : "Sent to ") + quoted + " · ⌘Z brings it back"
            self.afterRexSend(text, message: message, needsYou: notSubmitted != nil)
        }
    }

    /// `text` arrived in Rex (in one thread, or in every marked one): the
    /// draft clears and Munja goes. `needsYou`: the message says something
    /// is left to do (Return wasn't pressed), so it's kept longer.
    func afterRexSend(_ text: String, message: String, needsYou: Bool) {
        // Clear only if nothing was typed in the meantime, as after a paste.
        if editor.text == text {
            unlinkNote()
            editor.replaceAll(with: "", actionName: "Send")
            // Then go, as after a paste, so the keyboard is back in Rex's window. Kept on
            // screen with the keyboard, Munja made your next click in Rex only take the
            // keyboard back: picking a thread there took two clicks. The message waits for
            // the next summon, as a paste's does.
            if panel.isKeyWindow, !root.sheet.isOpen, !root.picker.isOpen {
                panel.orderOut(nil)
                state.visible = false
                updateEscCatcher()
                pendingToast = (message, CACurrentMediaTime() + (needsYou ? 600 : 60))
                flush()
                return
            }
        }
        root.footer.toast(message, seconds: needsYou ? 6 : 3)
        flush()
    }

    func toggleHUD() {
        hud.setVisible(!hud.isVisible, on: panel.screen)
        state.hud = hud.isVisible
        scheduleSave()
    }

    /// Replace the draft wholesale (opening a note, the stress document). Not
    /// undoable, but always saved.
    func replaceDraft(text: String, selection: NSRange = NSRange(location: 0, length: 0)) {
        editor.load(text: text, selection: selection, attachments: [])
        textDirty = true
        lastEdit = 0
        scheduleSave()
    }

    // MARK: EditorSurfaceDelegate

    func editorTextDidChange() {
        textDirty = true
        if noteURL != nil { noteDirty = true }
        lastEdit = CACurrentMediaTime()
        scheduleSave()
    }

    /// ⌘A and typing, pasting or deleting: a new draft. The note keeps what it had.
    func editorWillReplaceEverything() {
        draftGeneration += 1
        guard let url = noteURL else { return }
        unlinkNote()
        root.footer.toast("New draft · “\(url.deletingPathExtension().lastPathComponent)” is saved as it was", seconds: 3.5)
    }

    func editorRequestsHide(eventTime: CFTimeInterval) {
        hide(eventTime: eventTime)
    }

    func editorDropTargeted(_ targeted: Bool) {
        root.setDropTargeted(targeted)
    }

    /// After a drop, Munja takes the keyboard so you can keep typing. Fetching
    /// the file meant clicking into its app (a browser, Photos), which retargeted
    /// ⌘↵ there: give the target back to the app you were writing for.
    func editorDidAcceptDrop() {
        if let prev = previousTarget, !prev.isTerminated, let cur = target,
           cur.processIdentifier == NSWorkspace.shared.frontmostApplication?.processIdentifier {
            setTarget(prev)
        }
        previousTarget = nil
        panel.makeKey()
        panel.makeFirstResponder(editor.focusView)
    }

    // MARK: Saving: coalesced, written off the main thread, flushed on hide and quit

    func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.saveTick() }
    }

    private func saveTick() {
        saveScheduled = false
        let idle = CACurrentMediaTime() - lastEdit
        if idle < 0.75 {
            // Still typing: never snapshot mid-burst.
            saveScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + (0.8 - idle)) { [weak self] in self?.saveTick() }
            return
        }
        flush()
    }

    /// Snapshot on the main thread (a string copy and a few reads), write on the I/O queue.
    func flush() {
        let sel = editor.selectedRange
        state.selectionLocation = sel.location
        state.selectionLength = sel.length
        if let a = editor.scrollAnchor() {
            state.scrollAnchorLocation = a.location
            state.scrollAnchorDelta = a.delta
        }
        state.frame = NSStringFromRect(frameBeforeSheet ?? panel.frame)
        state.hud = hud.isVisible
        state.mono = typography.mono
        state.look = Look.current.id
        let paths = editor.attachmentPaths
        state.attachments = paths.isEmpty ? nil : paths
        state.notePath = noteURL?.path
        state.noteMTime = noteMTime
        state.noteBookmark = noteBookmark
        let draft: String? = textDirty ? editor.text : nil
        textDirty = false
        store.write(draft: draft, state: state)
        writeNoteIfNeeded(draft)
    }

    func flushSync() {
        root.usage.model.terminate()    // a usage read still out is stopped and reaped
        sender.settleNow()
        flush()
        store.drain()
    }

    // MARK: Notes: ⌘S saves the draft as a note, and the draft stays that note

    private func installSaveSheet() {
        let sheet = root.sheet
        sheet.recentFolders = { [weak self] in self?.recentFolders ?? [] }
        sheet.recentTags = { [weak self] in self?.recentTags ?? [] }
        sheet.knownNotes = { [weak self] in self?.knownNotes.map(\.path) ?? [] }
        sheet.onCommit = { [weak self] req in self?.commitSave(req) }
        sheet.onCancel = { [weak self] in self?.sheetClosed() }
        panel.keyInterceptor = { [weak self] e in
            guard let self else { return false }
            return self.sheetKey(e) || self.pickerKey(e)
        }
    }

    /// Is the draft a handoff an agent left (opened with ↵ in ⌘P)? ⌘S keeps it as a note.
    var draftIsHandoff: Bool { noteURL.map { Handoffs.contains($0, root: NoteLibrary.root) } ?? false }

    /// ⌘S: a draft that is a note is saved now (it saves itself anyway); any
    /// other draft, or a handoff, opens the save sheet.
    func saveCommand() {
        if root.sheet.isOpen { root.sheet.commit(); return }
        guard noteURL != nil, !draftIsHandoff else { openSaveSheet(); return }
        flush()
        if let label = noteLabel { root.footer.toast("Saved · \(label)  (⇧⌘S renames, moves or tags it)", seconds: 3) }
    }

    /// ⇧⌘S (or ⌘S on a draft that isn't a note yet): name, folder, tags.
    func openSaveSheet() {
        if root.sheet.isOpen { root.sheet.commit(); return }
        let text = editor.text
        if noteURL == nil, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            root.footer.toast("Nothing to save yet")
            return
        }
        editor.hideBar(animated: false)
        growForOverlay(330)
        // Undo in the sheet's fields would share the window's undo stack with the draft.
        (panel.fieldEditor(true, for: nil) as? NSTextView)?.allowsUndo = false
        if let url = noteURL, draftIsHandoff {
            // Keeping a handoff: it moves out to a folder of yours, a note
            // like any other (no longer tagged handoff, no longer expiring).
            let fm = FileManager.default
            let folder = recentFolders.first { fm.fileExists(atPath: $0) }
                .map { FolderChoice(url: URL(fileURLWithPath: $0, isDirectory: true), kind: .recent) }
                ?? FolderChoice(url: NoteLibrary.root, kind: .library)
            root.sheet.open(name: url.deletingPathExtension().lastPathComponent, folder: folder,
                            tags: NoteLibrary.tags(url).filter { $0.lowercased() != Handoffs.tag }, except: url)
            root.footer.set(left: nil, right: "↵ keep as a note   esc cancel")
        } else if let url = noteURL {
            root.sheet.open(name: url.deletingPathExtension().lastPathComponent,
                            folder: FolderChoice(url: url.deletingLastPathComponent(), kind: .recent),
                            tags: NoteLibrary.tags(url), except: url)
            root.footer.set(left: nil, right: "↵ rename, move, tag   esc cancel")
        } else {
            let fm = FileManager.default
            let recent = recentFolders.first { fm.fileExists(atPath: $0) }
            let folder = recent.map { FolderChoice(url: URL(fileURLWithPath: $0, isDirectory: true), kind: .recent) }
                ?? FolderChoice(url: NoteLibrary.root, kind: .library)
            root.sheet.open(name: NoteLibrary.suggestedName(for: text), folder: folder, tags: [], except: nil)
            root.footer.set(left: nil, right: "↵ save   ⇥ next   esc cancel")
        }
    }

    private func sheetClosed() {
        restoreAfterSheet()
        updateFooter()
        panel.makeFirstResponder(editor.focusView)
    }

    /// A short panel (a strip over the terminal) grows while the save sheet
    /// or the picker is open, keeping its top edge, so suggestions and results
    /// have room; it goes back to its exact size when they close.
    var frameBeforeSheet: NSRect?

    func growForOverlay(_ want: CGFloat) {
        let f = panel.frame
        guard frameBeforeSheet == nil, f.height < want,
              let vf = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        var nf = f
        nf.size.height = min(want, vf.height)
        nf.origin.y = f.maxY - nf.height
        if nf.minY < vf.minY { nf.origin.y = vf.minY }      // near the bottom: grow upward instead
        frameBeforeSheet = f
        movingProgrammatically = true
        panel.setFrame(nf, display: true)
        movingProgrammatically = false
    }

    func restoreAfterSheet() {
        guard let f = frameBeforeSheet else { return }
        frameBeforeSheet = nil
        movingProgrammatically = true
        panel.setFrame(f, display: true)
        movingProgrammatically = false
    }

    /// While the sheet is open, ⌘S and ⌘↵ save, the field editing keys reach
    /// the field, ⌘W hides, and nothing else touches the draft behind it.
    private func sheetKey(_ e: NSEvent) -> Bool {
        guard root.sheet.isOpen else { return false }
        let mods = e.modifierFlags.intersection(KeyCommand.relevant)
        guard mods.contains(.command) else { return false }
        let ch = e.charactersIgnoringModifiers?.lowercased() ?? ""
        let code = Int(e.keyCode)
        if (ch == "s" || code == Keys.s), mods == .command || mods == [.command, .shift] { root.sheet.commit(); return true }
        if code == Keys.returnKey { root.sheet.commit(); return true }
        if mods == .command, ["a", "c", "x", "v", "w"].contains(ch)
            || [Keys.a, Keys.c, Keys.x, Keys.v, kVK_ANSI_W].contains(code) { return false }
        return true
    }

    private func commitSave(_ req: SaveRequest) {
        sheetClosed()
        #if MUNJA_CONTROL
        // Tests never write outside their scratch folder.
        if let fence = NoteLibrary.rootOverride?.deletingLastPathComponent().path,
           !req.folder.url.path.hasPrefix(fence + "/") {
            root.footer.toast("Test mode: not saving outside \(fence)")
            DebugLog.add("save refused outside the test fence: \(req.folder.url.path)")
            return
        }
        #endif
        let text = editor.text
        let existing = noteURL
        let kept = draftIsHandoff
        let generation = draftGeneration
        noteSaving = true
        let t0 = CACurrentMediaTime()
        store.saveNote(text, name: req.name, folder: req.folder.url, tags: req.tags, existing: existing) { [weak self] r in
            guard let self else { return }
            self.noteSaving = false
            DebugLog.add(String(format: "note save %.1f ms", (CACurrentMediaTime() - t0) * 1000))
            switch r {
            case .success(let saved):
                self.rememberNote(saved.url, replacing: existing)
                // The draft was replaced (⌘N, ⌘A and type) while this saved: the
                // note has the text it was saved with; the new draft isn't it.
                guard generation == self.draftGeneration else {
                    self.remember(folder: req.folder.url, tags: req.tags)
                    self.root.footer.toast("Saved · \(saved.url.lastPathComponent)", seconds: 3)
                    break
                }
                self.noteURL = saved.url
                self.noteMTime = saved.mtime
                self.noteBookmark = saved.bookmark
                self.noteDirty = self.editor.text != text   // typed while it saved
                self.remember(folder: req.folder.url, tags: req.tags)
                self.updateFooter()
                let where_ = NoteLibrary.display(saved.url.deletingLastPathComponent())
                let tags = req.tags.isEmpty ? "" : "  " + TagSyntax.display(req.tags)
                let verb = kept ? "Kept as a note" : existing == nil ? "Saved" : "Updated"
                self.root.footer.toast("\(verb) · \(where_) › \(saved.url.lastPathComponent)\(tags)", seconds: 3.5)
                self.flush()
            case .failure(let e):
                self.noteDirty = existing != nil
                self.root.footer.toast("Couldn't save: \(e.localizedDescription)", seconds: 8)
            }
        }
    }

    // Tests (a notes folder set over the control socket) keep their own recents.
    private var testRecentFolders: [String] = [], testRecentTags: [String] = []
    private var recentFolders: [String] {
        get { NoteLibrary.rootOverride == nil ? state.recentFolders ?? [] : testRecentFolders }
        set { if NoteLibrary.rootOverride == nil { state.recentFolders = newValue } else { testRecentFolders = newValue } }
    }
    private var recentTags: [String] {
        get { NoteLibrary.rootOverride == nil ? state.recentTags ?? [] : testRecentTags }
        set { if NoteLibrary.rootOverride == nil { state.recentTags = newValue } else { testRecentTags = newValue } }
    }

    private func remember(folder: URL, tags: [String]) {
        var f = recentFolders
        let p = folder.standardizedFileURL.path
        f.removeAll { $0 == p }
        f.insert(p, at: 0)
        recentFolders = Array(f.prefix(12))
        guard !tags.isEmpty else { return }
        var t = recentTags
        t.removeAll { old in tags.contains { $0.lowercased() == old.lowercased() } }
        recentTags = Array((tags + t).prefix(40))
    }

    /// Notes saved or opened, most recent first (tests keep their own).
    private var testKnownNotes: [KnownNote] = []
    var knownNotes: [KnownNote] {
        get { NoteLibrary.rootOverride == nil ? state.knownNotes ?? [] : testKnownNotes }
        set { if NoteLibrary.rootOverride == nil { state.knownNotes = newValue } else { testKnownNotes = newValue } }
    }

    /// A note was saved or opened: ⌘P lists it (wherever it is) and puts it first in Recent.
    func rememberNote(_ url: URL, replacing old: URL? = nil) {
        // Handoffs are a day long; ⌘P lists them from their folder.
        if Handoffs.contains(url, root: NoteLibrary.root) { return }
        let p = url.standardizedFileURL.path, o = old?.standardizedFileURL.path
        var k = knownNotes
        k.removeAll { $0.path == p || $0.path == o }
        k.insert(KnownNote(path: p, at: Date().timeIntervalSinceReferenceDate), at: 0)
        knownNotes = Array(k.prefix(300))
    }

    func forgetRecents() {
        testRecentFolders = []
        testRecentTags = []
        testKnownNotes = []
    }

    /// ⌘N: an empty draft. A note keeps its text; anything else, ⌘Z brings back.
    func newDraft() {
        if root.sheet.isOpen || root.picker.isOpen { return }
        guard !editor.isEmpty else { return }
        let wasNote = noteURL != nil
        editor.replaceAll(with: "", actionName: "New Draft")    // a note lets go in editorWillReplaceEverything
        if !wasNote { root.footer.toast("New draft · ⌘Z brings the last one back") }
    }

    /// Stop saving into the note: its edits so far are written first. (Whatever
    /// replaces the draft next is one undo step, so if they can't be written,
    /// ⌘Z still has them.)
    func unlinkNote() {
        guard let url = noteURL else { return }
        if noteDirty, !noteSaving, !editor.isEmpty {
            store.writeNote(editor.text, to: url, known: noteMTime, bookmark: noteBookmark) { [weak self] r in
                switch r {
                case .written, .same: break
                default:
                    self?.root.footer.toast("Couldn't save the last edits into “\(url.deletingPathExtension().lastPathComponent)”: ⌘Z brings them back", seconds: 6)
                }
            }
        }
        noteURL = nil
        noteMTime = nil
        noteBookmark = nil
        noteDirty = false
        updateFooter()
        scheduleSave()
    }

    private func writeNoteIfNeeded(_ draft: String?) {
        guard let url = noteURL, noteDirty, !noteSaving, !editor.isEmpty else { return }
        noteDirty = false
        store.writeNote(draft ?? editor.text, to: url, known: noteMTime, bookmark: noteBookmark) { [weak self] r in
            self?.noteIOFinished(url, r, wrote: true)
        }
    }

    /// On summon: has another app changed or moved the note?
    func checkNote() {
        guard let url = noteURL, !noteSaving else { return }
        store.checkNote(url, known: noteMTime, bookmark: noteBookmark) { [weak self] r in
            self?.noteIOFinished(url, r, wrote: false)
        }
    }

    private func noteIOFinished(_ url: URL, _ r: NoteIO, wrote: Bool) {
        guard url == noteURL else { return }    // let go of (or moved) since
        let name = url.deletingPathExtension().lastPathComponent
        switch r {
        case .written(let m):
            noteMTime = m
        case .same:
            break
        case .changedOnDisk(let text, let m):
            if !wrote, !noteDirty {
                // Changed in another app while Munja was away, nothing new here: take its version.
                editor.load(text: text, selection: editor.selectedRange, attachments: editor.attachmentPaths)
                noteMTime = m
                store.noteSeen(url, mtime: m)
                textDirty = true
                scheduleSave()
                root.footer.toast("“\(name)” changed in another app: this is its new text", seconds: 4)
            } else {
                // Both changed: keep both. The file keeps the other app's text, the draft keeps yours.
                unlinkNote()
                root.footer.toast("“\(name)” changed in another app, so Munja stopped saving into it. ⌘S saves this as a new note", seconds: 8)
            }
        case .missing(let moved):
            if let moved {
                // Moved or renamed in Finder: follow it.
                if let i = knownNotes.firstIndex(where: { $0.path == url.standardizedFileURL.path }) {
                    knownNotes[i].path = moved.standardizedFileURL.path
                }
                noteURL = moved
                noteBookmark = NoteLibrary.bookmark(moved)
                if wrote { noteDirty = true; scheduleSave() }
                updateFooter()
                flush()
            } else {
                noteDirty = false
                unlinkNote()
                root.footer.toast("“\(name)” was moved or deleted. Your text is still here: ⌘S saves it again", seconds: 8)
            }
        case .failed(let msg):
            noteDirty = true
            root.footer.toast("Couldn't save “\(name)”: \(msg)", seconds: 6)
        }
    }

    // MARK: NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) { root.setActive(true); updateEscCatcher() }
    func windowDidResignKey(_ notification: Notification) { root.setActive(false); updateEscCatcher() }

    func windowDidResize(_ notification: Notification) {
        if panel.inLiveResize || simulatingResize { FrameClock.shared.noteLiveFrame(.resizeFrame) }
        // Resized by hand while the sheet is open: keep that size afterwards.
        if panel.inLiveResize { frameBeforeSheet = nil }
    }

    func windowDidEndLiveResize(_ notification: Notification) { scheduleSave() }

    func windowDidMove(_ notification: Notification) {
        if !movingProgrammatically { FrameClock.shared.noteLiveFrame(.dragFrame) }
        // Dragged while the sheet is open: the smaller frame comes back where it now is.
        if !movingProgrammatically, let before = frameBeforeSheet {
            let f = panel.frame
            frameBeforeSheet = NSRect(x: f.minX, y: f.maxY - before.height, width: before.width, height: before.height)
        }
        scheduleSave()
    }

    private var movingProgrammatically = false

    func windowDidChangeScreen(_ notification: Notification) {
        if let s = panel.screen { FrameClock.shared.attach(to: s) }
        if hud.isVisible { hud.place(on: panel.screen) }
    }
}

enum SampleDraft {
    static let text = """
    # Munja

    Write here. ⇧⌘Space shows, focuses or hides this panel from anywhere, and Esc tucks it away. Nothing is lost: the draft, caret and scroll position come back exactly as you left them, even after a relaunch.

    ⌘↵ sends: the text lands where your cursor was (a terminal, Claude Code, Codex, any text field), unsubmitted. Your clipboard is put back afterwards, and ⌘Z brings the draft back here.
    ⇧⌘↵ sends and submits: the same, then Return, so the message goes straight into the chat.
    Paste a screenshot or drop files here: they ride along as file paths the agent can open.

    - Drag the top edge to move it, or ⌘-drag from anywhere
    - Pull any edge or corner to resize. Tall and narrow works too
    - ⌘B, ⌘I and ⌘E wrap the selection in **bold**, *italic* and `code`
    - Lists continue when you press Enter; Tab and ⇧Tab indent and outdent
    - ⌘⌥M switches to all-monospace, ⌘⌥T tries the next look
    - ⌘⌥L shows the latency HUD

    ⌘S saves the draft as a note: in ~/Documents/Munja, a folder of its own or any folder on your Mac, with Finder tags. From then on the draft is that note and saves into it as you type.

    ⌘P finds what you saved. Type a few letters of a name, #tag for a tag, or open a folder and look around. ↵ opens a note to edit it; ⇧↵ puts a copy of it in your draft, so a saved prompt stays as it was. ⌘N starts a new draft.

    """
}
