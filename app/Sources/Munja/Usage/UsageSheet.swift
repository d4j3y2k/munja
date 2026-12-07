import AppKit
import Carbon.HIToolbox

/// ⌘U: where the Claude, Codex and Antigravity subscriptions stand, over the
/// panel like ⌘P and ⌘J. One column per provider (stacked when the panel is
/// narrow): each window as percent left, a bar, and when it resets.
///
/// It shows what it read last time at once and asks the clients again off the
/// main thread; each column changes as its answer comes. ⌘R asks again, esc or
/// ⌘U goes back to the draft. Nothing is read while it's closed.
final class UsageSheet: NSView {
    /// Replaced only while closed (tests and previews use made-up readings).
    var model: UsageModel { didSet { oldValue.onChange = nil; hook() } }
    var format = UsageTimeFormat()
    var onCancel: (() -> Void)?
    /// The panel height at which everything shows without scrolling, as it changes.
    var onWantsHeight: ((CGFloat) -> Void)?

    /// Over the dimmed draft, the panel's top edge and its footer still move it.
    private let grabTop = DragHandle(), grabFooter = DragHandle()
    private let card = SheetCard()
    private let scroll = NSScrollView()
    private let board = UsageBoard()
    private(set) var isOpen = false
    private(set) var columns: [UsageBoard.Column] = []
    /// The most asked for since it opened: the panel is only asked to grow, and
    /// only when more is needed (not again each minute, after you resized it).
    private var askedHeight: CGFloat = 0

    /// The tallest the panel is asked to grow for it; past that the rows tighten, then scroll.
    static let maxWantedHeight: CGFloat = 640

    init(model: UsageModel = .live()) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        isHidden = true
        addSubview(grabTop)
        addSubview(grabFooter)
        addSubview(card)
        scroll.documentView = board
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.verticalScrollElasticity = .none
        // In the panel (a full-size content view) the scroll view would leave room for a
        // title bar: about 20 pt over the first row, and the last row cut off.
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets()
        // Rows that scroll stay inside the card's corners.
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = SheetCard.radius
        scroll.layer?.masksToBounds = true
        card.addSubview(scroll)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Usage limits")
        hook()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func hook() { model.onChange = { [weak self] in self?.reload() } }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// A click outside the card goes back to the draft.
    override func mouseDown(with event: NSEvent) { cancel() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override func draw(_ dirtyRect: NSRect) {
        // Dim the draft behind the card.
        Palette.background.withAlphaComponent(0.55).setFill()
        bounds.fill()
    }

    /// Colors for the current look (they resolve as it draws).
    func lookChanged() {
        card.updateShadow()
        for v in [self, card, board] { v.needsDisplay = true }
    }

    // MARK: Opening and closing

    func open() {
        guard !isOpen else { return }
        isOpen = true
        isHidden = false
        askedHeight = 0
        model.open()        // shows what it has, and asks each client again
        reload()
        scroll.contentView.scroll(to: .zero)
        card.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.1
            card.animator().alphaValue = 1
        }
        refocus()
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        model.close()       // reads still out are stopped; what was read stays in memory
        isHidden = true
    }

    func cancel() {
        close()
        onCancel?()
    }

    func refocus() { window?.makeFirstResponder(self) }

    /// ⌘R. False when every provider is already being asked.
    @discardableResult
    func refresh() -> Bool {
        guard isOpen, model.canRefresh else { return false }
        model.refreshAll()
        return true
    }

