import AppKit

/// What a format bar button does. The same actions have shortcuts.
enum FormatAction: CaseIterable {
    case bold, italic, strike, code, link
    case h1, h2, h3
    case bullet, numbered, task, quote, codeBlock

    var symbol: String? {
        switch self {
        case .bold: return "bold"
        case .italic: return "italic"
        case .strike: return "strikethrough"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .link: return "link"
        case .bullet: return "list.bullet"
        case .numbered: return "list.number"
        case .task: return "checklist"
        case .quote: return "text.quote"
        case .codeBlock: return "curlybraces"
        case .h1, .h2, .h3: return nil
        }
    }

    var heading: Int? {
        switch self { case .h1: return 1; case .h2: return 2; case .h3: return 3; default: return nil }
    }

    var help: String {
        switch self {
        case .bold: return "Bold  ⌘B"
        case .italic: return "Italic  ⌘I"
        case .strike: return "Strikethrough  ⇧⌘X"
        case .code: return "Code  ⌘E"
        case .link: return "Link  ⌘K"
        case .h1: return "Heading 1  ⌘1"
        case .h2: return "Heading 2  ⌘2"
        case .h3: return "Heading 3  ⌘3"
        case .bullet: return "Bulleted list  ⇧⌘8"
        case .numbered: return "Numbered list  ⇧⌘7"
        case .task: return "Checklist  ⇧⌘9"
        case .quote: return "Quote  ⇧⌘."
        case .codeBlock: return "Code block  ⇧⌘E"
        }
    }

    static let groups: [[FormatAction]] = [[.bold, .italic, .strike, .code, .link], [.h1, .h2, .h3],
                                           [.bullet, .numbered, .task, .quote, .codeBlock]]
    /// A narrow panel keeps the inline group and the two lists.
    static let compactGroups: [[FormatAction]] = [[.bold, .italic, .strike, .code, .link], [.bullet, .numbered]]
}

/// A full-size layer over the panel that holds the format bar. Clicks pass
/// through it everywhere except on the bar.
final class FormatOverlay: NSView {
    let bar = FormatBar()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        addSubview(bar)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bar.isShown else { return nil }
        let v = super.hitTest(point)
        return v === self ? nil : v
    }

    override var mouseDownCanMoveWindow: Bool { false }

    /// A resize moves the text under the bar: let it go until the next selection.
    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { bar.hide(animated: false) }
        super.setFrameSize(newSize)
    }
}

/// The bar that floats over selected text: inline styles, headings, lists.
/// Drawn in one view (no controls), so it never takes focus from the text.
final class FormatBar: NSView, NSViewToolTipOwner {
    var perform: ((FormatAction) -> Void)?
    var active: Set<FormatAction> = [] { didSet { if active != oldValue { needsDisplay = true } } }
    private(set) var compact = false

    private var items: [(action: FormatAction, rect: NSRect)] = []
    private var separators: [CGFloat] = []
    private var hover: FormatAction? { didSet { if hover != oldValue { needsDisplay = true } } }
    private var pressed: FormatAction? { didSet { if pressed != oldValue { needsDisplay = true } } }
    private var generation = 0
    private(set) var isShown = false

