import AppKit
import QuartzCore

/// ⌘P: one quick picker over the panel, Spotlight or Raycast style. It finds
/// what you saved (notes, their folders and tags) and a few actions as you type.
///
/// - Words match note names and their folders (fuzzy), or whole words in the text.
/// - `#tag` keeps notes with that Finder tag; typing `#` lists the tags.
///   A tag with a space in it is written in quotes, as in the save sheet.
/// - A folder row opens the folder: its name becomes a chip before the field,
///   and what you type searches inside it. ⌫ on an empty field goes up a level.
/// - `~/` or `/` types a path: folders and notes anywhere, completed like a shell.
///
/// ↑↓ move, ↵ opens, ⇧↵ (or ⇧-click) uses a copy of a note, ⇥ completes (a
/// folder, a tag, a path), esc backs out: it clears what's typed, then leaves
/// the folder, then closes.
///
/// ⌘J opens it on the agents running in Rex instead: ↵ takes Rex to the one
/// picked, and ⌘↵ sends to it (see RexSessions). ⇥ takes Rex there too but
/// keeps ⌘J up, to go on to another, as ⌘⇥ goes through apps (see
/// `showInRex`). ⌥↵ or ⌘-click marks a thread, and ⌘↵ then sends to every
/// marked thread at once (see `marks`).
final class PickerSheet: NSView, NSTextFieldDelegate {
    enum Mode { case notes, sessions }
    private(set) var mode = Mode.notes
    let rex = RexSessions()
    /// ⌘J: the thread Rex shows (if ⌘↵ goes there now), and the threads you
    /// went to (`Rex.Pane.key`), the latest first.
    var sendContext: () -> (current: Rex.Pane?, visits: [RexVisit]) = { (nil, []) }
    /// ⌘J: words "done 3m" again as the minutes pass (Rex isn't asked).
    private var agoTimer: Timer?
    /// ⌘J: an arrow, a ⌘ key or typing moved the highlight since it opened.
    private var moved = false
    /// ⌘J: the threads marked with ⌥↵ or ⌘-click, in the order marked: where ⌘↵ sends
    /// while there are any. They belong to this visit: opening and closing
    /// ⌘J both drop them, so a mark never becomes where ⌘↵ goes later. A
    /// marked thread that's filtered out, or no longer listed, stays marked
    /// (and counted in the footer): only you unmark, so ⌘↵ never turns
    /// from "the marked ones" into "this row" behind your back.
    private(set) var marks: [Rex.Pane] = []
    /// The marks changed (the footer counts them).
    var onMarksChange: (() -> Void)?
    /// ⌘J: the row the highlight was on, if its thread has left the live list
    /// since you put it there (or ⌘J opened on it). The highlight is then on
    /// the row that took its place, which you didn't choose: ↵, ⌘↵ and ⇥ do
    /// nothing with it (`onRowLeft` says why) until you move it, or the thread
    /// comes back.
    private var leftID: String?
    var onRowLeft: (() -> Void)?
    /// Counts ⌘J's openings, so a send's answer can tell its own visit from a later one.
    private(set) var visit = 0

    /// The row chosen, and whether to use a copy (⇧) rather than open it.
    var onPick: ((PickEntry, Bool) -> Void)?
    /// ⌘J's ⇥: Rex goes to this thread, and ⌘J stays up.
    var onShow: ((Rex.Pane) -> Void)?
    /// Closed without a pick: by esc (true), or by a click beside the card.
    var onCancel: ((_ esc: Bool) -> Void)?
    var sources: () -> NoteIndex.Sources? = { nil }
    var actions: () -> [PickEntry] = { [] }
    let index = NoteIndex()
    private let paths = PathLister()

    /// Over the dimmed draft, the panel's top edge and its footer still move it.
    private let grabTop = DragHandle(), grabFooter = DragHandle()
    private let card = SheetCard()
    private let lens = NSImageView()
    private let chip = ScopeChip()
    private let field = SheetField()
    /// What to type, behind the empty field. (A placeholder can't change while
    /// the field is being edited, and it changes on entering a folder.)
    private let hint = NSTextField(labelWithString: "")
    private let list = SuggestionList()
    private let listScroll = NSScrollView()
    private let empty = NSTextField(labelWithString: "")

