import AppKit
import QuartzCore

/// NSTextView on TextKit 2 (NSTextLayoutManager). TextKit 2 lays out only what
/// is on screen and gives native caret, selection, undo, IME and word/line
/// movement for free.
///
/// Never touch `textView.layoutManager`: that silently switches the view to
/// TextKit 1. The willSwitchToNSLayoutManager observer below catches it.
final class TextKit2Editor: NSObject, EditorSurface, NSTextViewDelegate, NSTextStorageDelegate, NSTextLayoutManagerDelegate {
    let scrollView: NSScrollView
    let textView: MunjaTextView
    private let contentStorage: NSTextContentStorage
    private let layoutManager: NSTextLayoutManager
    private let container: NSTextContainer
    private var typography: Typography
    private let styler: MarkdownStyler
    private var horizontalInset: CGFloat = 20
    private let verticalInset: CGFloat = 10

    weak var delegate: EditorSurfaceDelegate?

    // The format bar over a selection (FormatBar.swift).
    let formatOverlay = FormatOverlay()
    var barToken = 0
    var mouseSelecting = false
    var selectingAll = false
    var formatting = false
    /// Inside replace(): list continuation, indenting, formatting (they keep the text).
    private var reshaping = false
    /// The caret TextKit 2 is about to get wrong after a restyled edit (see willProcessEditing).
    private var caretFix: (wrong: Int, right: Int)?

    var view: NSView { scrollView }
    var focusView: NSView { textView }

