import AppKit
import QuartzCore

/// What the save sheet hands back.
struct SaveRequest {
    let name: String
    let folder: FolderChoice
    let tags: [String]
}

/// ⌘S: a card over the top of the panel, no system dialog. Three fields:
/// the name (from the first line), the folder (fuzzy search over Munja's
/// folders, recent places and projects, or a typed ~/path) and Finder tags.
/// ↵ saves from any field, ⇥ and ⇧⇥ move between fields (⇥ takes the
/// highlighted suggestion), ↑↓ move through suggestions, esc backs out.
final class SaveSheet: NSView, NSTextFieldDelegate {
    enum Field { case name, folder, tags }

    var onCommit: ((SaveRequest) -> Void)?
    var onCancel: (() -> Void)?
    var recentFolders: () -> [String] = { [] }
    var recentTags: () -> [String] = { [] }
    /// Notes Munja knows outside the Munja folder (their tags are offered too).
    var knownNotes: () -> [String] = { [] }
    let index = FolderIndex()

    private let card = SheetCard()
    private let nameField = SheetField()
    private let folderField = SheetField()
    private let tagsField = SheetField()
    private let suffix = NSTextField(labelWithString: ".md")
    private let folderIcon = NSImageView()
    private let tagIcon = NSImageView()
    private let list = SuggestionList()
    private let listScroll = NSScrollView()

    private(set) var isOpen = false
    private(set) var active: Field = .name
    /// Renaming, moving or retagging the note the draft already is.
    private(set) var editingNote = false
    private(set) var folder = FolderChoice(url: NoteLibrary.root, kind: .library)
    /// What's typed in the folder field, until a suggestion is taken.
    private var folderQuery: String?
    private var folderResults: [FolderChoice] = []
    private var tagResults: [String] = []
    /// The note being renamed: its own name is not a clash.
    private var except: URL?

    static let rowName: CGFloat = 40, rowField: CGFloat = 30

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
        addSubview(card)

        nameField.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        folderField.font = NSFont.systemFont(ofSize: 13)
        tagsField.font = NSFont.systemFont(ofSize: 13)
        for (f, ph) in [(nameField, "Name"), (folderField, "Folder: type to search, or a ~/path"),
                        (tagsField, "Tags, with spaces between (\"Two words\" in quotes)")] {
            f.delegate = self
            f.placeholderAttributedString = NSAttributedString(string: ph, attributes: [
                .font: f.font!, .foregroundColor: Palette.dim])
            // A click into another field (⇥ goes through focus(), which already did this).
            f.onFocus = { [weak self, weak f] in
                guard let self, let f, self.isOpen else { return }
                let which = self.field(of: f)
                if which != self.active { self.focused(which) }
            }
            card.addSubview(f)
        }
        suffix.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        suffix.textColor = Palette.dim
        suffix.alignment = .right
        suffix.lineBreakMode = .byTruncatingHead
        card.addSubview(suffix)
        for iv in [folderIcon, tagIcon] {
            iv.imageScaling = .scaleNone
            card.addSubview(iv)
        }
        tagIcon.image = SaveSheet.symbol("tag", color: Palette.mute)

        listScroll.documentView = list
        listScroll.drawsBackground = false
        listScroll.contentView.drawsBackground = false
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.scrollerStyle = .overlay
        listScroll.borderType = .noBorder
        listScroll.verticalScrollElasticity = .none
        card.addSubview(listScroll)
        list.onClick = { [weak self] i in self?.clicked(row: i) }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// A click outside the card backs out.
    override func mouseDown(with event: NSEvent) { cancel() }

    override func draw(_ dirtyRect: NSRect) {
        // Dim the draft behind the card.
        Palette.background.withAlphaComponent(0.55).setFill()
        bounds.fill()
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    // MARK: Opening and closing

    func open(name: String, folder: FolderChoice, tags: [String], except: URL?) {
        isOpen = true
        editingNote = except != nil
        self.except = except
        self.folder = folder
        folderQuery = nil
        folderResults = []
        tagResults = []
        nameField.stringValue = name
        folderField.stringValue = folder.display
        tagsField.stringValue = tags.isEmpty ? "" : TagSyntax.format(tags) + " "
        updateFolderIcon()
        updateClash()
        active = .name
        list.rows = []
        isHidden = false
        layoutCard()
        card.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.1
            card.animator().alphaValue = 1
        }
        focus(.name)
        // Folders and tags from disk arrive in a moment; recent places show at once.
        index.refresh(recents: recentFolders(), notes: knownNotes()) { [weak self] in
            guard let self, self.isOpen else { return }
            if self.active == .folder { self.refreshFolderResults(keepSelection: true) }
            if self.active == .tags { self.refreshTagResults() }
        }
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        isHidden = true
        list.rows = []
    }