    private(set) var isOpen = false
    /// The folder being browsed or searched in.
    private(set) var scope: URL?
    private(set) var results: [PickEntry] = []
    private var actionEntries: [PickEntry] = []
    private(set) var lastSearchMs = 0.0

    static let queryHeight: CGFloat = 46
    static let maxRows: CGFloat = 13

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
        addSubview(grabTop)
        addSubview(grabFooter)
        addSubview(card)

        lens.imageScaling = .scaleNone
        card.addSubview(lens)
        chip.isHidden = true
        chip.onClick = { [weak self] in self?.up() }
        card.addSubview(chip)

        field.font = NSFont.systemFont(ofSize: 16)
        field.delegate = self
        hint.font = field.font
        hint.lineBreakMode = .byTruncatingTail
        card.addSubview(hint)
        card.addSubview(field)

        list.rowHeight = 30
        list.titleFont = NSFont.systemFont(ofSize: 13.5)
        listScroll.documentView = list
        listScroll.drawsBackground = false
        listScroll.contentView.drawsBackground = false
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.scrollerStyle = .overlay
        listScroll.borderType = .noBorder
        listScroll.verticalScrollElasticity = .none
        card.addSubview(listScroll)
        list.onClick = { [weak self] i in
            guard let self else { return }
            self.leftID = nil
            self.list.highlighted = i
            let mods = NSApp.currentEvent?.modifierFlags ?? []
            // ⌘-click in ⌘J marks the thread (the panel doesn't take it as a move: `takesCommandClick`).
            if self.mode == .sessions, mods.contains(.command) { self.moved = true; self.toggleMark(); return }
            self.activate(i, copy: mods.contains(.shift))
        }