    init(typography: Typography) {
        self.typography = typography
        styler = MarkdownStyler(typography: typography)
        contentStorage = NSTextContentStorage()
        layoutManager = NSTextLayoutManager()
        contentStorage.addTextLayoutManager(layoutManager)
        container = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.textContainer = container

        textView = MunjaTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), textContainer: container)
        scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        super.init()

        precondition(textView.textLayoutManager != nil, "Munja's editor must run on TextKit 2")
        NotificationCenter.default.addObserver(self, selector: #selector(switchedToTextKit1(_:)),
                                               name: NSTextView.willSwitchToNSLayoutManagerNotification,
                                               object: textView)
        configureTextView()
        configureScrollView()
        // Markdown styling hooks into the storage's edit cycle (before layout),
        // and code blocks get their background from a custom layout fragment.
        if let existing = textView.textStorage?.delegate {
            DebugLog.add("text storage already had a delegate: \(existing)")
        }
        textView.textStorage?.delegate = self
        layoutManager.delegate = self
        applyTypography(toStorage: false)
        formatOverlay.bar.perform = { [weak self] in self?.perform($0) }
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(clipViewScrolled(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        // ⌘Z and ⇧⌘Z change the text without textDidChange: without this, an
        // undone edit stayed in draft.md (and in a note) until the next keystroke.
        for name in [NSNotification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(undoneOrRedone(_:)), name: name, object: nil)
        }
    }

    @objc private func undoneOrRedone(_ n: Notification) {
        guard let um = n.object as? UndoManager, um === textView.undoManager else { return }
        caretFix = nil
        delegate?.editorTextDidChange()
    }

    private func configureTextView() {
        let tv = textView
        tv.editor = self
        tv.delegate = self
        tv.isEditable = true
        tv.isSelectable = true
        tv.isRichText = false                    // paste is always plain text
        tv.importsGraphics = false
        tv.allowsImageEditing = false
        tv.allowsUndo = true
        tv.usesFontPanel = false
        tv.usesRuler = false
        tv.usesInspectorBar = false
        tv.usesFindBar = false
        tv.isIncrementalSearchingEnabled = false
        tv.displaysLinkToolTips = false
        tv.allowsDocumentBackgroundColorChange = false

        // What gets sent is byte for byte what you typed.
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.isAutomaticTextCompletionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.smartInsertDeleteEnabled = false
        tv.enabledTextCheckingTypes = 0
        tv.inlinePredictionType = .no
        if #available(macOS 15.0, *) {
            tv.mathExpressionCompletionType = .no
            tv.writingToolsBehavior = .none
        }

        tv.drawsBackground = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainerInset = NSSize(width: horizontalInset, height: verticalInset)
        tv.linkTextAttributes = [:]
        applyChromeColors()
        tv.updateDragTypeRegistration()       // files and images (MunjaTextView.acceptableDragTypes)
    }

    /// Colors the text view resolves once (caret, selection), reassigned on a look change.
    private func applyChromeColors() {
        textView.insertionPointColor = Palette.fresh { Palette.rgb($0.accent) }
        textView.selectedTextAttributes = [.backgroundColor: Palette.fresh { Palette.rgb($0.accent, $0.selectionAlpha) }]
        textView.markedTextAttributes = [.underlineStyle: NSUnderlineStyle.single.rawValue,
                                         .underlineColor: Palette.accent]
    }

    private func configureScrollView() {
        let sv = scrollView
        sv.documentView = textView
        sv.drawsBackground = false
        sv.contentView.drawsBackground = false
        sv.borderType = .noBorder
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = false
        sv.autohidesScrollers = true
        sv.scrollerStyle = .overlay
        sv.automaticallyAdjustsContentInsets = false
        sv.contentInsets = NSEdgeInsets()
        sv.verticalScrollElasticity = .allowed
        sv.horizontalScrollElasticity = .none
        textView.frame = NSRect(origin: .zero, size: sv.contentSize)
    }

    @objc private func switchedToTextKit1(_ note: Notification) {
        Metrics.shared.textKit1Fallback = true
        NSLog("Munja: NSTextView is switching to TextKit 1. Something touched textView.layoutManager.")
        #if MUNJA_CONTROL
        fatalError("TextKit 1 fallback: something touched textView.layoutManager")
        #endif
    }

    // MARK: EditorSurface

    var text: String {
        let s = textView.string
        guard (s as NSString).range(of: "\u{FFFC}", options: .literal).location != NSNotFound else { return s }
        return serialized(NSRange(location: 0, length: (s as NSString).length))
    }
    var selectedRange: NSRange { textView.selectedRange() }

    func load(text: String, selection: NSRange, attachments: [String]) {
        applyTypography(toStorage: false)
        textView.string = text              // styled by the storage delegate as it lands
        restoreChips(attachments)
        // A different document: no undo can apply to it. (Typing's undo
        // actions don't target the text view, so clearing by target left
        // them behind, and ⌘Z then read ranges past the new text's end.)
        textView.undoManager?.removeAllActions()
        select(selection)
    }

    // MARK: Attachments (Attachments.swift)

    var attachmentPaths: [String] { chips().compactMap { $0.chip.item.url?.path } }
    var hasPendingAttachments: Bool { chips().contains { $0.chip.item.isPending } }
    var isEmpty: Bool { (textView.textStorage?.length ?? 0) == 0 }

    private func chips(in range: NSRange? = nil) -> [(chip: ChipAttachment, range: NSRange)] {
        guard let storage = textView.textStorage, storage.length > 0 else { return [] }
        var out: [(ChipAttachment, NSRange)] = []
        storage.enumerateAttribute(.attachment, in: range ?? NSRange(location: 0, length: storage.length)) { v, r, _ in
            if let c = v as? ChipAttachment { out.append((c, r)) }
        }
        return out
    }

    /// The text of `range` with chips written out as their paths.
    func serialized(_ range: NSRange) -> String {
        guard let storage = textView.textStorage else { return "" }
        let ns = storage.string as NSString
        var out = ""
        storage.enumerateAttribute(.attachment, in: range) { v, r, _ in
            if let c = v as? ChipAttachment {
                for _ in 0..<r.length { out += c.item.sentText }
            } else {
                out += ns.substring(with: r)
            }
        }
        return out
    }

    fileprivate var selectionHasChips: Bool {
        let sel = textView.selectedRange()
        return sel.length > 0 && !chips(in: sel).isEmpty
    }

    private func chipString(_ chip: ChipAttachment) -> NSAttributedString {
        var a = typography.baseAttributes()
        a[.attachment] = chip
        if let p = chip.item.url?.path { a[.toolTip] = p }
        return NSAttributedString(string: "\u{FFFC}", attributes: a)
    }

    private func makeChip(_ item: AttachmentItem) -> ChipAttachment {
        let chip = ChipAttachment(item: item)
        item.onChange = { [weak self, weak chip] in
            guard let self, let chip else { return }
            self.chipChanged(chip)
        }
        return chip
    }

    private static func isSpace(_ c: unichar) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 }

    /// Insert chips for the files or image on the pasteboard at the selection.
    /// False if the pasteboard holds neither (paste it as text instead).
    @discardableResult
    func insertAttachments(from pb: NSPasteboard) -> Bool {
        guard let items = Attachments.items(from: pb), !items.isEmpty else { return false }
        insertAttachments(items)
        return true
    }

    func insertAttachments(_ items: [AttachmentItem]) {
        guard let storage = textView.textStorage else { return }
        let sel = textView.selectedRange()
        let ns = storage.string as NSString
        let base = typography.baseAttributes()
        let s = NSMutableAttributedString()
        // A space either side keeps a path one word in the sent text.
        if sel.location > 0, !TextKit2Editor.isSpace(ns.character(at: sel.location - 1)) {
            s.append(NSAttributedString(string: " ", attributes: base))
        }
        for (i, item) in items.enumerated() {
            if i > 0 { s.append(NSAttributedString(string: " ", attributes: base)) }
            s.append(chipString(makeChip(item)))
        }
        let after = NSMaxRange(sel)
        if after >= ns.length || !TextKit2Editor.isSpace(ns.character(at: after)) {
            s.append(NSAttributedString(string: " ", attributes: base))
        }
        textView.breakUndoCoalescing()
        guard textView.shouldChangeText(in: sel, replacementString: s.string) else { return }
        storage.replaceCharacters(in: sel, with: s)
        textView.didChangeText()
        textView.undoManager?.setActionName(items.count == 1 ? "Attach" : "Attach \(items.count) Items")
        textView.breakUndoCoalescing()
        let caret = NSRange(location: sel.location + s.length, length: 0)
        textView.setSelectedRange(caret)
        textView.typingAttributes = base
        textView.scrollRangeToVisible(caret)
        DebugLog.add("attach: \(items.map { "\($0.kind) \($0.url?.lastPathComponent ?? "pending")" }.joined(separator: ", "))")
    }

    /// A chip's file, name or thumbnail arrived: re-measure and redraw it.
    private func chipChanged(_ chip: ChipAttachment) {
        guard let (_, r) = chips().first(where: { $0.chip === chip }) else { return }
        if let p = chip.item.url?.path, let storage = textView.textStorage {
            storage.addAttribute(.toolTip, value: p, range: r)
        }
        let doc = contentStorage.documentRange.location
        if let start = contentStorage.location(doc, offsetBy: r.location),
           let end = contentStorage.location(start, offsetBy: r.length),
           let range = NSTextRange(location: start, end: end) {
            layoutManager.invalidateLayout(for: range)
        }
        textView.needsDisplay = true
    }

    /// On launch: the paths of the chips that were in the draft become chips again.
    private func restoreChips(_ paths: [String]) {
        guard !paths.isEmpty, let storage = textView.textStorage else { return }
        storage.beginEditing()
        chipify(storage, paths)
        storage.endEditing()
    }

    /// Each whole-word occurrence of a path (escaped as sent) in `storage` becomes its chip.
    private func chipify(_ storage: NSMutableAttributedString, _ paths: [String]) {
        let fm = FileManager.default
        let unique = Array(Set(paths)).filter { fm.fileExists(atPath: $0) }
        // Longest first, so a path that is a prefix of another can't steal its match.
        let wanted = unique.map { (path: $0, sent: Attachments.escapedPath($0)) }.sorted { $0.sent.count > $1.sent.count }
        let before: Set<unichar> = [32, 9, 10, 13, 40, 91, 60, 34, 39, 96]          // space ( [ < " ' `
        let after: Set<unichar> = [32, 9, 10, 13, 41, 93, 62, 34, 39, 96, 46, 44, 59, 58, 33, 63]
        for w in wanted {
            var from = 0
            while from < storage.length {
                let ns = storage.string as NSString
                let r = ns.range(of: w.sent, options: .literal, range: NSRange(location: from, length: ns.length - from))
                if r.location == NSNotFound { break }
                let okBefore = r.location == 0 || before.contains(ns.character(at: r.location - 1))
                let okAfter = NSMaxRange(r) == ns.length || after.contains(ns.character(at: NSMaxRange(r)))
                if okBefore && okAfter {
                    let chip = makeChip(AttachmentItem.forFile(URL(fileURLWithPath: w.path)))
                    storage.replaceCharacters(in: r, with: chipString(chip))
                    from = r.location + 1
                } else {
                    from = NSMaxRange(r)
                }
            }
        }
    }

    /// The chip under a point in the text view, with its rect.
    fileprivate func chip(at point: NSPoint) -> (chip: ChipAttachment, range: NSRange, rect: NSRect)? {
        guard let storage = textView.textStorage, storage.length > 0, let window = textView.window else { return nil }
        let idx = textView.characterIndexForInsertion(at: point)
        for i in [idx, idx - 1] where i >= 0 && i < storage.length {
            guard let chip = storage.attribute(.attachment, at: i, effectiveRange: nil) as? ChipAttachment else { continue }
            let r = NSRange(location: i, length: 1)
            let screen = textView.firstRect(forCharacterRange: r, actualRange: nil)
            let rect = textView.convert(window.convertFromScreen(screen), from: nil)
            if rect.insetBy(dx: -2, dy: -3).contains(point) { return (chip, r, rect) }
        }
        return nil
    }

    /// Click on a chip: put the caret after it and show its preview.
    fileprivate func clickedChip(at point: NSPoint) -> Bool {
        guard let hit = chip(at: point) else { return false }
        textView.setSelectedRange(NSRange(location: NSMaxRange(hit.range), length: 0))
        ChipPreview.shared.show(hit.chip.item, relativeTo: hit.rect, of: textView)
        return true
    }

    /// Chips inside the selection draw as selected.
    private var anySelectedChip = false
    func textViewDidChangeSelection(_ notification: Notification) {
        selectionChangedForBar()
        let sel = textView.selectedRange()
        guard sel.length > 0 || anySelectedChip else { return }
        let all = chips()
        guard !all.isEmpty else { anySelectedChip = false; return }
        var changed = false, any = false
        for (c, r) in all {
            let on = sel.length > 0 && NSIntersectionRange(sel, r).length > 0
            if c.isSelected != on { c.isSelected = on; changed = true }
            any = any || on
        }
        anySelectedChip = any
        if changed { textView.needsDisplay = true }
    }

    #if MUNJA_CONTROL
    /// Open the n-th chip's preview as a click on it would.
    func debugPreviewChip(_ n: Int) -> Bool {
        let all = chips()
        guard n >= 0, n < all.count, let window = textView.window else { return false }
        let screen = textView.firstRect(forCharacterRange: all[n].range, actualRange: nil)
        let rect = textView.convert(window.convertFromScreen(screen), from: nil)
        return clickedChip(at: NSPoint(x: rect.midX, y: rect.midY))
    }
    #endif

    fileprivate func dropTargeted(_ on: Bool) { delegate?.editorDropTargeted(on) }
    fileprivate func didAcceptDrop() { delegate?.editorDidAcceptDrop() }

    /// Typing next to a chip must not type more chips.
    func textView(_ textView: NSTextView, shouldChangeTypingAttributes oldTypingAttributes: [String: Any],
                  toAttributes newTypingAttributes: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        guard newTypingAttributes[.attachment] != nil || newTypingAttributes[.toolTip] != nil else { return newTypingAttributes }
        var a = newTypingAttributes
        a[.attachment] = nil
        a[.toolTip] = nil
        return a
    }

    func replaceAll(with text: String, actionName: String) {
        replaceAll(with: text, attachments: [], actionName: actionName)
    }

    func replaceAll(with text: String, attachments: [String], actionName: String) {
        guard let storage = textView.textStorage else { return }
        let full = NSRange(location: 0, length: storage.length)
        let s = NSMutableAttributedString(string: text, attributes: typography.baseAttributes())
        if !attachments.isEmpty { chipify(s, attachments) }
        replaceAsOneStep(full, with: s, actionName: actionName)
    }

    /// A programmatic change as its own undo step: what's typed next is
    /// another step, not merged into this one. The caret goes after it.
    private func replaceAsOneStep(_ r: NSRange, with s: NSAttributedString, actionName: String) {
        guard let storage = textView.textStorage else { return }
        let um = textView.undoManager
        textView.breakUndoCoalescing()
        um?.beginUndoGrouping()
        defer {
            um?.endUndoGrouping()
            textView.breakUndoCoalescing()
        }
        guard textView.shouldChangeText(in: r, replacementString: s.string) else { return }
        storage.replaceCharacters(in: r, with: s)
        textView.didChangeText()
        um?.setActionName(actionName)
        select(NSRange(location: r.location + s.length, length: 0))
    }

    func insert(_ text: String, attachments: [String], actionName: String) {
        let s = NSMutableAttributedString(string: text, attributes: typography.baseAttributes())
        if !attachments.isEmpty { chipify(s, attachments) }
        replaceAsOneStep(textView.selectedRange(), with: s, actionName: actionName)
    }

    var undoManager: UndoManager? { textView.undoManager }

    func scrollToSelection() {
        textView.scrollRangeToVisible(textView.selectedRange())
    }

    func select(_ range: NSRange) {
        let len = (textView.string as NSString).length
        let loc = min(max(0, range.location), len)
        let r = NSRange(location: loc, length: min(max(0, range.length), len - loc))
        textView.setSelectedRange(r)
    }

    func scrollAnchor() -> (location: Int, delta: Double)? {
        let y = scrollView.contentView.bounds.minY - textView.textContainerOrigin.y
        guard let frag = layoutManager.textLayoutFragment(for: CGPoint(x: 0, y: max(0, y))) else { return nil }
        let loc = contentStorage.offset(from: contentStorage.documentRange.location, to: frag.rangeInElement.location)
        return (loc, Double(y - frag.layoutFragmentFrame.minY))
    }

    func restoreScroll(location: Int, delta: Double) {
        guard location > 0 || delta > 0 else { return }
        pinAnchor(location: location, delta: delta)
        // A later layout pass (the first display, scroller updates) can still
        // re-estimate the text above. For a moment after restoring, put the
        // anchor back if that happens. Any scroll, click or key ends this.
        pendingAnchor = (location, delta, CACurrentMediaTime() + 1.5)
    }

    /// TextKit 2 estimates the height of text it hasn't laid out, so a
    /// fragment's y can move once the viewport is laid out around it. Put the
    /// viewport at the anchor, then correct until it stays put. Offsets are
    /// pixel-aligned: if the clip view has to snap them, TextKit 2 re-estimates
    /// everything above without compensating.
    private func pinAnchor(location: Int, delta: Double) {
        let start = contentStorage.documentRange.location
        guard let loc = contentStorage.location(start, offsetBy: location) else { return }
        let viewport = layoutManager.textViewportLayoutController
        let scale = textView.window?.backingScaleFactor ?? 2
        textView.layoutSubtreeIfNeeded()
        _ = viewport.relocateViewport(to: loc)
        for _ in 0..<4 {
            layoutManager.ensureLayout(for: NSTextRange(location: loc))
            guard let frag = layoutManager.textLayoutFragment(for: loc) else { return }
            var y = max(0, frag.layoutFragmentFrame.minY + CGFloat(delta) + textView.textContainerOrigin.y)
            y = (y * scale).rounded() / scale
            if abs(scrollView.contentView.bounds.minY - y) < 0.25 { break }
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            viewport.layoutViewport()
        }
    }

    private var pendingAnchor: (location: Int, delta: Double, until: CFTimeInterval)?
    private var repinning = false

    fileprivate func textViewDidLayout() {
        guard let p = pendingAnchor, !repinning else { return }
        if CACurrentMediaTime() > p.until { pendingAnchor = nil; return }
        if let a = scrollAnchor(), a.location == p.location, abs(a.delta - p.delta) < 1 { return }
        DebugLog.add("re-pinning anchor \(p.location) (drifted to \(String(describing: scrollAnchor())))")
        repinning = true
        pinAnchor(location: p.location, delta: p.delta)
        repinning = false
    }

    fileprivate func userInteracted() { pendingAnchor = nil }

    func setTypography(_ t: Typography) {
        guard t != typography else { return }
        typography = t
        applyTypography(toStorage: true)
    }

    func refreshLook(restyle: Bool) {
        applyChromeColors()
        if restyle { applyTypography(toStorage: true) }
        textView.needsDisplay = true
    }

    func setHorizontalInset(_ x: CGFloat) {
        let x = x.rounded()
        guard x != horizontalInset else { return }
        horizontalInset = x
        textView.textContainerInset = NSSize(width: x, height: verticalInset)
    }

    private func applyTypography(toStorage: Bool) {
        let attrs = typography.baseAttributes()
        styler.typography = typography
        textView.font = typography.bodyFont
        textView.textColor = Palette.text
        textView.defaultParagraphStyle = typography.paragraphStyle()
        textView.typingAttributes = attrs
        if toStorage, let storage = textView.textStorage, storage.length > 0 {
            let t0 = CACurrentMediaTime()
            storage.beginEditing()
            styler.restyleAll(storage)
            storage.endEditing()
            DebugLog.add(String(format: "restyled all %d chars in %.1f ms", storage.length, (CACurrentMediaTime() - t0) * 1000))
        }
    }

    // MARK: Markdown styling

    func textStorage(_ textStorage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        caretFix = nil
        guard editedMask.contains(.editedCharacters) else { return }
        // Mid-composition (accents, emoji, IME) the marked text carries its own
        // underline; style it once it is committed.
        if textView.hasMarkedText() { return }
        let charEnd = NSMaxRange(editedRange)
        styler.restyle(textStorage, edited: editedRange)
        // Restyling whole paragraphs widens the storage's edited range, and
        // TextKit 2 then puts the caret at the end of that range (the end of
        // the line, or the start of the next) instead of after what was typed.
        let styledEnd = NSMaxRange(textStorage.editedRange)
        if styledEnd != charEnd { caretFix = (wrong: styledEnd, right: charEnd) }
    }

    /// See willProcessEditing: put the caret back after the typed text.
    func textView(_ textView: NSTextView, willChangeSelectionFromCharacterRanges old: [NSValue],
                  toCharacterRanges new: [NSValue]) -> [NSValue] {
        guard let fix = caretFix else { return new }
        caretFix = nil
        guard new.count == 1, new[0].rangeValue == NSRange(location: fix.wrong, length: 0) else { return new }
        return [NSValue(range: NSRange(location: fix.right, length: 0))]
    }

    func textLayoutManager(_ textLayoutManager: NSTextLayoutManager, textLayoutFragmentFor location: NSTextLocation,
                           in textElement: NSTextElement) -> NSTextLayoutFragment {
        if let p = textElement as? NSTextParagraph, p.attributedString.length > 0,
           let kind = p.attributedString.attribute(.munjaBlock, at: 0, effectiveRange: nil) as? Int, kind > 0 {
            return CodeBlockFragment(textElement: textElement, range: textElement.elementRange)
        }
        return NSTextLayoutFragment(textElement: textElement, range: textElement.elementRange)
    }

    // MARK: Comforts. Every edit goes through the text view's change path, so ⌘Z undoes it.

    @discardableResult
    func replace(_ r: NSRange, with s: String, select sel: NSRange) -> Bool {
        guard let storage = textView.textStorage else { return false }
        textView.breakUndoCoalescing()
        reshaping = true
        let ok = textView.shouldChangeText(in: r, replacementString: s)
        reshaping = false
        guard ok else { return false }
        let replacement = NSMutableAttributedString(string: s, attributes: typography.baseAttributes())
        // Indent and wrap keep every character of the original, chips included
        // and in order: hand each U+FFFC in the new text its chip back.
        var kept = chips(in: r).map(\.chip)
        if !kept.isEmpty {
            let rs = s as NSString
            var at = rs.range(of: "\u{FFFC}", options: .literal)
            while at.location != NSNotFound, !kept.isEmpty {
                replacement.replaceCharacters(in: at, with: chipString(kept.removeFirst()))
                let next = at.location + 1
                at = rs.range(of: "\u{FFFC}", options: .literal, range: NSRange(location: next, length: rs.length - next))
            }
        }
        storage.replaceCharacters(in: r, with: replacement)
        textView.didChangeText()
        textView.breakUndoCoalescing()
        textView.setSelectedRange(sel)
        textView.scrollRangeToVisible(sel)
        return true
    }

    func line(at location: Int) -> (range: NSRange, text: NSString) {
        let ns = textView.string as NSString
        let para = ns.paragraphRange(for: NSRange(location: min(location, ns.length), length: 0))
        var len = para.length
        if len > 0, ns.character(at: NSMaxRange(para) - 1) == 10 { len -= 1 }
        let r = NSRange(location: para.location, length: len)
        return (r, ns.substring(with: r) as NSString)
    }

    /// A list item, task or quote prefix at the start of a line.
    private struct Prefix {
        let length: Int            // UTF-16 length of the whole prefix
        let indent: String
        let continuation: String   // what the next line starts with
    }

    private func prefix(of line: NSString) -> Prefix? {
        let full = NSRange(location: 0, length: line.length)
        if let m = MarkdownStyler.list.firstMatch(in: line as String, range: full) {
            let indent = line.substring(with: m.range(at: 1))
            let marker = line.substring(with: m.range(at: 2))
            let space = line.substring(with: m.range(at: 3))
            var next = marker
            if let n = Int(marker.dropLast()) { next = "\(n + 1)\(marker.last!)" }
            let task = m.range(at: 4).location != NSNotFound ? "[ ] " : ""
            return Prefix(length: m.range.length, indent: indent, continuation: indent + next + space + task)
        }
        if let m = MarkdownStyler.quote.firstMatch(in: line as String, range: full) {
            let p = line.substring(with: m.range)
            return Prefix(length: m.range.length, indent: "", continuation: p.hasSuffix(" ") ? p : p + " ")
        }
        return nil
    }

    /// Enter in a list item starts the next item; Enter on an empty item ends
    /// the list (or outdents it one level first).
    fileprivate func continueBlockOnNewline() -> Bool {
        let sel = textView.selectedRange()
        guard sel.length == 0 else { return false }
        let (lr, text) = line(at: sel.location)
        guard let p = prefix(of: text), sel.location >= lr.location + p.length else { return false }
        let rest = text.substring(from: p.length).trimmingCharacters(in: .whitespaces)
        if rest.isEmpty {
            if !p.indent.isEmpty { return indentLines(-1) }
            return replace(lr, with: "", select: NSRange(location: lr.location, length: 0))
        }
        let insertion = "\n" + p.continuation
        return replace(sel, with: insertion, select: NSRange(location: sel.location + (insertion as NSString).length, length: 0))
    }

    /// Tab and ⇧Tab indent and outdent the selected lines by two spaces.
    @discardableResult
    fileprivate func indentLines(_ direction: Int) -> Bool {
        let ns = textView.string as NSString
        let sel = textView.selectedRange()
        var block = ns.paragraphRange(for: sel)
        // A selection ending at the very start of a line doesn't include that line.
        if sel.length > 0, NSMaxRange(sel) == NSMaxRange(block), NSMaxRange(sel) > 0,
           ns.character(at: NSMaxRange(sel) - 1) == 10, block.length > 0 {
            block = ns.paragraphRange(for: NSRange(location: sel.location, length: sel.length - 1))
        }
        let original = ns.substring(with: block)
        let trailingNewline = original.hasSuffix("\n")
        var lines = original.components(separatedBy: "\n")
        if trailingNewline { lines.removeLast() }
        var firstDelta = 0, total = 0
        for i in lines.indices {
            let old = lines[i]
            var new = old
            if direction > 0 {
                if !(old.isEmpty && lines.count > 1) { new = "  " + old }
            } else if old.hasPrefix("\t") {
                new = String(old.dropFirst())
            } else {
                let spaces = old.prefix(2).prefix { $0 == " " }.count
                new = String(old.dropFirst(spaces))
            }
            let d = (new as NSString).length - (old as NSString).length
            if i == 0 { firstDelta = d }
            total += d
            lines[i] = new
        }
        guard total != 0 else { return true }
        let replacement = lines.joined(separator: "\n") + (trailingNewline ? "\n" : "")
        let start = max(block.location, sel.location + firstDelta)
        let end = max(start, NSMaxRange(sel) + total)
        return replace(block, with: replacement, select: NSRange(location: start, length: sel.length == 0 ? 0 : end - start))
    }

    /// ⌘B, ⌘I, ⌘E: wrap the selection in a marker, or unwrap it if it is
    /// already wrapped. Bold and italic share `*`, so count the run on each side.
    func toggleWrap(_ m: String) {
        let ns = textView.string as NSString
        // No selection, inside a span of this format: at its end, step out past
        // the closing marker (⌘B, type, ⌘B, keep typing plain); elsewhere in
        // it, take the format off the span.
        let caret = textView.selectedRange()
        if caret.length == 0, let span = inlineSpan(m, around: caret.location) {
            if caret.location == span.close.location {
                stepOut(of: span)
            } else {
                let inner = NSRange(location: NSMaxRange(span.open), length: span.close.location - NSMaxRange(span.open))
                replace(NSRange(location: span.open.location, length: NSMaxRange(span.close) - span.open.location),
                        with: ns.substring(with: inner),
                        select: NSRange(location: caret.location - span.open.length, length: 0))
            }
            return
        }
        let segs = wrapSegments(textView.selectedRange())
        if segs.count > 1 { toggleWrapLines(m, segs); return }
        // Markers go around the words: not around spaces at the selection's
        // edges (`* word*` isn't italic) or a list marker (`**- item**` isn't a list).
        if let only = segs.first, only != textView.selectedRange() { textView.setSelectedRange(only) }
        let sel = textView.selectedRange()
        let L = (m as NSString).length
        let (outside, inside) = wrapState(m, sel)
        let inner = ns.substring(with: sel)
        if outside {
            replace(NSRange(location: sel.location - L, length: sel.length + 2 * L), with: inner,
                    select: NSRange(location: sel.location - L, length: sel.length))
        } else if inside {
            let stripped = (inner as NSString).substring(with: NSRange(location: L, length: sel.length - 2 * L))
            replace(sel, with: stripped, select: NSRange(location: sel.location, length: (stripped as NSString).length))
        } else {
            replace(sel, with: m + inner + m, select: NSRange(location: sel.location + L, length: sel.length))
        }
    }

    /// Whether the selection sits inside a marker pair (`**sel**`) or
    /// includes one (`sel` = `**word**`). Bold and italic share `*`, so count
    /// the run on each side.
    private func wrapState(_ m: String, _ sel: NSRange) -> (outside: Bool, inside: Bool) {
        let ns = textView.string as NSString
        let L = (m as NSString).length
        let ch = (m as NSString).character(at: 0)
        func run(from i: Int, step: Int) -> Int {
            var n = 0, j = i
            while j >= 0, j < ns.length, ns.character(at: j) == ch { n += 1; j += step }
            return n
        }
        let before = run(from: sel.location - 1, step: -1)
        let after = run(from: NSMaxRange(sel), step: 1)
        let outside: Bool
        switch m {
        case "*": outside = before % 2 == 1 && after % 2 == 1
        case "**": outside = before >= 2 && after >= 2
        default: outside = before >= L && after >= L
        }
        let inner = ns.substring(with: sel)
        let inside = sel.length >= 2 * L && inner.hasPrefix(m) && inner.hasSuffix(m) && (m != "*" || !inner.hasPrefix("**"))
        return (outside, inside)
    }

    func isWrapped(_ m: String) -> Bool {
        let segs = wrapSegments(textView.selectedRange())
        if segs.count > 1 { return segs.allSatisfy { wrapState(m, $0).inside } }
        guard let only = segs.first else { return false }
        let s = wrapState(m, only)
        return s.outside || s.inside
    }

    /// The span of this inline format (`**…**`, `*…*`, `~~…~~`, `` `…` ``)
    /// whose text holds the location, with its opening and closing markers.
    func inlineSpan(_ m: String, around loc: Int) -> (open: NSRange, close: NSRange)? {
        let (lr, text) = line(at: loc)
        let rel = loc - lr.location
        let re: NSRegularExpression
        switch m {
        case "**": re = MarkdownStyler.bold
        case "*": re = MarkdownStyler.italicStar
        case "~~": re = MarkdownStyler.strike
        case "`": re = MarkdownStyler.code
        default: return nil
        }
        for match in re.matches(in: text as String, range: NSRange(location: 0, length: text.length)) {
            let L = (m == "**" || m == "`") ? match.range(at: 1).length : (m as NSString).length
            if m == "**", text.substring(with: match.range(at: 1)) != "**" { continue }
            let open = NSRange(location: match.range.location, length: L)
            let close = NSRange(location: NSMaxRange(match.range) - L, length: L)
            if rel >= NSMaxRange(open), rel <= close.location {
                return (NSRange(location: lr.location + open.location, length: L), NSRange(location: lr.location + close.location, length: L))
            }
        }
        return nil
    }

    /// Put the caret after a span's closing marker. Spaces typed just before
    /// it move out with the caret (`**what **` → `**what** `): Markdown
    /// emphasis can't end in a space.
    func stepOut(of span: (open: NSRange, close: NSRange)) {
        let ns = textView.string as NSString
        var ws = span.close.location
        while ws > NSMaxRange(span.open), let u = UnicodeScalar(ns.character(at: ws - 1)),
              CharacterSet.whitespaces.contains(u) { ws -= 1 }
        if ws < span.close.location {
            let spaces = ns.substring(with: NSRange(location: ws, length: span.close.location - ws))
            let marker = ns.substring(with: span.close)
            replace(NSRange(location: ws, length: NSMaxRange(span.close) - ws), with: marker + spaces,
                    select: NSRange(location: NSMaxRange(span.close), length: 0))
        } else {
            textView.setSelectedRange(NSRange(location: NSMaxRange(span.close), length: 0))
            textView.breakUndoCoalescing()
        }
    }

    /// Typing a span's closing marker where it already is steps over it, so
    /// closing `**bold**` by hand doesn't leave `**bold****`.
    fileprivate func overtypeClosingMarker(_ s: String) -> Bool {
        let sel = textView.selectedRange()
        let ns = textView.string as NSString
        guard sel.length == 0, sel.location < ns.length, ns.substring(with: NSRange(location: sel.location, length: 1)) == s else { return false }
        for m in s == "*" ? ["**", "*"] : (s == "~" ? ["~~"] : ["`"]) {
            // The caret is inside (or at the start of) the closing marker of a span.
            for back in 0..<(m as NSString).length {
                guard sel.location - back >= 0, let span = inlineSpan(m, around: sel.location - back),
                      span.close.location == sel.location - back else { continue }
                if sel.location + 1 == NSMaxRange(span.close) { stepOut(of: span) }
                else { textView.setSelectedRange(NSRange(location: sel.location + 1, length: 0)) }
                return true
            }
        }
        return false
    }

    /// The selection's words on each line it touches: without the spaces at
    /// either end and without a line's block prefix (list marker, quote, heading).
    func wrapSegments(_ sel: NSRange) -> [NSRange] {
        guard sel.length > 0 else { return [] }
        let ns = textView.string as NSString
        var segs: [NSRange] = []
        var loc = sel.location
        while loc < NSMaxRange(sel) {
            let (lr, text) = line(at: loc)
            let prefix = text.length - (LineParts(text as String).content as NSString).length
            var s = max(sel.location, lr.location + prefix), e = min(NSMaxRange(sel), NSMaxRange(lr))
            while s < e, let u = UnicodeScalar(ns.character(at: s)), CharacterSet.whitespacesAndNewlines.contains(u) { s += 1 }
            while e > s, let u = UnicodeScalar(ns.character(at: e - 1)), CharacterSet.whitespacesAndNewlines.contains(u) { e -= 1 }
            if e > s { segs.append(NSRange(location: s, length: e - s)) }
            loc = NSMaxRange(lr) + 1
        }
        return segs
    }

    /// Bold (etc.) across lines: Markdown emphasis can't span a line break,
    /// so each line's words get their own markers, or lose them if all have them.
    private func toggleWrapLines(_ m: String, _ segs: [NSRange]) {
        let ns = textView.string as NSString
        let L = (m as NSString).length
        let allOn = segs.allSatisfy { wrapState(m, $0).inside }
        let span = NSRange(location: segs[0].location, length: NSMaxRange(segs.last!) - segs[0].location)
        var out = "", cursor = span.location
        for seg in segs {
            out += ns.substring(with: NSRange(location: cursor, length: seg.location - cursor))
            let w = ns.substring(with: seg) as NSString
            out += allOn ? w.substring(with: NSRange(location: L, length: seg.length - 2 * L)) : m + (w as String) + m
            cursor = NSMaxRange(seg)
        }
        replace(span, with: out, select: NSRange(location: span.location, length: (out as NSString).length))
    }

    // MARK: NSTextViewDelegate

    /// Typing over, pasting over or deleting the whole draft (⌘A then a key) is
    /// starting something new: tell the controller first, so a note the draft
    /// was keeps what it had. Formatting and indenting keep the text, so they
    /// don't count.
    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        if !formatting, !reshaping, range.location == 0, range.length > 0,
           range.length == textView.textStorage?.length {
            delegate?.editorWillReplaceEverything()
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        caretFix = nil
        delegate?.editorTextDidChange()
    }

    fileprivate func requestHide(eventTime: CFTimeInterval) {
        delegate?.editorRequestsHide(eventTime: eventTime)
    }
}

