import AppKit
import Carbon.HIToolbox
import QuartzCore

/// A note ⌘⌫ moved to the Trash, so ⌘Z can put it back.
struct TrashedNote {
    let url: URL
    let trash: URL
    /// It was the draft's note, as of this draft (`draftGeneration`).
    let wasDraft: Bool
    let generation: Int
    let mtime: Double?
}

/// ⌘P: what you saved. ↵ on a note makes the draft that note, as one undo
/// step (a note the draft was gets its last edits written in first, and ⌘Z
/// brings back whatever was here). ⇧↵ puts a copy of the note in the draft
/// at the caret, so a saved prompt can be reused without changing it. ⌘⌫
/// moves the highlighted note to the Trash; ⌘Z puts it back while ⌘P is open.
extension MunjaController {
    func installPicker() {
        let p = root.picker
        p.sources = { [weak self] in self?.pickSources }
        p.actions = { [weak self] in self?.pickActions() ?? [] }
        p.onPick = { [weak self] e, copy in self?.picked(e, copy: copy) }
        p.onShow = { [weak self] pane in self?.showSession(pane) }
        p.onCancel = { [weak self] esc in
            guard let self else { return }
            let summoned = self.sessionsSummoned
            self.pickerClosed()
            // The system-wide ⌘J brought Munja up for this list: esc puts it away again, back where you were.
            if esc, summoned { self.hide(eventTime: NSApp.currentEvent?.timestamp ?? CACurrentMediaTime()) }
        }
        p.sendContext = { [weak self] in (self?.targetIsRex == true ? self?.frontPane : nil, self?.rexVisits ?? []) }
        p.onMarksChange = { [weak self] in self?.setPickerFooter() }
        p.onRowLeft = { [weak self] in self?.root.footer.toast("That thread just left the list · ↑↓ to pick another", seconds: 4) }
        p.rex.onChange = { [weak self] in self?.rexChanged() }
        p.rex.start()
        // A first scan soon after launch, so the first ⌘P has everything at once.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, !p.index.ready else { return }
            p.index.refresh(self.pickSources) {}
        }
    }

    var pickSources: NoteIndex.Sources {
        NoteIndex.Sources(root: NoteLibrary.root, known: knownNotes, keep: noteURL?.standardizedFileURL.path)
    }

    // MARK: Opening and closing

    func togglePicker() {
        if root.picker.isOpen { closePicker() } else { openPicker() }
    }

    func openPicker(_ mode: PickerSheet.Mode = .notes) {
        guard !root.sheet.isOpen, !root.picker.isOpen else { return }
        editor.hideBar(animated: false)
        growForOverlay(400)
        // Undo in the field would share the window's undo stack with the draft.
        (panel.fieldEditor(true, for: nil) as? NSTextView)?.allowsUndo = false
        root.picker.open(mode)
        setPickerFooter()
    }

    private func setPickerFooter() {
        let p = root.picker
        guard p.isOpen else { return }
        // Threads marked in ⌘J: ⌘↵ means all of them, and the footer says so first.
        if p.mode == .sessions, !p.marks.isEmpty {
            let gone = p.marksNotListed
            root.footer.set(left: nil, right: "\(p.marks.count) marked\(gone > 0 ? " (\(gone) not listed now)" : "")"
                + "   ⌘↵ send to all   ⇧⌘↵ submit to all   ⌥↵ unmark   esc back")
            return
        }
        root.footer.set(left: nil, right: p.mode == .sessions
            ? "↵ go there   ⇥ show in Rex   ⌘↵ send   ⌥↵ mark   ⇧⌘↵ submit   ⌘↑↓ sessions   esc back"
            : "↵ open   ⇧↵ use a copy   ⌘⌫ delete   esc back")
    }

    /// ⌘1–⌘5 in ⌘J, by key code (so any keyboard layout works).
    static let digitKeys: [Int: Int] = [kVK_ANSI_1: 1, kVK_ANSI_2: 2, kVK_ANSI_3: 3, kVK_ANSI_4: 4, kVK_ANSI_5: 5]

    /// ⌘J: the agents in Rex, to pick where ⌘↵ sends. From ⌘P it switches over.
    func toggleSessions() {
        if root.picker.isOpen { switchPicker(to: root.picker.mode == .sessions ? nil : .sessions) } else { openPicker(.sessions) }
    }

    /// ⌘P and ⌘J while the picker is open: the other list, or (its own key) closed.
    private func switchPicker(to mode: PickerSheet.Mode?) {
        guard let mode else { closePicker(); return }
        sessionsSummoned = false
        if !trashed.isEmpty { trashed = []; root.footer.endToast() }
        root.picker.close()
        root.picker.open(mode)
        setPickerFooter()
    }

    /// Rex's news, as it happens: the thread ⌘↵ goes to may have a new name
    /// (Claude Code names the conversation as it goes) or a new status for
    /// the footer, and ⌘J's rows change in place.
    func rexChanged() {
        // (Or its Mac a better one, once that Mac's Rex app is open.)
        if let t = frontPane, let now = root.picker.rex.current(t), now != t { frontPane = now }
        if threadShown != threadNow { updateFooter() }
        // The thread in front may be another one now (the session's active tab or focused pane changed).
        rexWhereChanged()
        root.picker.sessionsChanged()
        // A marked thread may have left the list, or come back.
        if !root.picker.marks.isEmpty { setPickerFooter() }
    }

    /// ↵ on a ⌘J row: Rex goes to that thread, and so ⌘↵ goes there, as to
    /// any thread Rex shows (until you move on, in ⌘J or in Rex).
    /// `quiet`: a send follows, and its message matters more than Rex's.
    /// `visit`: it counts as going there now (⇥ leaves that to the dwell).
    private func chooseSession(_ pane: Rex.Pane, quiet: Bool = false, visit: Bool = true) {
        // From now until Rex has answered, the pick is where ⌘↵ goes (see pickHolds).
        rexJump += 1
        rexJumping = true
        rexShowUntil = 0
        frontPane = pane
        setTarget(NSRunningApplication.runningApplications(withBundleIdentifier: Rex.appBundleID).first)
        if visit { visited(pane) }
        updateFooter()
        showInRex(pane, jump: rexJump, quiet: quiet)
    }

    /// ⇥ in ⌘J: Rex goes to the thread, and ⌘J stays up to go on to another
    /// (PickerSheet.showInRex). Esc leaves Rex there, and ⌘↵ goes there, as to
    /// any thread Rex shows. It's a visit only if Rex stays on it a moment
    /// (visitDwell), so the threads passed on the way don't fill Recent.
    private func showSession(_ pane: Rex.Pane) {
        chooseSession(pane, visit: false)
        // The ✓ moves to it now, not when Rex's news comes.
        root.picker.sessionsChanged()
    }

    /// Rex on this Mac goes to the picked pane, behind Munja: the keyboard
    /// stays in the draft (see pickHolds). The pick holds for exactly as long
    /// as the jump takes, however long that is. Then:
    /// - Rex went there: a moment more for it to come forward, then Rex is
    ///   asked what it shows, as after any move.
    /// - It didn't: Rex is asked at once, and the footer says why.
    private func showInRex(_ pane: Rex.Pane, jump: Int, quiet: Bool) {
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: Rex.appBundleID).map(\.processIdentifier))
        let t0 = CACurrentMediaTime()
        Rex.show(pane, appPIDs: pids) { [weak self] why in
            guard let self else { return }
            DebugLog.add(String(format: "rex show %@%@: %.1f ms%@", pane.label, pane.onMac, (CACurrentMediaTime() - t0) * 1000,
                                why.map { " (didn't: \($0))" } ?? ""))
            // Another thread has been picked since: the time is that pick's now.
            guard jump == self.rexJump else { return }
            self.rexJumping = false
            guard let why else {
                // Rex may come forward a moment after it answers.
                self.rexShowUntil = CACurrentMediaTime() + 0.5
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self, jump == self.rexJump else { return }
                    self.rexShowUntil = 0
                    self.followRex()
                }
                return
            }
            // ⌘↵ follows what Rex shows, which isn't the pick.
            self.rexShowUntil = 0
            self.followRex()
            if !quiet { self.root.footer.toast("Rex didn't go to “\(pane.label)”\(pane.onMac): \(why)", seconds: 5) }
        }
    }

    func closePicker(restoreFrame: Bool = true) {
        root.picker.close()
        pickerClosed(restoreFrame: restoreFrame)
    }

    func pickerClosed(restoreFrame: Bool = true) {
        openingPick = false
        sessionsSummoned = false
        // ⌘Z is the draft's again (the Trash still has them): drop the toast that offered it.
        if !trashed.isEmpty { trashed = []; root.footer.endToast() }
        if restoreFrame { restoreAfterSheet() }
        updateFooter()
        panel.makeFirstResponder(editor.focusView)
    }

    /// While the picker is open: ⌘P closes it, ⌘↵ opens the highlighted row,
    /// the field's editing keys reach it, ⌘W hides; nothing reaches the draft.
    func pickerKey(_ e: NSEvent) -> Bool {
        guard root.picker.isOpen else { return false }
        let mods = e.modifierFlags.intersection(KeyCommand.relevant)
        guard mods.contains(.command) else { return false }
        let ch = e.charactersIgnoringModifiers?.lowercased() ?? ""
        let code = Int(e.keyCode)
        let sessions = root.picker.mode == .sessions
        if (ch == "p" || code == Keys.p), mods == .command { switchPicker(to: sessions ? .notes : nil); return true }
        if (ch == "j" || code == kVK_ANSI_J), mods == .command { sessionsKey(); return true }
        if code == Keys.returnKey, sessions {
            // With threads marked, ⌘↵ is for them, and not for the highlighted row.
            if root.picker.marks.isEmpty { sendToHighlightedSession(submit: mods.contains(.shift)) }
            else { sendToMarked(submit: mods.contains(.shift)) }
            return true
        }
        // ⇧⌘A: mark every thread the typed words show (⌘A stays the field's).
        if sessions, (ch == "a" || code == Keys.a), mods == [.command, .shift] {
            if !root.picker.markAllShown() { root.footer.toast("Type which threads first: ⇧⌘A marks the ones shown", seconds: 4) }
            return true
        }
        // ⌘↑⌘↓: the previous or next session, as in Rex's Quickstep.
        if sessions, code == kVK_UpArrow || code == kVK_DownArrow, mods == .command {
            root.picker.jumpSection(code == kVK_DownArrow ? 1 : -1)
            return true
        }
        // ⌘1–⌘5: the numbered agents, picked as with ↵.
        if sessions, mods == .command, let n = MunjaController.digitKeys[code] {
            root.picker.pick(number: n)
            return true
        }
        if code == Keys.returnKey { root.picker.activateHighlighted(copy: mods.contains(.shift)); return true }
        if code == Keys.delete, mods == .command { trashHighlighted(); return true }
        if (ch == "z" || code == Keys.z), mods == .command { putBackTrashed(); return true }
        // The shortcuts the action rows show work here too.
        if (ch == "n" || code == Keys.n), mods == .command { run(.newDraft); return true }
        if (ch == "s" || code == Keys.s), mods == .command {
            if noteURL == nil || draftIsHandoff { run(.save) } else { closePicker(); saveCommand() }
            return true
        }
        if (ch == "s" || code == Keys.s), mods == [.command, .shift] { run(noteURL == nil ? .save : .rename); return true }
        if mods == .command, ["a", "c", "x", "v", "w"].contains(ch)
            || [Keys.a, Keys.c, Keys.x, Keys.v, kVK_ANSI_W].contains(code) { return false }
        return true
    }

    private func picked(_ e: PickEntry, copy: Bool) {
        guard !openingPick else { return }
        switch e.kind {
        case .note, .path:
            guard let u = e.url else { return }
            if copy { useCopy(of: u) } else { openNote(u) }
        case .action:
            if let a = e.action { run(a) }
        case .session:
            guard let pane = e.pane else { return }
            chooseSession(pane)
            closePicker()
            root.footer.toast("Rex is on “\(pane.label)”\(pane.onMac) · ⌘↵ sends there", seconds: 3)
        default:
            break
        }
    }

    /// ⌘↵ on a ⌘J row: send the draft there now (and from now on); ⇧⌘↵ submits it too.
    /// Only to the row you put the highlight on: if that thread has left
    /// the list (the highlight is on a neighbour now), nothing is sent.
    private func sendToHighlightedSession(submit: Bool) {
        guard root.picker.highlightIsChosen(), let e = root.picker.highlightedEntry, e.kind == .session, let pane = e.pane,
              !stillSending() else { return }
        chooseSession(pane, quiet: true)
        closePicker()
        sendDraft(eventTime: NSApp.currentEvent?.timestamp ?? CACurrentMediaTime(), submit: submit, pane: pane)
    }

    /// ⌘↵ in ⌘J with threads marked (⌥↵, ⌘-click): the draft goes to every one of them,
    /// ⇧⌘↵ submits it in each. Rex stays where it is, and so does where a
    /// plain ⌘↵ goes afterwards: the marks are this ⌘J visit's only.
    /// - All arrived: the draft clears and Munja goes, as after any send.
    /// - Some didn't: Munja, ⌘J and the draft stay, with only those threads
    ///   still marked, so ⌘↵ again tries just them. A thread that may have it
    ///   (the paste went out, and Rex didn't say it arrived) isn't one of
    ///   them: it's unmarked and named, to be looked at before any retry.
    private func sendToMarked(submit: Bool) {
        let picker = root.picker
        let panes = picker.markedPanes
        guard !panes.isEmpty, !stillSending(), let text = draftToSend() else { return }
        rexSendingTo = panes.count == 1 ? "“\(panes[0].label)”\(panes[0].onMac)" : "the \(panes.count) marked threads"
        let visit = picker.visit
        let t0 = CACurrentMediaTime()
        Rex.sendAll(text, to: panes, submit: submit) { [weak self] all in
            guard let self else { return }
            self.rexSendingTo = nil
            let arrived = all.filter(\.arrived), failed = all.filter { !$0.arrived }
            DebugLog.add(String(format: "rex send to %d marked%@: %d arrived, %.1f ms in all · ", all.count, submit ? " (submit)" : "",
                                arrived.count, (CACurrentMediaTime() - t0) * 1000)
                + all.map { d in
                    String(format: "%@%@ %.1f ms", d.pane.label, d.pane.onMac, d.ms)
                        + (d.unsure.map { " unsure (\($0))" } ?? d.whyNot.map { " failed (\($0))" }
                            ?? d.notSubmitted.map { " not submitted (\($0))" } ?? "")
                }.joined(separator: "; "))
            for d in arrived { self.visited(d.pane) }
            // Still the ⌘J that sent it (not closed since, or opened again).
            let open = picker.isOpen && picker.mode == .sessions && picker.visit == visit
            // What's left marked is what ⌘↵ may try again: not one that may have it already.
            if open { picker.unmark(all.filter { $0.arrived || $0.unsure != nil }.map(\.pane)) }
            let message = MunjaController.multiSendMessage(all, submit: submit)
            guard failed.isEmpty else {
                self.root.footer.toast(message, seconds: 8)
                return
            }
            if open { self.closePicker() }
            self.afterRexSend(text, message: message, needsYou: arrived.contains { $0.notSubmitted != nil })
        }
    }

    /// What the footer says after a send to the marked threads, each by name:
    /// "Sent to 3: A, B, C (iMac) · ⌘Z brings it back", or with some that
    /// didn't take it, "Sent to 2 of 3 · C is asking your permission: answer
    /// it in Rex first". One thread alone reads as any send to it does. A
    /// thread that may have it is named so ("C may have it: Rex didn't say it
    /// arrived…"), and then nothing says the text is only still here.
    static func multiSendMessage(_ all: [Rex.Delivery], submit: Bool) -> String {
        func name(_ d: Rex.Delivery) -> String { d.pane.label + (d.pane.host.map { " (\($0.name))" } ?? "") }
        let arrived = all.filter(\.arrived), failed = all.filter { !$0.arrived }
        let unsubmitted = arrived.filter { $0.notSubmitted != nil }
        if all.count == 1, let d = all.first {
            let quoted = "“\(d.pane.label)”\(d.pane.onMac)"
            if let why = d.unsure { return "\(quoted) may have it: \(why)" }
            if let why = d.whyNot { return "Couldn't send to \(quoted): \(why). Your text is still here" }
            if let why = d.notSubmitted { return "Pasted into \(quoted) but not submitted: \(why)" }
            return (submit ? "Sent and submitted to " : "Sent to ") + quoted + " · ⌘Z brings it back"
        }
        // One problem is said in full; of several, what each is, without the advice.
        // Threads with the same reason that isn't about them (their Mac isn't
        // answering) are named together.
        func problems(_ ds: [Rex.Delivery], _ why: (Rex.Delivery) -> String?) -> String {
            var parts: [(names: [String], why: String, unsure: Bool)] = []
            for d in ds {
                let w = why(d) ?? ""
                if !Rex.isAboutThread(w), let i = parts.firstIndex(where: { $0.why == w }) { parts[i].names.append(name(d)) }
                else { parts.append(([name(d)], w, d.unsure != nil)) }
            }
            return parts.map { p in
                let names = p.names.joined(separator: ", ")
                return p.unsure ? names + " may have it: " + p.why : Rex.said(names, p.why, brief: ds.count > 1)
            }.joined(separator: " · ")
        }
        if failed.isEmpty {
            if unsubmitted.isEmpty {
                return "\(submit ? "Sent and submitted" : "Sent") to \(all.count): " + all.map(name).joined(separator: ", ") + " · ⌘Z brings it back"
            }
            return "Sent to \(all.count), submitted in \(all.count - unsubmitted.count) · " + problems(unsubmitted, \.notSubmitted)
        }
        if arrived.isEmpty, !failed.contains(where: { $0.unsure != nil }) {
            return "Couldn't send to any of the \(all.count) · " + problems(failed, \.whyNot) + " · Your text is still here"
        }
        return "Sent to \(arrived.count) of \(all.count) · " + problems(failed, \.whyNot)
            + (unsubmitted.isEmpty ? "" : " · not submitted in " + unsubmitted.map(name).joined(separator: ", "))
    }

    /// Notes are read from and written to only inside a test's scratch folder.
    private func outsideTestFence(_ url: URL) -> Bool {
        #if MUNJA_CONTROL
        if let fence = NoteLibrary.rootOverride?.deletingLastPathComponent().path, !url.path.hasPrefix(fence + "/") {
            root.footer.toast("Test mode: not opening outside \(fence)")
            DebugLog.add("open refused outside the test fence: \(url.path)")
            return true
        }
        #endif
        return false
    }

    // MARK: Opening a note: the draft becomes it, as after a save

    func openNote(_ url: URL) {
        let url = url.standardizedFileURL
        let name = url.deletingPathExtension().lastPathComponent
        if outsideTestFence(url) { return }
        if url.path == noteURL?.standardizedFileURL.path {
            closePicker()
            root.footer.toast("“\(name)” is the draft already")
            return
        }
        openingPick = true
        let t0 = CACurrentMediaTime()
        store.readNote(url) { [weak self] r in
            guard let self else { return }
            self.openingPick = false
            // Closed (esc, hidden) while it was read: leave the draft alone.
            guard self.root.picker.isOpen else { return }
            switch r {
            case .failure(let e):
                self.root.footer.toast("Couldn't open “\(name)”: \(e.localizedDescription)", seconds: 5)
            case .success(let n):
                self.closePicker()
                let hadText = !self.editor.isEmpty
                // A note the draft was keeps its last edits.
                if self.noteURL != nil { self.unlinkNote() }
                self.draftGeneration += 1
                if hadText {
                    // One undo step: ⌘Z lets go of this note (registered last, so
                    // undone first), then puts back what was here.
                    let um = self.editor.undoManager
                    um?.beginUndoGrouping()
                    self.editor.replaceAll(with: n.text, attachments: n.attachments, actionName: "Open Note")
                    um?.registerUndo(withTarget: self) { c in
                        guard c.noteURL?.standardizedFileURL.path == url.path else { return }
                        c.unlinkNote()
                        c.updateFooter()
                        c.root.footer.toast("Back to what was here · “\(name)” keeps what it had", seconds: 3)
                    }
                    um?.setActionName("Open Note")
                    um?.endUndoGrouping()
                } else {
                    self.editor.load(text: n.text, selection: NSRange(location: 0, length: 0), attachments: n.attachments)
                }
                self.editor.select(NSRange(location: 0, length: 0))
                self.editor.scrollToSelection()
                // Linked exactly as after a save; readNote counted the read as seen (noteSeen).
                self.noteURL = url
                self.noteMTime = n.mtime
                self.noteBookmark = n.bookmark
                self.noteDirty = false
                self.textDirty = true
                self.lastEdit = 0
                self.rememberNote(url)
                self.updateFooter()
                let label = self.noteLabel ?? name
                self.root.footer.toast("Opened · \(label)" + (hadText ? " · ⌘Z brings back what was here" : ""),
                                       seconds: hadText ? 4 : 2.5)
                DebugLog.add(String(format: "open note %.1f ms (%d chars, %d chips)",
                                    (CACurrentMediaTime() - t0) * 1000, n.text.count, n.attachments.count))
                self.flush()
            }
        }
    }

    // MARK: Using a copy: the note's text goes into the draft, the note stays as it was

    func useCopy(of url: URL) {
        let url = url.standardizedFileURL
        let name = url.deletingPathExtension().lastPathComponent
        if outsideTestFence(url) { return }
        openingPick = true
        store.readNote(url) { [weak self] r in
            guard let self else { return }
            self.openingPick = false
            guard self.root.picker.isOpen else { return }
            switch r {
            case .failure(let e):
                self.root.footer.toast("Couldn't read “\(name)”: \(e.localizedDescription)", seconds: 5)
            case .success(let n):
                self.closePicker()
                var text = n.text
                while text.last?.isNewline == true { text.removeLast() }
                self.editor.insert(text, attachments: n.attachments, actionName: "Use a Copy")
                self.editor.scrollToSelection()
                self.rememberNote(url)
                let what = Handoffs.contains(url, root: NoteLibrary.root) ? "handoff" : "note"
                self.root.footer.toast("A copy of “\(name)” · the \(what) stays as it was", seconds: 3)
            }
        }
    }

    // MARK: Deleting: ⌘⌫ moves a note to the Trash, ⌘Z puts it back

    /// The highlighted note or handoff goes to the Trash. The draft's own note
    /// gets its last edits written in first; the draft keeps its text.
    func trashHighlighted() {
        guard let e = root.picker.highlightedEntry else { return }
        guard e.kind == .note, let url = e.url?.standardizedFileURL else {
            if e.kind == .folder { root.footer.toast("⌘⌫ deletes notes, not folders: use Finder for a folder", seconds: 3) }
            return
        }
        if outsideTestFence(url) { return }
        let name = url.deletingPathExtension().lastPathComponent
        let wasDraft = url.path == noteURL?.standardizedFileURL.path
        let mtime = wasDraft ? noteMTime : nil
        if wasDraft { unlinkNote() }    // queued before the move, so the Trash gets the last edits
        let generation = draftGeneration
        root.picker.hideNote(url.path)
        store.trashNote(url) { [weak self] r in
            guard let self else { return }
            switch r {
            case .failure(let err):
                if wasDraft { self.relink(url, mtime: mtime, generation: generation) }
                self.root.picker.noteBack(url.path)
                self.root.footer.toast("Couldn't move “\(name)” to the Trash: \(err.localizedDescription)", seconds: 5)
            case .success(let trash):
                let canUndo = trash != nil && self.root.picker.isOpen
                if let trash, self.root.picker.isOpen {
                    self.trashed.append(TrashedNote(url: url, trash: trash, wasDraft: wasDraft,
                                                    generation: generation, mtime: mtime))
                }
                self.root.picker.noteGone(url.path)
                self.root.footer.toast("“\(name)” is in the Trash"
                                       + (wasDraft ? " · the draft keeps its text" : "")
                                       + (canUndo ? " · ⌘Z puts it back" : ""), seconds: 4)
                DebugLog.add("trashed \(e.handoff ? "handoff" : "note") \(url.path)")
            }
        }
    }

    /// ⌘Z in ⌘P: the last note ⌘⌫ moved to the Trash goes back where it was.
    /// If it was the draft's and the draft is still that text, the draft is it again.
    func putBackTrashed() {
        guard let t = trashed.popLast() else { return }
        let name = t.url.deletingPathExtension().lastPathComponent
        store.putBack(t.trash, to: t.url) { [weak self] err in
            guard let self else { return }
            if let err {
                self.root.footer.toast("Couldn't put “\(name)” back: \(err.localizedDescription). It's still in the Trash", seconds: 6)
                return
            }
            let relinked = t.wasDraft && self.relink(t.url, mtime: t.mtime, generation: t.generation)
            self.root.picker.noteBack(t.url.path)
            self.root.footer.toast("“\(name)” is back" + (relinked ? " · the draft is it again" : ""), seconds: 3)
            DebugLog.add("put back \(t.url.path)")
        }
    }

    /// The draft becomes its note again, unless it has been replaced since.
    @discardableResult
    private func relink(_ url: URL, mtime: Double?, generation: Int) -> Bool {
        guard noteURL == nil, draftGeneration == generation else { return false }
        noteURL = url
        noteMTime = mtime
        noteBookmark = NoteLibrary.bookmark(url)
        noteDirty = true    // anything typed since goes in
        updateFooter()
        scheduleSave()
        return true
    }

    // MARK: Actions

    func pickActions() -> [PickEntry] {
        var out: [PickEntry] = []
        func add(_ a: PickAction, _ title: String, _ symbol: String, _ shortcut: String, detail: String = "") {
            var e = PickEntry(kind: .action, id: "action:" + a.rawValue, title: title)
            e.action = a
            e.symbol = symbol
            e.shortcut = shortcut
            e.detail = detail
            e.key = Fuzzy.key(title)
            e.mask = Fuzzy.mask(e.key)
            out.append(e)
        }
        add(.newDraft, "New draft", "square.and.pencil", "⌘N")
        if noteURL == nil {
            add(.save, "Save as note", "square.and.arrow.down", "⌘S")
        } else if draftIsHandoff {
            add(.save, "Keep this handoff as a note", "square.and.arrow.down", "⌘S")
        } else {
            add(.rename, "Rename, move or tag this note", "pencil", "⇧⌘S")
            add(.reveal, "Show this note in Finder", "doc.viewfinder", "")
        }
        add(.revealFolder, "Open the Munja folder in Finder", "folder", "")
        let looks = Look.all
        let next = looks[((looks.firstIndex(of: Look.current) ?? 0) + 1) % looks.count]
        add(.nextLook, "Next look", "paintpalette", "⌘⌥T", detail: "\(Look.current.name) → \(next.name)")
        add(.mono, typography.mono ? "Proportional type" : "Monospace type", "textformat", "⌘⌥M")
        add(.hud, hud.isVisible ? "Hide the latency HUD" : "Show the latency HUD", "speedometer", "⌘⌥L")
        add(.stress, "Stress document", "text.alignleft", "⌘⌥⇧S", detail: "5,000 lines")
        return out
    }

    private func run(_ a: PickAction) {
        switch a {
        case .save, .rename:
            // The save sheet takes over the grown panel; it puts the size back.
            closePicker(restoreFrame: false)
            openSaveSheet()
            if !root.sheet.isOpen { restoreAfterSheet() }
        case .newDraft:
            closePicker()
            newDraft()
        case .reveal:
            closePicker()
            if let u = noteURL { NSWorkspace.shared.activateFileViewerSelecting([u]) }
        case .revealFolder:
            closePicker()
            let root = NoteLibrary.root
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            NSWorkspace.shared.open(root)
        case .stress:
            closePicker()
            loadStressDocument()
        case .nextLook:
            closePicker()
            cycleLook()
        case .mono:
            closePicker()
            toggleMono()
        case .hud:
            closePicker()
            toggleHUD()
        }
    }
}