    /// Colors and symbols for the current look.
    func lookChanged() {
        tagIcon.image = SaveSheet.symbol("tag", color: Palette.mute)
        updateFolderIcon()
        suffix.textColor = suffix.stringValue == ".md" ? Palette.dim : Palette.accent
        for f in [nameField, folderField, tagsField] { f.textColor = Palette.text; f.needsDisplay = true }
        card.updateShadow()
        for v in [self, card, list] as [NSView] { v.needsDisplay = true }
    }

    /// Put the keyboard back in the sheet (after Munja is summoned again).
    func refocus() { focus(active) }

    func cancel() {
        close()
        onCancel?()
    }

    func commit() {
        guard isOpen else { return }
        // Take what's highlighted for a search still being typed.
        if active == .folder, folderQuery != nil, list.rows.indices.contains(list.highlighted) {
            folder = folderResults[list.highlighted]
        }
        if active == .tags, !currentTagToken.isEmpty, list.rows.indices.contains(list.highlighted) {
            takeTag(tagResults[list.highlighted])
        }
        var name = NoteLibrary.sanitize(nameField.stringValue)
        if name.lowercased().hasSuffix(".md") { name = String(name.dropLast(3)).trimmingCharacters(in: .whitespaces) }
        if name.isEmpty { name = "Untitled" }
        let req = SaveRequest(name: name, folder: folder, tags: parsedTags)
        close()
        onCommit?(req)
    }

    // MARK: Fields

    private func field(of o: Any?) -> Field {
        if (o as AnyObject?) === folderField { return .folder }
        if (o as AnyObject?) === tagsField { return .tags }
        return .name
    }

    private func control(_ f: Field) -> SheetField {
        switch f { case .name: return nameField; case .folder: return folderField; case .tags: return tagsField }
    }

    private func focus(_ f: Field) {
        window?.makeFirstResponder(control(f))
        focused(f)
    }

    /// A field took the keyboard (by ⇥ or a click).
    private func focused(_ f: Field) {
        active = f
        guard let editor = control(f).currentEditor() as? NSTextView else { return }
        switch f {
        case .name, .folder:
            editor.selectAll(nil)
        case .tags:
            let n = (editor.string as NSString).length
            editor.setSelectedRange(NSRange(location: n, length: 0))
        }
        switch f {
        case .name: list.rows = []; layoutCard()
        case .folder: refreshFolderResults(keepSelection: true)
        case .tags: refreshTagResults()
        }
    }

    private func move(_ step: Int) {
        let order: [Field] = [.name, .folder, .tags]
        let i = order.firstIndex(of: active) ?? 0
        focus(order[(i + step + order.count) % order.count])
    }