    static let height: CGFloat = 34
    private static let item: CGFloat = 28, pad: CGFloat = 3, sep: CGFloat = 9, radius: CGFloat = 10

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        isHidden = true
        alphaValue = 0
        layout(compact: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The width the full bar needs.
    static var fullWidth: CGFloat { width(groups: FormatAction.groups) }

    private static func width(groups: [[FormatAction]]) -> CGFloat {
        let n = groups.reduce(0) { $0 + $1.count }
        return 2 * pad + CGFloat(n) * item + CGFloat(groups.count - 1) * sep
    }

    /// Lay the buttons out; returns the bar's size.
    @discardableResult
    func layout(compact: Bool) -> NSSize {
        if compact == self.compact, !items.isEmpty { return frame.size }
        self.compact = compact
        let groups = compact ? FormatAction.compactGroups : FormatAction.groups
        items = []
        separators = []
        var x = FormatBar.pad
        let y = ((FormatBar.height - FormatBar.item) / 2).rounded()
        for (g, group) in groups.enumerated() {
            if g > 0 {
                separators.append(x + (FormatBar.sep / 2).rounded(.down))
                x += FormatBar.sep
            }
            for a in group {
                items.append((a, NSRect(x: x, y: y, width: FormatBar.item, height: FormatBar.item)))
                x += FormatBar.item
            }
        }
        let size = NSSize(width: FormatBar.width(groups: groups), height: FormatBar.height)
        setFrameSize(size)
        layer?.shadowPath = CGPath(roundedRect: NSRect(origin: .zero, size: size), cornerWidth: FormatBar.radius,
                                   cornerHeight: FormatBar.radius, transform: nil)
        removeAllToolTips()
        for i in items { addToolTip(i.rect, owner: self, userData: nil) }
        needsDisplay = true
        return size
    }

    // MARK: Showing

    /// Fade in with a short rise at `origin`, or glide there if already shown
    /// (or jump, while scrolling).
    func show(at origin: NSPoint, glide: Bool = true) {
        generation += 1
        if isShown, !glide {
            setFrameOrigin(origin)
            alphaValue = 1
            return
        }
        if isShown {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.1
                ctx.allowsImplicitAnimation = true
                animator().setFrameOrigin(origin)
                animator().alphaValue = 1
            }
            return
        }
        isShown = true
        applyShadow()
        hover = nil
        pressed = nil
        isHidden = false
        alphaValue = 0
        setFrameOrigin(NSPoint(x: origin.x, y: origin.y - 4))
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
            ctx.allowsImplicitAnimation = true
            animator().alphaValue = 1
            animator().setFrameOrigin(origin)
        }
    }

    func hide(animated: Bool) {
        guard isShown else { return }
        isShown = false
        generation += 1
        let g = generation
        hover = nil
        pressed = nil
        guard animated else { alphaValue = 0; isHidden = true; return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.09
            ctx.allowsImplicitAnimation = true
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.generation == g else { return }
            self.isHidden = true
        })
    }

    private func applyShadow() {
        guard let layer else { return }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = dark ? 0.5 : 0.2
        layer.shadowRadius = dark ? 12 : 10
        layer.shadowOffset = CGSize(width: 0, height: -3)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let px = 1 / (window?.backingScaleFactor ?? 2)
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: px / 2, dy: px / 2),
                                 xRadius: FormatBar.radius, yRadius: FormatBar.radius)
        Palette.raised.setFill()
        shape.fill()
        Palette.raisedEdge.setStroke()
        shape.lineWidth = px
        shape.stroke()

        Palette.raisedEdge.setFill()
        for x in separators {
            NSRect(x: x, y: ((bounds.height - 16) / 2).rounded(), width: px, height: 16).fill()
        }
        for (a, r) in items {
            let on = active.contains(a)
            if on || a == hover || a == pressed {
                let fill: NSColor
                if on { fill = Palette.accent.withAlphaComponent(a == pressed ? 0.26 : 0.18) }
                else { fill = Palette.text.withAlphaComponent(a == pressed ? 0.15 : 0.08) }
                fill.setFill()
                NSBezierPath(roundedRect: r.insetBy(dx: 1, dy: 1), xRadius: 6.5, yRadius: 6.5).fill()
            }
            let color = (on ? Palette.accent : Palette.text).usingColorSpace(.sRGB) ?? .white
            if let n = a.heading {
                drawHeading(n, in: r, color: color)
            } else if let name = a.symbol {
                let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
                if let img = NSImage(systemSymbolName: name, accessibilityDescription: a.help)?.withSymbolConfiguration(cfg) {
                    let s = img.size
                    let scale = window?.backingScaleFactor ?? 2
                    let o = NSPoint(x: ((r.midX - s.width / 2) * scale).rounded() / scale,
                                    y: ((r.midY - s.height / 2) * scale).rounded() / scale)
                    img.draw(in: NSRect(origin: o, size: s))
                }
            }
        }
    }

    private func drawHeading(_ n: Int, in r: NSRect, color: NSColor) {
        let s = NSMutableAttributedString(string: "H", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: color])
        s.append(NSAttributedString(string: "\(n)", attributes: [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .bold), .foregroundColor: color, .baselineOffset: -0.5]))
        let size = s.size()
        let scale = window?.backingScaleFactor ?? 2
        s.draw(at: NSPoint(x: ((r.midX - size.width / 2) * scale).rounded() / scale,
                           y: ((r.midY - size.height / 2) * scale).rounded() / scale))
    }

    // MARK: Mouse

    private func action(at p: NSPoint) -> FormatAction? { items.first { $0.rect.contains(p) }?.action }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate,
                                                              .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { hover = action(at: convert(event.locationInWindow, from: nil)) }
    override func mouseEntered(with event: NSEvent) { hover = action(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { hover = nil }
    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }

    override func mouseDown(with event: NSEvent) {
        pressed = action(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        let a = action(at: convert(event.locationInWindow, from: nil))
        hover = a
    }

    override func mouseUp(with event: NSEvent) {
        let a = action(at: convert(event.locationInWindow, from: nil))
        let p = pressed
        pressed = nil
        if let p, p == a { perform?(p) }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        action(at: point)?.help ?? ""
    }

    #if MUNJA_CONTROL
    func debugHover(_ a: FormatAction?) { hover = a }

    var debugState: [String: Any] {
        ["shown": isShown, "compact": compact,
         "frame": [frame.minX, frame.minY, frame.width, frame.height].map { Double($0) },
         "active": items.filter { active.contains($0.action) }.map { "\($0.action)" }]
    }
    #endif
}

// MARK: The editor's side: when the bar shows, where, and what it does.

extension TextKit2Editor {
    var overlay: NSView { formatOverlay }

    func perform(_ a: FormatAction) {
        formatting = true
        switch a {
        case .bold: toggleWrap("**")
        case .italic: toggleWrap("*")
        case .strike: toggleWrap("~~")
        case .code: toggleCode()
        case .link: toggleLink()
        case .h1: toggleLine(.heading(1))
        case .h2: toggleLine(.heading(2))
        case .h3: toggleLine(.heading(3))
        case .bullet: toggleLine(.bullet)
        case .numbered: toggleLine(.numbered)
        case .task: toggleLine(.task)
        case .quote: toggleLine(.quote)
        case .codeBlock: toggleCodeBlock()
        }
        formatting = false
        if formatOverlay.bar.isShown { placeBar() }
    }

    /// Every selection change. The bar shows for a selection made with the
    /// mouse (on release) or the keyboard (once it settles), not for ⌘A, and
    /// goes away as soon as the selection does.
    func selectionChangedForBar() {
        barToken &+= 1
        let bar = formatOverlay.bar
        let sel = textView.selectedRange()
        if sel.length == 0 || selectingAll || textView.hasMarkedText() {
            bar.hide(animated: true)
            return
        }
        if formatting || mouseSelecting { return }
        if bar.isShown { placeBar(); return }
        let token = barToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.barToken == token else { return }
            self.placeBar()
        }
    }

    func mouseSelectionEnded() {
        guard textView.selectedRange().length > 0 else { return }
        placeBar()
    }

    func hideBar(animated: Bool) { formatOverlay.bar.hide(animated: animated) }

    /// Put the bar above the selection's first visible line, centred on it, or
    /// below the selection when there's no room above. Hides it when no part
    /// of the selection is on screen.
    func placeBar(glide: Bool = true) {
        let bar = formatOverlay.bar
        let sel = textView.selectedRange()
        guard sel.length > 0, textView.window != nil, let box = selectionBox() else { bar.hide(animated: true); return }
        let bounds = formatOverlay.bounds
        let size = bar.layout(compact: bounds.width < FormatBar.fullWidth + 16)
        let area = formatOverlay.convert(scrollView.bounds, from: scrollView)
        let gap: CGFloat = 6
        var x = (box.top.midX - size.width / 2).rounded()
        x = min(max(x, 8), bounds.width - size.width - 8)
        var y = min(box.top.maxY, area.maxY) + gap
        if y + size.height > bounds.height - 4 {
            y = max(box.all.minY, area.minY) - gap - size.height
        }
        y = min(max(y, 4), bounds.height - size.height - 4).rounded()
        bar.active = activeFormats()
        bar.show(at: NSPoint(x: x, y: y), glide: glide)
    }

    /// The selection's first visible line and its whole visible extent, in
    /// overlay coordinates.
    private func selectionBox() -> (top: NSRect, all: NSRect)? {
        guard let tlm = textView.textLayoutManager, let tcm = tlm.textContentManager else { return nil }
        let sel = textView.selectedRange()
        guard let start = tcm.location(tcm.documentRange.location, offsetBy: sel.location),
              let end = tcm.location(start, offsetBy: sel.length),
              var range = NSTextRange(location: start, end: end) else { return nil }
        // Measure only what is laid out on screen; a long selection is anchored where it is visible.
        if let viewport = tlm.textViewportLayoutController.viewportRange {
            guard let visible = range.intersection(viewport), !visible.isEmpty else { return nil }
            range = visible
        }
        var rects: [CGRect] = []
        tlm.enumerateTextSegments(in: range, type: .selection, options: [.rangeNotRequired]) { _, frame, _, _ in
            if frame.width > 0.5 { rects.append(frame) }
            return true
        }
        guard !rects.isEmpty else { return nil }
        let o = textView.textContainerOrigin
        let rs = rects.map { $0.offsetBy(dx: o.x, dy: o.y) }
        let minY = rs.map(\.minY).min()!
        let topLine = rs.filter { $0.minY < minY + 2 }.reduce(CGRect.null) { $0.union($1) }
        let all = rs.reduce(CGRect.null) { $0.union($1) }
        let visible = formatOverlay.convert(scrollView.bounds, from: scrollView)
        let allO = formatOverlay.convert(all, from: textView)
        guard allO.intersects(visible) else { return nil }
        return (formatOverlay.convert(topLine, from: textView), allO)
    }

    func activeFormats() -> Set<FormatAction> {
        var s = Set<FormatAction>()
        let sel = textView.selectedRange()
        if isWrapped("**") { s.insert(.bold) }
        if isWrapped("*") { s.insert(.italic) }
        if isWrapped("~~") { s.insert(.strike) }
        if isWrapped("`") { s.insert(.code) }
        if linkAround(sel) != nil { s.insert(.link) }
        if linesHave(.heading(1)) { s.insert(.h1) }
        if linesHave(.heading(2)) { s.insert(.h2) }
        if linesHave(.heading(3)) { s.insert(.h3) }
        if linesHave(.bullet) { s.insert(.bullet) }
        if linesHave(.numbered) { s.insert(.numbered) }
        if linesHave(.task) { s.insert(.task) }
        if linesHave(.quote) { s.insert(.quote) }
        if enclosingFence(at: sel.location) != nil { s.insert(.codeBlock) }
        return s
    }

    /// Whether a point (window coordinates) is on the bar: the text view keeps
    /// the arrow cursor there.
    func barContains(windowPoint p: NSPoint) -> Bool {
        let bar = formatOverlay.bar
        return bar.isShown && bar.frame.contains(formatOverlay.convert(p, from: nil))
    }

    @objc func clipViewScrolled(_ note: Notification) {
        if formatOverlay.bar.isShown { placeBar(glide: false) }
    }
}