/// The text view itself: measures every keystroke and routes Esc.
final class MunjaTextView: NSTextView {
    fileprivate weak var editor: TextKit2Editor?
    private var suppressFrameMeasure = false
    private let signposter = Metrics.shared.signposter

    override func keyDown(with event: NSEvent) {
        let t0 = CACurrentMediaTime()
        let sp = signposter.beginInterval("Keystroke")
        editor?.userInteracted()
        suppressFrameMeasure = false
        // NSTextView.keyDown is "hide the mouse cursor, then interpretKeyEvents".
        // Hiding the cursor is a synchronous WindowServer round trip on every
        // keystroke (a third of the keystroke when the WindowServer is busy),
        // so do the interpreting directly and hide the cursor off the frame.
        interpretKeyEvents([event])
        let t1 = CACurrentMediaTime()
        obscureCursorSoon()
        signposter.endInterval("Keystroke", sp)
        guard !suppressFrameMeasure else { return }
        Metrics.shared.record(.keyHandler, ms: (t1 - t0) * 1000)
        FrameClock.shared.expectFrame(.keyToFrame, commit: .keyToCommit, since: event.timestamp, name: "KeyToFrame")
    }

    private var lastObscure: CFTimeInterval = 0

    /// Hide the pointer while typing, at most twice a second, after this
    /// keystroke's frame has been committed.
    private func obscureCursorSoon() {
        let now = CACurrentMediaTime()
        guard now - lastObscure > 0.5 else { return }
        lastObscure = now
        DispatchQueue.main.async { NSCursor.setHiddenUntilMouseMoves(true) }
    }