    func controlTextDidChange(_ n: Notification) {
        switch field(of: n.object) {
        case .name:
            updateClash()
        case .folder:
            folderQuery = folderField.stringValue
            refreshFolderResults(keepSelection: false)
        case .tags:
            refreshTagResults()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)):
            commit()
        case #selector(NSResponder.cancelOperation(_:)):
            // First esc drops a folder search being typed; the next backs out.
            if active == .folder, folderQuery != nil {
                folderQuery = nil
                folderField.stringValue = folder.display
                focused(.folder)
            } else {
                cancel()
            }
        case #selector(NSResponder.insertTab(_:)):
            if active == .folder, let q = folderQuery, q.hasPrefix("~") || q.hasPrefix("/"),
               list.rows.indices.contains(list.highlighted), !folderResults[list.highlighted].isNew {
                // A typed path completes like a shell: into the folder, keep typing.
                let done = NoteLibrary.tildePath(folderResults[list.highlighted].url.path) + "/"
                if done != q {
                    setFolderText(done)
                    return true
                }
            }
            if active == .tags, !currentTagToken.isEmpty, list.rows.indices.contains(list.highlighted) {
                takeTag(tagResults[list.highlighted])   // stay: there may be more tags to type
                return true
            }
            takeHighlighted()
            move(1)
        case #selector(NSResponder.insertBacktab(_:)):
            move(-1)
        case #selector(NSResponder.moveDown(_:)):
            guard !list.rows.isEmpty else { return false }
            highlight(list.highlighted + 1)
        case #selector(NSResponder.moveUp(_:)):
            guard !list.rows.isEmpty else { return false }
            highlight(list.highlighted - 1)
        default:
            return false
        }
        return true
    }

    private func setFolderText(_ s: String) {
        folderField.stringValue = s
        folderQuery = s
        if let ed = folderField.currentEditor() {
            ed.selectedRange = NSRange(location: (s as NSString).length, length: 0)
        }
        refreshFolderResults(keepSelection: false)
    }

    // MARK: Folder

    private func refreshFolderResults(keepSelection: Bool) {
        let t0 = CACurrentMediaTime()
        folderResults = index.search(folderQuery ?? "", recents: recentFolders())
        DebugLog.add(String(format: "folder search %@ over %d folders: %.2f ms",
                            folderQuery ?? "(empty)", index.entries.count, (CACurrentMediaTime() - t0) * 1000))
        list.rows = folderResults.map { c in
            SuggestionList.Row(symbol: c.isNew ? "folder.badge.plus" : (c.kind == .recent ? "clock" : "folder"),
                               title: c.isNew ? "New folder “\(c.title)”" : c.title,
                               detail: c.isNew ? "in \(c.parentDisplay)" : c.parentDisplay,
                               accent: c.isNew)
        }
        var h = 0
        if folderQuery == nil, keepSelection, let i = folderResults.firstIndex(of: folder) { h = i }
        list.highlighted = h
        if folderQuery != nil, let first = folderResults.first { preview(first) }
        layoutCard()
        list.scrollRow(h)
    }

    /// While typing a folder search, the icon and clash hint follow the top suggestion.
    private func preview(_ c: FolderChoice) {
        let saved = folder
        folder = c
        updateFolderIcon()
        updateClash()
        folder = saved
    }

    private func takeFolder(_ c: FolderChoice) {
        folder = c
        folderQuery = nil
        folderField.stringValue = c.display
        updateFolderIcon()
        updateClash()
    }

    private func updateFolderIcon() {
        folderIcon.image = folder.isNew ? SaveSheet.symbol("folder.badge.plus", color: Palette.accent)
                                        : SaveSheet.symbol("folder", color: Palette.mute)
    }

    /// The file name the note will get: `name.md`, or `name 2.md` if taken.
    private func updateClash() {
        let raw = NoteLibrary.sanitize(nameField.stringValue)
        let name = raw.isEmpty ? "Untitled" : raw
        let target = folder.isNew ? nil : NoteLibrary.availableURL(name: name, in: folder.url, except: except)
        if let target, target.lastPathComponent != "\(name).md" {
            suffix.stringValue = "taken: saves as “\(target.deletingPathExtension().lastPathComponent)”"
            suffix.textColor = Palette.accent
        } else {
            suffix.stringValue = ".md"
            suffix.textColor = Palette.dim
        }
        layoutCard()
    }

    // MARK: Tags

    /// Spaces between tags; a tag with a space in it is in quotes (TagSyntax).
    private var parsedTags: [String] { TagSyntax.parse(tagsField.stringValue) }

    /// The tag being typed at the end of the tags field (from an open quote, spaces and all).
    private var currentTagToken: String { TagSyntax.trailingToken(tagsField.stringValue).text }

    private func refreshTagResults() {
        let s = tagsField.stringValue
        let (token, start) = TagSyntax.trailingToken(s)
        let given = TagSyntax.parse(String(s[..<start]))
        tagResults = index.searchTags(token, recents: recentTags(), excluding: given)
        list.rows = tagResults.map { SuggestionList.Row(symbol: "tag", title: $0, detail: "", accent: false) }
        list.highlighted = 0
        layoutCard()
        list.scrollRow(0)
    }

    /// The tag replaces the one being typed (quoted if it has a space), then a space.
    private func takeTag(_ t: String) {
        let full = tagsField.stringValue
        var s = String(full[..<TagSyntax.trailingToken(full).start])
        if let last = s.last, !TagSyntax.isSeparator(last) { s += " " }
        s += TagSyntax.written(t) + " "
        tagsField.stringValue = s
        if let ed = tagsField.currentEditor() { ed.selectedRange = NSRange(location: (s as NSString).length, length: 0) }
        refreshTagResults()
    }

    // MARK: Suggestions

    private func highlight(_ i: Int) {
        guard !list.rows.isEmpty else { return }
        list.highlighted = max(0, min(list.rows.count - 1, i))
        list.scrollRow(list.highlighted)
        if active == .folder, folderQuery != nil { preview(folderResults[list.highlighted]) }
        else if active == .folder { takeFolder(folderResults[list.highlighted]); focused(.folder) }
    }

    /// ⇥: the highlighted suggestion becomes the folder (or the tag being typed).
    private func takeHighlighted() {
        guard list.rows.indices.contains(list.highlighted) else { return }
        switch active {
        case .folder: if folderQuery != nil { takeFolder(folderResults[list.highlighted]) }
        case .tags: if !currentTagToken.isEmpty { takeTag(tagResults[list.highlighted]) }
        case .name: break
        }
    }

    private func clicked(row i: Int) {
        guard list.rows.indices.contains(i) else { return }
        switch active {
        case .folder:
            takeFolder(folderResults[i])
            focus(.tags)
        case .tags:
            list.highlighted = i
            takeTag(tagResults[i])
            focus(.tags)
        case .name: break
        }
    }

    // MARK: Layout

    override func resizeSubviews(withOldSize oldSize: NSSize) { if isOpen { layoutCard() } }

    private func layoutCard() {
        let b = bounds
        let w = max(220, b.width - 16)
        let footer = b.height > 260 ? PanelRootView.footerHeight : 0
        let maxH = b.height - 16 - footer
        let fieldsH = SaveSheet.rowName + 1 + 2 * SaveSheet.rowField + 4
        let rows = CGFloat(list.rows.count)
        let room = max(0, maxH - fieldsH - 9)
        let fit = max(1, (room / list.rowHeight).rounded(.down))      // whole rows only
        let listH = rows == 0 ? 0 : min(rows, fit) * list.rowHeight
        let h = fieldsH + (listH > 0 ? listH + 9 : 0)
        card.frame = NSRect(x: ((b.width - w) / 2).rounded(), y: 8, width: w, height: h)

        let px: CGFloat = 14, iconX: CGFloat = 14, textX: CGFloat = 38
        let suffixW = min(ceil(suffix.attributedStringValue.size().width) + 4, w * 0.5)
        suffix.frame = NSRect(x: w - px - suffixW, y: 13, width: suffixW, height: 16)
        nameField.frame = NSRect(x: px - 2, y: 10, width: w - 2 * px - suffixW - 6, height: 21)
        card.dividers = [SaveSheet.rowName]
        let r1 = SaveSheet.rowName + 1, r2 = r1 + SaveSheet.rowField
        folderIcon.frame = NSRect(x: iconX, y: r1 + 6, width: 18, height: 18)
        folderField.frame = NSRect(x: textX, y: r1 + 6, width: w - textX - px, height: 18)
        tagIcon.frame = NSRect(x: iconX, y: r2 + 6, width: 18, height: 18)
        tagsField.frame = NSRect(x: textX, y: r2 + 6, width: w - textX - px, height: 18)
        if listH > 0 {
            card.dividers.append(fieldsH + 2)
            listScroll.isHidden = false
            listScroll.frame = NSRect(x: 0, y: fieldsH + 6, width: w, height: listH)
            list.fit(in: listScroll)
        } else {
            listScroll.isHidden = true
        }
        card.needsDisplay = true
    }

    /// For the control socket (tests).
    var debugState: [String: Any] {
        let fr = window?.firstResponder
        let focusedField: String = [(nameField, "name"), (folderField, "folder"), (tagsField, "tags")]
            .first { (f, _) in (fr as? NSTextView)?.delegate === f }?.1 ?? "none"
        return ["open": isOpen, "active": "\(active)", "focused": focusedField, "name": nameField.stringValue,
                "folderText": folderField.stringValue, "folder": folder.url.path, "folderIsNew": folder.isNew,
                "tags": tagsField.stringValue, "suffix": suffix.stringValue, "highlighted": list.highlighted,
                "rows": list.rows.map { $0.title + ($0.detail.isEmpty ? "" : " | " + $0.detail) },
                "indexReady": index.ready, "card": NSStringFromRect(card.frame)]
    }

    static func symbol(_ name: String, color: NSColor) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
    }
}