    // MARK: Keys: esc goes back, the arrows scroll, nothing reaches the draft

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        let page = max(40, scroll.contentSize.height - 40)
        switch Int(event.keyCode) {
        case kVK_Escape: cancel()
        case kVK_DownArrow: scrollBy(40)
        case kVK_UpArrow: scrollBy(-40)
        case kVK_PageDown, kVK_Space: scrollBy(page)
        case kVK_PageUp: scrollBy(-page)
        case kVK_Home: scrollBy(-.greatestFiniteMagnitude)
        case kVK_End: scrollBy(.greatestFiniteMagnitude)
        default: break
        }
    }

    override func cancelOperation(_ sender: Any?) { cancel() }

    private func scrollBy(_ dy: CGFloat) {
        let clip = scroll.contentView
        let y = max(0, min(board.frame.height - clip.bounds.height, clip.bounds.minY + dy))
        clip.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    // MARK: Content

    /// The model changed (an answer came, a minute passed): the columns say so.
    private func reload() {
        guard isOpen else { return }
        let now = model.now
        columns = model.providers.map {
            UsageBoard.Column(provider: $0, state: model.state($0), status: model.status($0), now: now, format: format)
        }
        board.columns = columns
        setAccessibilityValue(spoken(now: now))
        layoutCard()
        let want = wantedHeight
        if want > askedHeight {
            askedHeight = want
            onWantsHeight?(want)
        }
    }

    private func spoken(now: Date) -> String {
        model.providers.map { provider -> String in
            let state = model.state(provider)
            if let reading = state.reading {
                return reading.windows.map { UsageText.spoken($0, provider: provider, now: now, format: format) }.joined(separator: ". ")
            }
            if case .unavailable(let failure, _) = model.status(provider) { return "\(provider.displayName), \(UsageText.reason(failure))" }
            return "\(provider.displayName), checking"
        }.joined(separator: ". ")
    }

    // MARK: Layout

    override func resizeSubviews(withOldSize oldSize: NSSize) { if isOpen { layoutCard() } }

    private var cardWidth: CGFloat { max(220, min(bounds.width - 16, 760)) }

    /// The panel height that shows every row at its roomy spacing, with the footer under it.
    var wantedHeight: CGFloat {
        let h = UsageBoard.height(columns, width: cardWidth, compact: false)
        return min(UsageSheet.maxWantedHeight, h + 16 + PanelRootView.footerHeight)
    }

    private func layoutCard() {
        let b = bounds
        let w = cardWidth
        // A short panel that couldn't grow: the card covers the footer too.
        let footer = b.height > 200 ? PanelRootView.footerHeight : 0
        let maxH = max(60, b.height - 16 - footer)
        var compact = false
        var h = UsageBoard.height(columns, width: w, compact: false)
        if h > maxH {
            compact = true
            h = UsageBoard.height(columns, width: w, compact: true)
        }
        card.frame = NSRect(x: ((b.width - w) / 2).rounded(), y: 8, width: w, height: min(h, maxH))
        grabTop.frame = NSRect(x: 0, y: 0, width: b.width, height: card.frame.minY)
        grabFooter.frame = NSRect(x: 0, y: b.height - footer, width: b.width, height: footer)
        grabFooter.isHidden = footer == 0
        scroll.frame = card.bounds
        board.compact = compact
        board.setFrameSize(NSSize(width: w, height: max(h, card.frame.height)))
        board.needsDisplay = true
        card.needsDisplay = true
    }

    /// For the control socket (tests): what each column says, nothing identifying.
    var debugState: [String: Any] {
        ["open": isOpen, "focused": window?.firstResponder === self, "compact": board.compact,
         "card": NSStringFromRect(card.frame), "wantedHeight": wantedHeight,
         "readMs": Dictionary(uniqueKeysWithValues: model.lastReadMs.map { ($0.key.rawValue, $0.value.rounded()) }),
         "columns": columns.map { c -> [String: Any] in
            var rows: [String] = []
            for s in c.sections {
                for r in s.rows {
                    var line = s.header.map { $0 + " / " } ?? ""
                    line += r.title
                    if !r.scope.isEmpty { line += " · " + r.scope }
                    line += " | " + (r.expired ? "was " : "") + "\(r.percentLeft)% left | " + r.reset
                    if let c = r.countdown { line += " | " + c }
                    rows.append(line)
                }
            }
            let note: String = c.note.map { $0.title + " | " + $0.detail } ?? ""
            return ["name": c.name, "status": c.status, "note": note, "pending": c.pending, "rows": rows]
         }]
    }
}

/// The columns, drawn by hand in the picker's type: quiet labels, one number
/// per row, a thin bar. The accent appears only on a window that's nearly used up.
final class UsageBoard: NSView {
    struct Row {
        var title: String
        /// What the window is for when it isn't everything ("Sonnet"), after the title, quieter.
        var scope = ""
        var percentLeft: Int
        /// Its reset has passed and nothing newer was read.
        var expired = false
        /// "resets Tue, Dec 8 at 10:00 PM", or what there is to say instead (no reset time, reset passed).
        var reset: String
        /// The date alone, for a column too narrow for "resets" and the countdown beside it.
        var resetDate: String?
        var countdown: String?
        /// Less than a day to the reset: in a narrower column still, the countdown is what stays.
        var soon = false
        var low: Bool { !expired && percentLeft <= UsageText.lowPercent }
    }