        empty.font = NSFont.systemFont(ofSize: 12.5)
        empty.alignment = .center
        empty.isHidden = true
        card.addSubview(empty)
        lookChanged()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// A click outside the card closes the picker.
    override func mouseDown(with event: NSEvent) { cancel() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override func draw(_ dirtyRect: NSRect) {
        // Dim the draft behind the card.
        Palette.background.withAlphaComponent(0.55).setFill()
        bounds.fill()
    }

    /// Colors and symbols for the current look.
    func lookChanged() {
        lens.image = SaveSheet.symbol("magnifyingglass", color: Palette.mute)
        field.textColor = Palette.text
        empty.textColor = Palette.mute
        hint.textColor = Palette.dim
        updatePlaceholder()
        card.updateShadow()
        for v in [self, card, list, chip, field] { v.needsDisplay = true }
    }

    // MARK: Opening and closing

    func open(_ mode: Mode = .notes) {
        isOpen = true
        self.mode = mode
        list.takesCommandClick = mode == .sessions
        scope = nil
        field.stringValue = ""
        paths.reset()
        actionEntries = mode == .notes ? actions() : []
        chip.isHidden = true
        updatePlaceholder()
        isHidden = false
        moved = false
        leftID = nil
        marks = []
        visit += 1
        if mode == .sessions { rex.beginVisit() }
        refresh(keep: mode == .sessions ? targetRowID : nil)
        card.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.1
            card.animator().alphaValue = 1
        }
        refocus()
        if mode == .sessions {
            // The live list is showing already; its rows change in place as Rex's news comes (sessionsChanged).
            agoTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.sessionsChanged() }
            return
        }
        // Notes on disk arrive in a moment (only what changed is read again);
        // until then the last scan shows.
        rescan()
    }

    /// ⌘J's row for where ⌘↵ sends now, if it's a thread in Rex (else the first row).
    private var targetRowID: String? {
        sendContext().current.map { RexSessions.recentPrefix + $0.key }
    }

    /// Rex's list changed while ⌘J is open: the rows change where they are.
    func sessionsChanged() {
        guard isOpen, mode == .sessions else { return }
        // Not moved yet: on the picked one, once it's listed.
        refresh(keep: moved ? highlightedID : targetRowID, live: true)
    }

    /// Whether the highlighted row is one you chose. If the thread you were
    /// on has left the list, it isn't, and the footer says so.
    func highlightIsChosen() -> Bool {
        guard mode == .sessions, leftID != nil else { return true }
        onRowLeft?()
        return false
    }

    private func rescan(keep: String? = nil) {
        guard let src = sources() else { return }
        index.refresh(src) { [weak self] in
            guard let self else { return }
            // Hidden until a scan no longer finds them (one from before the move still does).
            if !self.gone.isEmpty {
                let found = Set(self.index.notes.map(\.path))
                self.gone = self.gone.filter(found.contains)
            }
            guard self.isOpen else { return }
            self.refresh(keep: keep ?? self.highlightedID)
        }
    }

    /// Notes on their way to the Trash: off the list at once.
    private var gone = Set<String>()

    /// ⌘⌫: the row goes now (the one below takes the highlight).
    func hideNote(_ path: String) {
        gone.insert(path)
        guard isOpen, let i = results.firstIndex(where: { $0.id == path }) else { return }
        let next = results[(i + 1)...].first { !$0.isHeader } ?? results[..<i].last { !$0.isHeader }
        refresh(keep: next?.id)
    }

    /// It's in the Trash: the folders and tags are counted again.
    func noteGone(_ path: String) { rescan() }

    /// It couldn't go, or ⌘Z put it back: it comes back highlighted.
    func noteBack(_ path: String) {
        gone.remove(path)
        rescan(keep: path)
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        agoTimer?.invalidate()
        agoTimer = nil
        if mode == .sessions { rex.endVisit() }
        isHidden = true
        results = []
        list.rows = []
        marks = []
    }

    func refocus() {
        window?.makeFirstResponder(field)
        if let ed = field.currentEditor() {
            ed.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
        }
    }

    func cancel(esc: Bool = false) {
        close()
        onCancel?(esc)
    }

    // MARK: Results

    var highlightedEntry: PickEntry? {
        results.indices.contains(list.highlighted) ? results[list.highlighted] : nil
    }

    private var highlightedID: String? { highlightedEntry?.id }

    private var pathMode: Bool { mode == .notes && (field.stringValue.hasPrefix("~") || field.stringValue.hasPrefix("/")) }

    /// Search again for what's typed (every keystroke). Keeps the highlight on
    /// `keep` if it is still there, else on the first row.
    /// `live`: Rex's list changed under ⌘J, and you did nothing. Then the
    /// highlight stays on the row it was on; if that thread has left, it goes
    /// to the row now in its place, and `leftID` remembers that you didn't
    /// put it there.
    private func refresh(keep: String?, live: Bool = false) {
        let t0 = CACurrentMediaTime()
        let raw = field.stringValue
        let was = live ? highlightedEntry : nil
        if !live { leftID = nil }
        defer {
            let ms = (CACurrentMediaTime() - t0) * 1000
            lastSearchMs = ms
            Metrics.shared.record(.pickSearch, ms: ms)
        }
        hint.isHidden = !raw.isEmpty
        if mode == .sessions {
            let ctx = sendContext()
            results = rex.entries(raw, current: ctx.current, visits: ctx.visits, now: Date())
            if raw.isEmpty, rex.panes.isEmpty {
                results.append(.header(rex.error.map { "Rex: \($0)" } ?? (rex.ready ? "No agents running in Rex" : "Looking in Rex…")))
            }
        } else if pathMode {
            results = pathResults(raw)
        } else {
            let q = PickQuery(raw)
            if q.isEmpty {
                results = scope.map { index.browse($0.path) } ?? index.home(actions: actionEntries)
            } else {
                results = index.search(q, scope: scope?.path, actions: scope == nil ? actionEntries : [])
            }
        }
        if !gone.isEmpty {
            let left = results.filter { !gone.contains($0.id) }
            // A section label with nothing left under it goes too.
            results = left.indices.filter { !left[$0].isHeader || (left.indices.contains($0 + 1) && !left[$0 + 1].isHeader) }
                .map { left[$0] }
        }
        let t1 = CACurrentMediaTime()
        let now = Date()
        list.rows = results.map { row(for: $0, now: now) }
        let t2 = CACurrentMediaTime()
        var h = results.firstIndex { !$0.isHeader } ?? 0
        if let back = leftID, let i = results.firstIndex(where: { $0.id == back }) {
            // The thread you were on is listed again.
            h = i
            leftID = nil
        } else if let keep, let i = results.firstIndex(where: { $0.id == keep }) {
            h = i
        } else if let was, was.kind == .session {
            if let i = results.firstIndex(where: { $0.id == was.id }) {
                h = i
            } else {
                // Its thread left: the row now in its place (the next one down, else the last one above).
                leftID = was.id
                let at = min(list.highlighted, results.count)
                h = results[at...].firstIndex { !$0.isHeader } ?? results[..<at].lastIndex { !$0.isHeader } ?? h
            }
        }
        list.highlighted = h
        updateEmpty(raw)
        layoutCard()
        list.scrollRow(h)
        let t3 = CACurrentMediaTime()
        DebugLog.add(String(format: "pick search %@ over %d items: %.2f ms (search %.2f, rows %.2f, layout %.2f), %d rows",
                            raw.isEmpty ? (scope.map { "(in \($0.lastPathComponent))" } ?? "(empty)") : raw,
                            index.count, (t3 - t0) * 1000, (t1 - t0) * 1000, (t2 - t1) * 1000, (t3 - t2) * 1000, results.count))
    }

    private func row(for e: PickEntry, now: Date) -> SuggestionList.Row {
        typealias Row = SuggestionList.Row
        switch e.kind {
        case .header:
            return Row(symbol: "", title: e.title, header: true)
        case .note:
            return Row(symbol: e.handoff ? "doc.on.clipboard" : "doc.text", title: e.title, detail: e.detail, tags: e.tags,
                       trailing: Snippet.when(e.date, now: now))
        case .folder:
            return Row(symbol: "folder", title: e.title, detail: e.detail, trailing: PickerSheet.notes(e.count))
        case .tag:
            return Row(symbol: "tag", title: "#" + TagSyntax.written(e.title), trailing: PickerSheet.notes(e.count))
        case .action:
            return Row(symbol: e.symbol, title: e.title, detail: e.detail, trailing: e.shortcut)
        case .path:
            return Row(symbol: e.isFolder ? "folder" : "doc.text", title: e.title, detail: e.detail)
        case .session:
            return Row(symbol: e.symbol, title: e.title, detail: e.detail, accent: e.accent, trailing: e.shortcut,
                       marked: e.pane.map(isMarked) ?? false)
        }
    }

    // MARK: Marks (⌘J)

    func isMarked(_ p: Rex.Pane) -> Bool { marks.contains { $0.isSame(p) } }

    /// The marked threads as they're listed now (a name may have changed
    /// since the mark), in the order marked.
    var markedPanes: [Rex.Pane] { marks.map { rex.current($0) ?? $0 } }

    /// How many of them aren't listed now (the agent quit, or its Mac went quiet).
    var marksNotListed: Int { marks.filter { rex.current($0) == nil }.count }

    /// ⌥↵ or ⌘-click: mark the highlighted thread, or unmark it.
    private func toggleMark() {
        guard mode == .sessions, highlightIsChosen(), let p = highlightedEntry?.pane else { return }
        setMarks(isMarked(p) ? marks.filter { !$0.isSame(p) } : marks + [p])
    }

    // MARK: ⇥ (⌘J)

    /// ⇥: Rex goes to the highlighted thread and ⌘J stays up, to look at it
    /// in Rex and go on to another, as ⌘⇥ goes through apps. Where Rex is
    /// already (⌘J opens on the thread Rex shows), it goes to the next row's
    /// thread instead, so ⇥ ⇥ ⇥ goes down the list and wraps; ⇧⇥ goes up.
    /// Esc then leaves Rex where it is. The rows don't move meanwhile (see
    /// RexSessions.recent), and a thread only passed on the way isn't a
    /// visit (MunjaController.showSession).
    private func showInRex(_ dir: Int) {
        guard mode == .sessions, highlightIsChosen(), let p = highlightedEntry?.pane else { return }
        if let shown = sendContext().current, shown.isSame(p) { cycle(dir, past: shown) }
        guard let to = highlightedEntry?.pane else { return }
        moved = true
        onShow?(to)
    }

    /// The next row (or the one before) with another thread than `shown`, round
    /// from the end to the start. (A thread in Recent is listed under its session too.)
    private func cycle(_ dir: Int, past shown: Rex.Pane) {
        let rows = results.indices.filter { results[$0].kind == .session }
        guard let at = rows.firstIndex(of: list.highlighted) else { return }
        for k in 1..<max(1, rows.count) {
            let i = rows[((at + k * dir) % rows.count + rows.count) % rows.count]
            guard let p = results[i].pane, !p.isSame(shown) else { continue }
            leftID = nil
            list.highlighted = i
            list.scrollRow(i)
            return
        }
    }

    /// ⇧⌘A: mark every thread the typed words show; if they all are, unmark
    /// them. False with nothing typed: every agent on every Mac is too much
    /// to mark with one key.
    func markAllShown() -> Bool {
        guard mode == .sessions, !field.stringValue.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        var shown: [Rex.Pane] = []
        for p in results.compactMap(\.pane) where !shown.contains(where: { $0.isSame(p) }) { shown.append(p) }
        let new = shown.filter { !isMarked($0) }
        setMarks(new.isEmpty ? marks.filter { m in !shown.contains { $0.isSame(m) } } : marks + new)
        return true
    }

    /// After a send to the marked threads: the ones it reached are unmarked,
    /// so the marks left are the ones to try again.
    func unmark(_ panes: [Rex.Pane]) {
        setMarks(marks.filter { m in !panes.contains { $0.isSame(m) } })
    }

    private func setMarks(_ new: [Rex.Pane]) {
        marks = new
        let now = Date()
        list.rows = results.map { row(for: $0, now: now) }
        onMarksChange?()
    }

    static func notes(_ n: Int) -> String { n == 0 ? "" : n == 1 ? "1 note" : "\(n) notes" }

    private func updateEmpty(_ raw: String) {
        let hasRows = results.contains { !$0.isHeader }
        empty.isHidden = hasRows
        guard !hasRows else { return }
        if mode == .sessions { empty.stringValue = "No agent matches" }
        else if pathMode { empty.stringValue = "No folders or notes here" }
        else if raw.isEmpty, let scope { empty.stringValue = "Nothing in \(scope.lastPathComponent) yet" }
        else if raw.isEmpty { empty.stringValue = "Nothing yet: ⌘S saves the draft as a note" }
        else { empty.stringValue = "Nothing matches" }
    }

    private func updatePlaceholder() {
        hint.stringValue = mode == .sessions ? "Send to an agent in Rex  ·  name, session, project, Mac"
            : scope.map { "Search in \($0.lastPathComponent)" } ?? "Notes and actions  ·  #tag  ·  ~/path"
        hint.isHidden = !field.stringValue.isEmpty
    }

    // MARK: Keys

    func controlTextDidChange(_ n: Notification) {
        let ev = NSApp.currentEvent
        let t0 = CACurrentMediaTime()
        let raw = field.stringValue
        // "ideas/" goes into the folder, as a shell would.
        if mode == .notes, !pathMode, raw.count > 1, raw.hasSuffix("/") {
            let q = PickQuery(String(raw.dropLast()))
            if q.tags.isEmpty, q.tagPrefix == nil, !q.words.isEmpty,
               let f = index.search(q, scope: scope?.path, actions: []).first(where: { $0.kind == .folder }), let u = f.url {
                enter(u)
                return
            }
        }
        moved = true
        refresh(keep: nil)
        // Typed (not pasted by a test): time it to the frame that shows it.
        let since = ev?.type == .keyDown && t0 - (ev?.timestamp ?? 0) < 0.25 ? ev!.timestamp : t0
        FrameClock.shared.expectFrame(.pickKeyToFrame, commit: nil, since: since, name: "PickKeyToFrame")
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)):
            let shift = (window as? MunjaPanel)?.lastKeyDown?.modifierFlags.contains(.shift) == true
            if highlightIsChosen() { activate(list.highlighted, copy: shift) }
        case #selector(NSResponder.cancelOperation(_:)):
            backOut()
        case #selector(NSResponder.moveDown(_:)):
            step(1)
        case #selector(NSResponder.moveUp(_:)):
            step(-1)
        case #selector(NSResponder.pageDown(_:)), #selector(NSResponder.scrollPageDown(_:)):
            step(visibleRows)
        case #selector(NSResponder.pageUp(_:)), #selector(NSResponder.scrollPageUp(_:)):
            step(-visibleRows)
        case #selector(NSResponder.moveToBeginningOfDocument(_:)), #selector(NSResponder.scrollToBeginningOfDocument(_:)):
            if mode == .sessions { jumpSection(-1) } else { step(-results.count) }
        case #selector(NSResponder.moveToEndOfDocument(_:)), #selector(NSResponder.scrollToEndOfDocument(_:)):
            if mode == .sessions { jumpSection(1) } else { step(results.count) }
        case #selector(NSResponder.insertTab(_:)):
            if mode == .sessions { showInRex(1) } else { complete(list.highlighted) }
        case #selector(NSResponder.insertBacktab(_:)):
            if mode == .sessions { showInRex(-1) }
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            // ⌥↵ marks in ⌘J; in ⌘P it does what it did.
            guard mode == .sessions else { return false }
            toggleMark()
        case #selector(NSResponder.deleteBackward(_:)):
            guard field.stringValue.isEmpty, scope != nil else { return false }
            up()
        default:
            return false
        }
        return true
    }

    private var visibleRows: Int { max(1, Int(listScroll.frame.height / list.rowHeight) - 1) }

    /// ↑↓: the next row that can be chosen (section labels are skipped).
    private func step(_ by: Int) {
        guard !results.isEmpty else { return }
        moved = true
        leftID = nil
        var i = max(0, min(results.count - 1, list.highlighted + by))
        let dir = by > 0 ? 1 : -1
        while results.indices.contains(i), results[i].isHeader { i += dir }
        if !results.indices.contains(i) {
            i = list.highlighted
            if results[i].isHeader { i = results.firstIndex { !$0.isHeader } ?? 0 }
        }
        list.highlighted = i
        list.scrollRow(i)
    }

    /// ⌘↑⌘↓ in ⌘J, as in Rex's Quickstep: the first row of the previous or
    /// next section (a session, or Recent). Where there are none (typed), the
    /// first or last row.
    func jumpSection(_ dir: Int) {
        let heads = results.indices.filter { results[$0].isHeader }
        let h = list.highlighted
        let here = heads.last { $0 < h }
        let to: Int?
        if dir > 0 {
            to = heads.first { $0 > h }
        } else {
            to = here.flatMap { cur in heads.last { $0 < cur } }
        }
        guard let to else { step(dir > 0 ? results.count : -results.count); return }
        moved = true
        leftID = nil
        guard let i = results[(to + 1)...].firstIndex(where: { !$0.isHeader }) else { return }
        list.highlighted = i
        list.scrollRow(i)
    }

    /// ⌘1–⌘5 in ⌘J: the row with that number, as if picked with ↵.
    func pick(number n: Int) {
        guard let i = results.firstIndex(where: { $0.number == n }) else { return }
        moved = true
        leftID = nil
        list.highlighted = i
        activate(i)
    }

    /// Esc: clear what's typed, then leave the folder (a level at a time), then close.
    private func backOut() {
        if !field.stringValue.isEmpty {
            field.stringValue = ""
            refresh(keep: nil)
        } else if scope != nil {
            up()
        } else {
            cancel(esc: true)
        }
    }

    /// ↵ or a click; with ⇧, a note is used as a copy.
    func activate(_ i: Int, copy: Bool = false) {
        guard results.indices.contains(i) else { return }
        let e = results[i]
        switch e.kind {
        case .header: break
        case .folder: if let u = e.url { enter(u) }
        case .tag: takeTag(e.title)
        case .path where e.isFolder: complete(i)
        default: onPick?(e, copy)
        }
    }

    func activateHighlighted(copy: Bool = false) { activate(list.highlighted, copy: copy) }

    /// ⇥: into a folder, a tag into the query, a path completed.
    private func complete(_ i: Int) {
        guard results.indices.contains(i) else { return }
        let e = results[i]
        switch e.kind {
        case .folder: if let u = e.url { enter(u) }
        case .tag: takeTag(e.title)
        case .path:
            guard let u = e.url else { return }
            setQuery(NoteLibrary.tildePath(u.path) + (e.isFolder ? "/" : ""))
        default: break
        }
    }

    // MARK: Folders and tags

    private func enter(_ folder: URL) {
        scope = folder.standardizedFileURL
        chip.text = NoteLibrary.display(folder)
        chip.isHidden = false
        updatePlaceholder()
        field.stringValue = ""
        refresh(keep: nil)
    }

    /// Out of the folder, to the one above it in the Munja folder (the
    /// folder just left stays highlighted); from anywhere else, out of folders.
    private func up() {
        guard let s = scope else { return }
        let root = NoteLibrary.root.path
        if s.path != root, s.path.hasPrefix(root + "/") {
            scope = s.deletingLastPathComponent().standardizedFileURL
            chip.text = NoteLibrary.display(scope!)
        } else {
            scope = nil
            chip.isHidden = true
        }
        updatePlaceholder()
        field.stringValue = ""
        layoutCard()
        refresh(keep: "folder:" + s.path)
    }

    /// The tag replaces the word (or #tag) being typed: #tag, quoted if it has a space.
    private func takeTag(_ t: String) {
        let raw = field.stringValue
        var s = String(raw[..<TagSyntax.trailingToken(raw).start])
        if let last = s.last, !TagSyntax.isSeparator(last) { s += " " }
        setQuery(s + "#" + TagSyntax.written(t) + " ")
    }

    private func setQuery(_ s: String) {
        field.stringValue = s
        if let ed = field.currentEditor() { ed.selectedRange = NSRange(location: (s as NSString).length, length: 0) }
        refresh(keep: nil)
    }

    // MARK: Paths

    /// `~/...` or `/...`: the folders and notes in the folder typed so far,
    /// the ones matching what follows the last "/" first.
    private func pathResults(_ raw: String) -> [PickEntry] {
        let expanded = (raw as NSString).expandingTildeInPath
        let endsWithSlash = raw.hasSuffix("/")
        var dir = endsWithSlash ? expanded : (expanded as NSString).deletingLastPathComponent
        if dir.isEmpty { dir = "/" }
        let partial = endsWithSlash ? "" : (expanded as NSString).lastPathComponent
        guard let items = paths.items(in: dir, hidden: partial.hasPrefix("."), ready: { [weak self] in
            guard let self, self.isOpen, self.pathMode else { return }
            self.refresh(keep: self.highlightedID)
        }) else { return [] }
        let detail = NoteLibrary.tildePath(dir)
        var scored: [(PathLister.Item, Double)] = []
        let tok = Fuzzy.key(partial)
        for it in items {
            if tok.isEmpty { scored.append((it, 0)); continue }
            if let s = Fuzzy.score([tok], it.key, lastStart: 0) { scored.append((it, s)) }
        }
        scored.sort { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.0.isDir != b.0.isDir { return a.0.isDir }
            return a.0.url.lastPathComponent.localizedStandardCompare(b.0.url.lastPathComponent) == .orderedAscending
        }
        return scored.prefix(80).map { it, _ in
            var e = PickEntry(kind: .path, id: "path:" + it.url.path, title: it.url.lastPathComponent)
            e.detail = detail
            e.url = it.url
            e.isFolder = it.isDir
            return e
        }
    }

    // MARK: Layout

    override func resizeSubviews(withOldSize oldSize: NSSize) { if isOpen { layoutCard() } }

    private func layoutCard() {
        let b = bounds
        let w = max(220, min(b.width - 16, 760))
        let footer = b.height > 260 ? PanelRootView.footerHeight : 0
        let maxH = max(PickerSheet.queryHeight + 8, b.height - 16 - footer)
        let room = maxH - PickerSheet.queryHeight - 8
        let rows = max(1, min(PickerSheet.maxRows, (room / list.rowHeight).rounded(.down)))
        let listH = rows * list.rowHeight
        let h = min(maxH, PickerSheet.queryHeight + 4 + listH + 4)
        card.frame = NSRect(x: ((b.width - w) / 2).rounded(), y: 8, width: w, height: h)
        grabTop.frame = NSRect(x: 0, y: 0, width: b.width, height: card.frame.minY)
        grabFooter.frame = NSRect(x: 0, y: b.height - footer, width: b.width, height: footer)
        grabFooter.isHidden = footer == 0

        let q = PickerSheet.queryHeight
        lens.frame = NSRect(x: 13, y: ((q - 20) / 2).rounded(), width: 20, height: 20)
        var x: CGFloat = 40
        if !chip.isHidden {
            let cw = min(chip.fittingWidth, w * 0.45)
            chip.frame = NSRect(x: x, y: ((q - 24) / 2).rounded(), width: cw, height: 24)
            x += cw + 8
        }
        field.frame = NSRect(x: x, y: ((q - 22) / 2).rounded(), width: max(40, w - x - 14), height: 22)
        hint.frame = field.frame
        card.dividers = [q]
        listScroll.frame = NSRect(x: 0, y: q + 4, width: w, height: max(0, h - q - 8))
        list.fit(in: listScroll)
        empty.frame = NSRect(x: 16, y: q + 4 + min(listScroll.frame.height, 120) / 2 - 9, width: w - 32, height: 18)
        card.needsDisplay = true
    }

    /// For the control socket (tests).
    var debugState: [String: Any] {
        let focused = (window?.firstResponder as? NSTextView)?.delegate === field
        return ["open": isOpen, "mode": mode == .sessions ? "sessions" : "notes",
                "rexMs": rex.lastMs, "rexError": rex.error ?? "", "rexLive": rex.isLive, "query": field.stringValue, "scope": scope?.path ?? "", "focused": focused,
                "highlighted": list.highlighted, "indexReady": index.ready, "indexScanMs": index.scanMs,
                "lastSearchMs": lastSearchMs, "empty": empty.isHidden ? "" : empty.stringValue,
                "visit": visit, "marked": marks.map { $0.label + $0.onMac }, "rowLeft": leftID != nil,
                "markedRows": list.rows.indices.filter { list.rows[$0].marked },
                "rows": list.rows.map { r -> String in
                    if r.header { return "## " + r.title }
                    var s = r.title
                    if !r.detail.isEmpty { s += " | " + r.detail }
                    if !r.tags.isEmpty { s += " | " + TagSyntax.display(r.tags) }
                    if !r.trailing.isEmpty { s += " | " + r.trailing }
                    return s
                },
                "counts": ["notes": index.notes.count, "folders": index.folders.count, "tags": index.tags.count],
                "card": NSStringFromRect(card.frame)]
    }
}