/// The raised card behind the fields.
final class SheetCard: NSView {
    var dividers: [CGFloat] = []
    static let radius: CGFloat = 12

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {}   // clicks on the card don't back out

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateShadow()
    }

    /// Deeper on dark looks, where a light shadow would vanish. (The look, not
    /// the system: the card look is light while the system is dark.)
    func updateShadow() {
        guard let layer else { return }
        var bg: UInt32 = 0
        effectiveAppearance.performAsCurrentDrawingAppearance {
            bg = Look.current.colors(dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua).background
        }
        let dark = Palette.luminance(bg) < 0.5
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = dark ? 0.5 : 0.18
        layer.shadowRadius = dark ? 14 : 10
        layer.shadowOffset = CGSize(width: 0, height: -4)
        layer.shadowPath = CGPath(roundedRect: NSRect(origin: .zero, size: bounds.size), cornerWidth: SheetCard.radius,
                                  cornerHeight: SheetCard.radius, transform: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateShadow()
    }

    override func draw(_ dirtyRect: NSRect) {
        let px = 1 / (window?.backingScaleFactor ?? 2)
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: px / 2, dy: px / 2),
                                 xRadius: SheetCard.radius, yRadius: SheetCard.radius)
        Palette.raised.setFill()
        shape.fill()
        Palette.raisedEdge.setStroke()
        shape.lineWidth = px
        shape.stroke()
        Palette.raisedEdge.setFill()
        for y in dividers { NSRect(x: 12, y: y, width: bounds.width - 24, height: px).fill() }
    }
}