    /// Esc arrives here only when the input method (e.g. Korean composition)
    /// didn't consume it, so it never interrupts composing a syllable.
    override func doCommand(by selector: Selector) {
        if selector == #selector(cancelOperation(_:)) {
            suppressFrameMeasure = true
            editor?.requestHide(eventTime: NSApp.currentEvent?.timestamp ?? CACurrentMediaTime())
            return
        }
        super.doCommand(by: selector)
    }

    override func cancelOperation(_ sender: Any?) {
        suppressFrameMeasure = true
        editor?.requestHide(eventTime: NSApp.currentEvent?.timestamp ?? CACurrentMediaTime())
    }

    override func layout() {
        super.layout()
        editor?.textViewDidLayout()
    }

    override func scrollWheel(with event: NSEvent) {
        editor?.userInteracted()
        super.scrollWheel(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        editor?.userInteracted()
        if event.clickCount == 1, !event.modifierFlags.contains(.shift),
           editor?.clickedChip(at: convert(event.locationInWindow, from: nil)) == true { return }
        // NSTextView tracks the drag until the button comes up; the format bar
        // shows for the selection once it does.
        editor?.mouseSelecting = true
        super.mouseDown(with: event)
        editor?.mouseSelecting = false
        editor?.mouseSelectionEnded()
    }

    /// An arrow, not the I-beam, over chips (they are things to click) and over the format bar.
    override func mouseMoved(with event: NSEvent) {
        lastObscure = 0
        super.mouseMoved(with: event)
        if editor?.barContains(windowPoint: event.locationInWindow) == true
            || editor?.chip(at: convert(event.locationInWindow, from: nil)) != nil { NSCursor.arrow.set() }
    }

    /// ⌘A is for copying or clearing everything, not for formatting it: no bar.
    override func selectAll(_ sender: Any?) {
        editor?.selectingAll = true
        super.selectAll(sender)
        editor?.selectingAll = false
    }

    private var keyObserver: NSObjectProtocol?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        keyObserver = nil
        guard let window else { return }
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window,
                                                             queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.editor?.hideBar(animated: false) }
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if !hasMarkedText(), replacementRange.location == NSNotFound,
           let s = (string as? String) ?? (string as? NSAttributedString)?.string,
           s == "*" || s == "~" || s == "`", editor?.overtypeClosingMarker(s) == true { return }
        super.insertText(string, replacementRange: replacementRange)
    }

    /// No completion popups (⌥Esc / F5).
    override func complete(_ sender: Any?) {}

    override func insertNewline(_ sender: Any?) {
        if hasMarkedText() || !(editor?.continueBlockOnNewline() ?? false) { super.insertNewline(sender) }
    }

    override func insertTab(_ sender: Any?) {
        if hasMarkedText() { super.insertTab(sender); return }
        editor?.indentLines(+1)
    }

    override func insertBacktab(_ sender: Any?) {
        if hasMarkedText() { super.insertBacktab(sender); return }
        editor?.indentLines(-1)
    }

    /// Paste is always plain text, whatever is on the pasteboard.
    /// While a send is in flight the clipboard holds the draft itself; a ⌘V
    /// that lands here (focus not yet back with the target) must not paste it.
    override func paste(_ sender: Any?) { pasteAsPlainText(sender) }
    override func pasteAsRichText(_ sender: Any?) { pasteAsPlainText(sender) }
    override func pasteAsPlainText(_ sender: Any?) {
        if Sender.inFlight { DebugLog.add("send: ⌘V reached Munja during a send; ignored"); return }
        // A screenshot, an image or files from Finder become chips.
        if !hasMarkedText(), editor?.insertAttachments(from: .general) == true { return }
        super.pasteAsPlainText(sender)
    }

    // MARK: Drops: files, promised files and images become chips.

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        super.acceptableDragTypes + Attachments.dragTypes
    }
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.readablePasteboardTypes + Attachments.dragTypes
    }

    private var dragHasAttachments = false

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let op = super.draggingEntered(sender)
        dragHasAttachments = Attachments.canRead(sender.draggingPasteboard)
        if dragHasAttachments { editor?.dropTargeted(true); return .copy }
        return op
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let op = super.draggingUpdated(sender)
        return dragHasAttachments ? .copy : op
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        super.draggingExited(sender)
        if dragHasAttachments { editor?.dropTargeted(false) }
        dragHasAttachments = false
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        super.draggingEnded(sender)
        if dragHasAttachments { editor?.dropTargeted(false) }
        dragHasAttachments = false
    }

    /// NSTextView moves the selection to the drop point, then reads the
    /// pasteboard through here.
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if pboard.name != .general, editor?.insertAttachments(from: pboard) == true {
            editor?.dropTargeted(false)
            editor?.didAcceptDrop()
            return true
        }
        return super.readSelection(from: pboard, type: type)
    }

    /// Copy, cut and drag out: chips leave as their paths.
    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard let editor, editor.selectionHasChips else { return super.writeSelection(to: pboard, types: types) }
        pboard.clearContents()
        return pboard.setString(editor.serialized(selectedRange()), forType: .string)
    }
}