extension PickEntry {
    var isHeader: Bool { kind == .header }
}

/// The folder being searched in, before the picker's field.
final class ScopeChip: NSView {
    var text = "" { didSet { needsDisplay = true } }
    var onClick: (() -> Void)?
    private static let font = NSFont.systemFont(ofSize: 12.5, weight: .medium)

    var fittingWidth: CGFloat {
        ceil(NSAttributedString(string: text, attributes: [.font: ScopeChip.font]).size().width) + 34
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7)
        Palette.accent.withAlphaComponent(0.14).setFill()
        shape.fill()
        if let img = SaveSheet.symbol("folder", color: Palette.accent) {
            let s = img.size
            img.draw(in: NSRect(x: 8, y: ((bounds.height - s.height) / 2).rounded(), width: s.width, height: s.height))
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingHead
        let f = ScopeChip.font
        NSAttributedString(string: text, attributes: [.font: f, .foregroundColor: Palette.accent, .paragraphStyle: style])
            .draw(with: NSRect(x: 26, y: ((bounds.height - (f.ascender - f.descender)) / 2).rounded(),
                               width: bounds.width - 32, height: 16),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

/// Folder listings for typed paths, read off the main thread and kept while
/// the picker is open (each keystroke in the same folder just filters).
final class PathLister {
    struct Item {
        let url: URL
        let isDir: Bool
        let key: [UInt8]
    }

    private var cache: [String: [Item]] = [:]
    private var pending = Set<String>()
    private let queue = DispatchQueue(label: "com.davidkim.munja.paths", qos: .userInitiated)
    static let noteExtensions: Set<String> = ["md", "markdown", "txt"]

    func reset() { cache = [:] }

    /// Folders and notes in `dir`, or nil while they're being read (`ready`
    /// runs on the main thread when they are).
    func items(in dir: String, hidden: Bool, ready: @escaping () -> Void) -> [Item]? {
        let k = (hidden ? "." : "") + dir
        if let c = cache[k] { return c }
        if pending.insert(k).inserted {
            queue.async { [weak self] in
                let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey]
                let urls = (try? FileManager.default.contentsOfDirectory(
                    at: URL(fileURLWithPath: dir, isDirectory: true), includingPropertiesForKeys: keys,
                    options: hidden ? [] : [.skipsHiddenFiles])) ?? []
                var items: [Item] = []
                for u in urls {
                    let v = try? u.resourceValues(forKeys: Set(keys))
                    let isDir = v?.isDirectory == true && v?.isPackage != true
                    guard isDir || PathLister.noteExtensions.contains(u.pathExtension.lowercased()) else { continue }
                    items.append(Item(url: u.standardizedFileURL, isDir: isDir, key: Fuzzy.key(u.lastPathComponent)))
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pending.remove(k)
                    self.cache[k] = items
                    ready()
                }
            }
        }
        return nil
    }
}