/// A borderless, backgroundless one-line field that reports when it takes the keyboard.
final class SheetField: NSTextField {
    var onFocus: (() -> Void)?

    init() {
        super.init(frame: .zero)
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        isEditable = true
        isSelectable = true
        usesSingleLineMode = true
        lineBreakMode = .byClipping
        cell?.isScrollable = true
        cell?.wraps = false
        textColor = Palette.text
    }

    required init?(coder: NSCoder) { fatalError() }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { DispatchQueue.main.async { [weak self] in self?.onFocus?() } }
        return ok
    }
}

/// The suggestions under the save sheet's fields and the picker's results,
/// drawn in one view (only the rows in the dirty rect).
final class SuggestionList: NSView {
    struct Row {
        var symbol: String
        var title: String
        var detail: String = ""
        var accent: Bool = false
        /// Drawn as small capsules at the right (a note's Finder tags).
        var tags: [String] = []
        /// Right-aligned, dim: a date, a count, a shortcut.
        var trailing: String = ""
        /// A section label, not something to choose.
        var header: Bool = false
        /// ⌘J: marked with ⌥↵ or ⌘-click, one of the threads ⌘↵ sends to. A short bar in
        /// the accent color at the row's left edge.
        var marked: Bool = false
    }

    var rows: [Row] = [] { didSet { needsDisplay = true } }
    var highlighted = 0 { didSet { if highlighted != oldValue { needsDisplay = true } } }
    var onClick: ((Int) -> Void)?
    /// ⌘-click is a click on a row (⌘J marks with it), not a move of the panel.
    var takesCommandClick = false
    var rowHeight: CGFloat = 26
    var titleFont = NSFont.systemFont(ofSize: 13)

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func isSelectable(_ i: Int) -> Bool { rows.indices.contains(i) && !rows[i].header }

    /// As tall as its rows, as wide as the scroll view shows: a legacy
    /// scroller (a mouse attached) takes its width from the clip view, and
    /// the dates at the right edge must not slide under it.
    func fit(in scroll: NSScrollView) {
        setFrameSize(NSSize(width: scroll.frame.width, height: CGFloat(rows.count) * rowHeight))
        scroll.tile()
        if scroll.contentSize.width != frame.width {
            setFrameSize(NSSize(width: scroll.contentSize.width, height: frame.height))
        }
    }

    func scrollRow(_ i: Int) {
        guard rows.indices.contains(i) else { return }
        // The section label just above a row comes into view with it.
        let top = i > 0 && rows[i - 1].header ? i - 1 : i
        let y = CGFloat(top) * rowHeight
        scrollToVisible(NSRect(x: 0, y: y, width: 1, height: CGFloat(i - top + 1) * rowHeight))
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let i = Int(p.y / rowHeight)
        if isSelectable(i) { onClick?(i) }
    }