    struct Section {
        /// A group of windows ("Gemini Models"); nil for the provider's own.
        var header: String?
        var rows: [Row]
    }

    struct Column {
        var name: String
        var status: String
        var sections: [Section] = []
        /// In place of rows: a problem in a couple of words, and what it means or what to do.
        var note: (title: String, detail: String)?
        /// Checking, with nothing read yet: two faint rows hold the place, so the
        /// panel grows once and not again at each answer.
        var pending = false
    }

    var columns: [Column] = [] { didSet { needsDisplay = true } }
    var compact = false { didSet { if compact != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {}     // a click on the card doesn't go back

    // MARK: Measures

    struct Measures {
        var padX: CGFloat = 14
        var padY: CGFloat = 13
        var afterHeader: CGFloat
        var barGap: CGFloat
        var rowGap: CGFloat
        var groupGap: CGFloat
        static let roomy = Measures(afterHeader: 13, barGap: 5, rowGap: 12, groupGap: 4)
        static let tight = Measures(afterHeader: 8, barGap: 3, rowGap: 7, groupGap: 1)
        static let nameLine: CGFloat = 18, statusLine: CGFloat = 15
        static let line: CGFloat = 16, bar: CGFloat = 3, small: CGFloat = 14, group: CGFloat = 16
        var row: CGFloat { Measures.line + barGap + Measures.bar + barGap + Measures.small }
    }

    static let nameFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    static let statusFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    static let labelFont = NSFont.systemFont(ofSize: 12.5)
    static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
    static let smallFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    static let groupFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
    static let noteFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)

    /// Narrower than this each, the columns stack.
    static let minColumn: CGFloat = 190

    static func sideBySide(_ count: Int, width: CGFloat) -> Bool { count > 0 && width >= CGFloat(count) * minColumn }

    /// The height the columns need at `width`.
    static func height(_ columns: [Column], width: CGFloat, compact: Bool) -> CGFloat {
        guard !columns.isEmpty else { return 60 }
        let m = compact ? Measures.tight : Measures.roomy
        let side = sideBySide(columns.count, width: width)
        let cw = side ? (width / CGFloat(columns.count)).rounded(.down) : width
        let heights = columns.map { place($0, x: 0, y: 0, width: cw, m: m, draw: false) }
        return ceil(side ? (heights.max() ?? 0) : heights.reduce(0, +))
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard !columns.isEmpty else { return }
        let m = compact ? Measures.tight : Measures.roomy
        let px = 1 / (window?.backingScaleFactor ?? 2)
        let side = UsageBoard.sideBySide(columns.count, width: bounds.width)
        let cw = side ? (bounds.width / CGFloat(columns.count)).rounded(.down) : bounds.width
        // Every row says its reset the same way: with "resets" only if all of them have room.
        let full = UsageBoard.fitsFullResets(columns, width: cw - m.padX * 2)
        if side {
            for (i, c) in columns.enumerated() {
                let x = CGFloat(i) * cw
                UsageBoard.place(c, x: x, y: 0, width: cw, m: m, draw: true, full: full)
                if i > 0 {
                    Palette.raisedEdge.setFill()
                    NSRect(x: x, y: 12, width: px, height: bounds.height - 24).fill()
                }
            }
        } else {
            var y: CGFloat = 0
            for (i, c) in columns.enumerated() {
                if i > 0 {
                    Palette.raisedEdge.setFill()
                    NSRect(x: 12, y: y, width: bounds.width - 24, height: px).fill()
                }
                y += UsageBoard.place(c, x: 0, y: y, width: cw, m: m, draw: true, full: full)
            }
        }
    }

    private static func text(_ s: NSAttributedString, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        guard width > 0 else { return }
        s.draw(with: NSRect(x: x, y: y, width: width, height: height), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private static let truncTail: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        return p
    }()

    private static func string(_ s: String, _ font: NSFont, _ color: NSColor, kern: CGFloat = 0) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: truncTail, .kern: kern])
    }

    /// One provider's column with its top-left at (x, y); returns its height.
    /// Measuring and drawing are this one pass, so they can't disagree.
    @discardableResult
    private static func place(_ c: Column, x x0: CGFloat, y y0: CGFloat, width: CGFloat, m: Measures, draw: Bool,
                              full: Bool = false) -> CGFloat {
        let x = x0 + m.padX, w = max(40, width - m.padX * 2)
        var y = y0 + m.padY
        if draw {
            text(string(c.name, nameFont, Palette.text), x: x, y: y, width: w, height: Measures.nameLine)
            text(string(c.status, statusFont, Palette.mute), x: x, y: y + Measures.nameLine, width: w, height: Measures.statusLine)
        }
        y += Measures.nameLine + Measures.statusLine + m.afterHeader

        if let note = c.note {
            // A problem, said plainly where the rows would be.
            let detail = NSAttributedString(string: note.detail, attributes: [.font: statusFont, .foregroundColor: Palette.mute])
            let dh = note.detail.isEmpty ? 0
                : ceil(detail.boundingRect(with: NSSize(width: w, height: 60), options: [.usesLineFragmentOrigin]).height)
            if draw {
                text(string(note.title, noteFont, Palette.text), x: x, y: y, width: w, height: Measures.line)
                if dh > 0 { detail.draw(with: NSRect(x: x, y: y + Measures.line + 3, width: w, height: dh), options: [.usesLineFragmentOrigin]) }
            }
            y += Measures.line + (dh > 0 ? 3 + dh : 0) + m.rowGap
        }

        if c.pending {
            for i in 0..<2 {
                if draw { ghost(x: x, y: y, width: w, m: m, short: i == 1) }
                y += m.row + m.rowGap
            }
        }

        for (si, section) in c.sections.enumerated() {
            if let header = section.header {
                if si > 0 { y += m.groupGap }
                if draw {
                    text(string(header.uppercased(), groupFont, Palette.dim, kern: 0.6), x: x, y: y, width: w, height: 14)
                }
                y += Measures.group + m.groupGap
            }
            for row in section.rows {
                if draw { paint(row, x: x, y: y, width: w, m: m, full: full) }
                y += m.row + m.rowGap
            }
        }
        return y - m.rowGap + m.padY - y0
    }

    /// A row not read yet: where its label, bar and reset will be.
    private static func ghost(x: CGFloat, y: CGFloat, width w: CGFloat, m: Measures, short: Bool) {
        Palette.text.withAlphaComponent(0.07).setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: y + 4, width: short ? 64 : 78, height: 8), xRadius: 4, yRadius: 4).fill()
        let by = y + Measures.line + m.barGap
        NSBezierPath(roundedRect: NSRect(x: x, y: by, width: w, height: Measures.bar), xRadius: 1.5, yRadius: 1.5).fill()
        NSBezierPath(roundedRect: NSRect(x: x, y: by + Measures.bar + m.barGap + 3, width: min(w, short ? 150 : 132), height: 7),
                     xRadius: 3.5, yRadius: 3.5).fill()
    }

    /// The least space between a reset and its countdown.
    private static let resetGap: CGFloat = 8

    /// Is there room on every row for "resets Tue, Dec 8 at 10:00 PM" with "in 2 d 3 h" beside it?
    static func fitsFullResets(_ columns: [Column], width w: CGFloat) -> Bool {
        for c in columns {
            for row in c.sections.flatMap(\.rows) {
                guard let countdown = row.countdown else { continue }
                let need = string(row.reset, smallFont, .black).size().width + resetGap + string(countdown, smallFont, .black).size().width
                if ceil(need) > w { return false }
            }
        }
        return true
    }

    private static func paint(_ row: Row, x: CGFloat, y y0: CGFloat, width w: CGFloat, m: Measures, full: Bool) {
        var y = y0
        // "84% left" at the right, the number in the weight that carries the row.
        let number = NSMutableAttributedString()
        if row.expired {
            number.append(string("was \(row.percentLeft)% left", smallFont, Palette.mute))
        } else {
            number.append(string("\(row.percentLeft)%", numberFont, row.low ? Palette.accent : Palette.text))
            number.append(string(" left", smallFont, Palette.mute))
        }
        let nw = ceil(number.size().width)
        text(number, x: x + w - nw, y: y, width: nw, height: Measures.line)
        let label = NSMutableAttributedString(attributedString: string(row.title, labelFont, row.expired ? Palette.mute : Palette.text))
        if !row.scope.isEmpty { label.append(string(" · " + row.scope, labelFont, Palette.mute)) }
        text(label, x: x, y: y, width: w - nw - 10, height: Measures.line)
        y += Measures.line + m.barGap

        // The bar is what's left. Quiet grey, until little is.
        let track = NSRect(x: x, y: y, width: w, height: Measures.bar)
        let r = Measures.bar / 2
        (row.low ? Palette.accent.withAlphaComponent(0.22) : Palette.text.withAlphaComponent(0.09)).setFill()
        NSBezierPath(roundedRect: track, xRadius: r, yRadius: r).fill()
        let fill = (w * CGFloat(row.percentLeft) / 100).rounded()
        if fill > 0 {
            (row.expired ? Palette.dim : (row.low ? Palette.accent : Palette.mute)).setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: y, width: max(fill, Measures.bar), height: Measures.bar), xRadius: r, yRadius: r).fill()
        }
        y += Measures.bar + m.barGap

        // When it resets, and how long that is from now. In a column too narrow
        // for "resets" as well, the date and the countdown say it between them;
        // narrower still, the countdown stays when the reset is close, the date
        // when it's days off.
        guard let c = row.countdown else {
            text(string(row.reset, smallFont, Palette.mute), x: x, y: y, width: w, height: Measures.small)
            return
        }
        let countdown = string(c, smallFont, Palette.dim)
        let cw = ceil(countdown.size().width)
        let when = string(full ? row.reset : (row.resetDate ?? row.reset), smallFont, Palette.mute)
        let ww = ceil(when.size().width)
        if ww + resetGap + cw <= w {
            text(when, x: x, y: y, width: ww, height: Measures.small)
            text(countdown, x: x + w - cw, y: y, width: cw, height: Measures.small)
        } else if row.soon {
            text(string("resets " + c, smallFont, Palette.mute), x: x, y: y, width: w, height: Measures.small)
        } else {
            let whole = string(row.reset, smallFont, Palette.mute)
            let fits = ceil(whole.size().width) <= w
            text(fits ? whole : string(row.resetDate ?? row.reset, smallFont, Palette.mute), x: x, y: y, width: w, height: Measures.small)
        }
    }
}