    private static let detailFont = NSFont.systemFont(ofSize: 11.5)
    private static let tagFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)
    private static let headerFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)

    override func draw(_ dirtyRect: NSRect) {
        let h = rowHeight
        let first = max(0, Int(dirtyRect.minY / h)), last = min(rows.count - 1, Int(dirtyRect.maxY / h))
        guard first <= last else { return }
        let titleFont = self.titleFont, detailFont = SuggestionList.detailFont
        let truncTail = NSMutableParagraphStyle()
        truncTail.lineBreakMode = .byTruncatingTail
        let truncHead = NSMutableParagraphStyle()
        truncHead.lineBreakMode = .byTruncatingHead     // a long path keeps its end
        for i in first...last {
            let row = rows[i]
            let r = NSRect(x: 6, y: CGFloat(i) * h, width: bounds.width - 12, height: h)
            if row.header {
                let label = NSAttributedString(string: row.title.uppercased(), attributes: [
                    .font: SuggestionList.headerFont, .foregroundColor: Palette.dim, .kern: 0.6])
                label.draw(with: NSRect(x: 16, y: r.maxY - 19, width: r.width - 20, height: 14),
                           options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                continue
            }
            if i == highlighted {
                Palette.accent.withAlphaComponent(0.16).setFill()
                NSBezierPath(roundedRect: r.insetBy(dx: 0, dy: 1), xRadius: 7, yRadius: 7).fill()
            }
            if row.marked {
                Palette.accent.setFill()
                NSBezierPath(roundedRect: NSRect(x: r.minX + 3, y: r.minY + 8, width: 3, height: h - 16), xRadius: 1.5, yRadius: 1.5).fill()
            }
            let iconColor = row.accent || i == highlighted ? Palette.accent : Palette.mute
            if let img = SaveSheet.symbol(row.symbol, color: iconColor) {
                let s = img.size
                img.draw(in: NSRect(x: (23 - s.width / 2).rounded(), y: (r.midY - s.height / 2).rounded(),
                                    width: s.width, height: s.height))
            }
            // Flipped, line-fragment origin: the text's top is at y, its baseline at y + ascender.
            let ty = (r.midY - (titleFont.ascender - titleFont.descender) / 2).rounded()
            let dy = ty + (titleFont.ascender - detailFont.ascender).rounded()      // same baseline
            var right = r.maxX - 8
            if !row.trailing.isEmpty {
                let t = NSAttributedString(string: row.trailing, attributes: [
                    .font: detailFont, .foregroundColor: Palette.dim])
                let tw = ceil(t.size().width)
                if right - tw > 38 + 60 {
                    t.draw(with: NSRect(x: right - tw, y: dy, width: tw, height: 16), options: [.usesLineFragmentOrigin])
                    right -= tw + 10
                }
            }
            let title = NSAttributedString(string: row.title, attributes: [
                .font: titleFont, .foregroundColor: row.accent ? Palette.accent : Palette.text, .paragraphStyle: truncTail])
            let natural = ceil(title.size().width)
            // Tags: as many as fit beside a title of at least 120 pt, from the first.
            var capsules: [(NSAttributedString, CGFloat)] = []
            var tagsW: CGFloat = 0
            for tag in row.tags {
                let a = NSAttributedString(string: tag, attributes: [.font: SuggestionList.tagFont, .foregroundColor: Palette.mute])
                let w = ceil(a.size().width) + 12
                if right - (tagsW + w) - 38 < min(natural, 120) + 8 { break }
                capsules.append((a, w))
                tagsW += w + 4
            }
            if !capsules.isEmpty {
                var x = right - tagsW + 4
                let ch: CGFloat = 16
                let cy = (r.midY - ch / 2).rounded()
                for (a, w) in capsules {
                    let cr = NSRect(x: x, y: cy, width: w, height: ch)
                    Palette.hairline.setFill()
                    NSBezierPath(roundedRect: cr, xRadius: ch / 2, yRadius: ch / 2).fill()
                    let f = SuggestionList.tagFont
                    a.draw(with: NSRect(x: x + 6, y: (cr.midY - (f.ascender - f.descender) / 2).rounded(), width: w - 12, height: 14),
                           options: [.usesLineFragmentOrigin])
                    x += w + 4
                }
                right -= tagsW + 6
            }
            let tw = min(natural, right - 38)
            guard tw > 0 else { continue }
            title.draw(with: NSRect(x: 38, y: ty, width: tw, height: titleFont.boundingRectForFont.height),
                       options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            if !row.detail.isEmpty {
                let dx = 38 + tw + 8
                let dw = right - dx
                if dw > 30 {
                    let detail = NSAttributedString(string: row.detail, attributes: [
                        .font: detailFont, .foregroundColor: Palette.mute, .paragraphStyle: truncHead])
                    detail.draw(with: NSRect(x: dx, y: dy, width: dw, height: 16),
                                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                }
            }
        }
    }
}