extension UsageBoard.Column {
    /// What one provider's column says, from its state.
    init(provider: UsageProvider, state: UsageModel.ProviderState, status: UsageModel.Status, now: Date, format: UsageTimeFormat) {
        name = provider.displayName
        self.status = UsageText.status(status, retryAfter: state.retryAfter, now: now, format: format)
        guard let reading = state.reading else {
            if case .unavailable(let failure, _) = status {
                let words = UsageText.reason(failure)
                note = (title: words.prefix(1).uppercased() + words.dropFirst(), detail: UsageText.hint(failure, provider: provider))
            } else {
                pending = true
            }
            return
        }
        func row(_ w: UsageWindow, title: String, scope: String = "") -> UsageBoard.Row {
            UsageBoard.Row(title: title, scope: scope, percentLeft: w.percentLeft, expired: w.isExpired(at: now),
                           reset: UsageText.reset(w, now: now, format: format),
                           resetDate: w.isExpired(at: now) ? nil : w.resetsAt.map { format.reset($0, now: now) },
                           countdown: UsageText.countdown(w, now: now, format: format),
                           soon: w.resetsAt.map { $0.timeIntervalSince(now) < 86_400 } ?? false)
        }
        let parts = reading.windows.map { (window: $0, parts: UsageText.parts($0)) }
        var counts: [String: Int] = [:]
        for p in parts { if let s = p.parts.scope { counts[s, default: 0] += 1 } }
        guard counts.values.contains(where: { $0 > 1 }) else {
            // "Weekly limit · Sonnet": one row each, as the provider ordered them.
            sections = [UsageBoard.Section(header: nil, rows: parts.map { row($0.window, title: $0.parts.title, scope: $0.parts.scope ?? "") })]
            return
        }
        // Several windows per group (Antigravity's model groups): the group's
        // name once, its windows under it, the shorter one first.
        let own = parts.filter { $0.parts.scope == nil }
        if !own.isEmpty { sections.append(UsageBoard.Section(header: nil, rows: own.map { row($0.window, title: $0.parts.title) })) }
        var seen = Set<String>()
        for p in parts {
            guard let scope = p.parts.scope, seen.insert(scope).inserted else { continue }
            let members = parts.filter { $0.parts.scope == scope }
                .sorted { ($0.window.durationMinutes ?? .max) < ($1.window.durationMinutes ?? .max) }
            sections.append(UsageBoard.Section(header: scope, rows: members.map { row($0.window, title: $0.parts.title) }))
        }
    }
}
