import AppKit

/// The panel's content: the editor and a footer naming the target, nothing
/// above the text. An invisible strip along the top edge (and the footer) drags
/// the window. Laid out by hand in resizeSubviews, so a live resize step costs a
/// few frame assignments plus the text relayout.
final class PanelRootView: NSView {
    /// Height of the invisible drag strip above the text.
    static let topStrip: CGFloat = 12
    static let footerHeight: CGFloat = 30

    private let dragStrip = DragHandle()
    let footer = ChromeBar()
    /// Glass looks: the window server blurs what is behind the panel.
    private let material: NSVisualEffectView = {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active          // stays glassy while another app is active
        v.isHidden = true
        return v
    }()
    /// Over light windows the blur alone turns mid-grey; a dark tint keeps the
    /// glass dark and the text readable.
    private let tint: NSView = {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = Palette.rgb(0x0B0D11, 0.58).cgColor
        v.isHidden = true
        return v
    }()
    /// macOS 26 Liquid Glass, for glass looks (created on first use).
    private var liquid: NSView?
    /// A faint top-lit gradient behind the text (solid looks), dithered.
    private let backdrop: GradientView = {
        let v = GradientView(grain: true)
        v.gradient.startPoint = CGPoint(x: 0.5, y: 0)   // bottom (layer y grows upward)
        v.gradient.endPoint = CGPoint(x: 0.5, y: 1)     // top
        v.isHidden = true
        return v
    }()
    /// A 1 px lit rim along the top edge, fading out toward the corners.
    private let rim: GradientView = {
        let v = GradientView(grain: false)
        v.gradient.startPoint = CGPoint(x: 0, y: 0.5)
        v.gradient.endPoint = CGPoint(x: 1, y: 0.5)
        v.gradient.locations = [0, 0.5, 1]
        v.isHidden = true
        return v
    }()
    private var look: Look = Look.current
    /// An accent ring while files or an image are dragged over the panel.
    private let dropRing: NSView = {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.borderWidth = 2
        v.alphaValue = 0
        return v
    }()
    /// Signal look: a 2 pt line of accent along the top edge, lit while focused.
    private let edge: NSView = {
        let v = NSView()
        v.wantsLayer = true
        v.isHidden = true
        return v
    }()
    private var active = false
    private let editor: EditorSurface
    /// The save sheet (⌘S) and the picker (⌘P), over everything.
    let sheet = SaveSheet()
    let picker = PickerSheet()
    /// ⌘U: where the subscriptions stand.
    let usage = UsageSheet()
    var typography: Typography { didSet { resizeSubviews(withOldSize: bounds.size) } }

    init(editor: EditorSurface, typography: Typography) {
        self.editor = editor
        self.typography = typography
        super.init(frame: NSRect(x: 0, y: 0, width: 560, height: 380))
        wantsLayer = true
        autoresizesSubviews = true
        addSubview(material)
        addSubview(tint)
        addSubview(backdrop)
        addSubview(editor.view)
        addSubview(dragStrip)
        addSubview(footer)
        addSubview(edge)
        addSubview(rim)
        addSubview(dropRing)
        addSubview(editor.overlay)
        addSubview(sheet)
        addSubview(picker)
        addSubview(usage)
        resizeSubviews(withOldSize: bounds.size)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        let b = bounds
        material.frame = b
        tint.frame = b
        liquid?.frame = b
        backdrop.frame = b
        edge.frame = NSRect(x: 0, y: b.height - 2, width: b.width, height: 2)
        let px = 1 / (window?.backingScaleFactor ?? 2)
        rim.frame = NSRect(x: 0, y: b.height - px, width: b.width, height: px)
        dropRing.frame = b
        editor.overlay.frame = b
        sheet.frame = b
        picker.frame = b
        usage.frame = b
        dropRing.layer?.cornerRadius = PanelRootView.windowCornerRadius
        let top = PanelRootView.topStrip, fh = PanelRootView.footerHeight
        dragStrip.frame = NSRect(x: 0, y: b.height - top, width: b.width, height: top)
        footer.frame = NSRect(x: 0, y: 0, width: b.width, height: fh)
        editor.view.frame = NSRect(x: 0, y: fh, width: b.width, height: max(0, b.height - top - fh))
        // Padding narrows with the window; past the comfortable measure the
        // column stays centred instead of growing.
        let pad: CGFloat = b.width < 300 ? 14 : (b.width < 420 ? 18 : 22)
        let inset = max(pad, (b.width - typography.maxMeasure) / 2)
        editor.setHorizontalInset(inset)
        footer.compact = b.width < 330
    }

    func setActive(_ active: Bool) {
        self.active = active
        footer.alphaValue = active ? 1 : 0.55
        edge.alphaValue = active ? 1 : 0.22
    }

    func apply(_ look: Look) {
        self.look = look
        var usesLiquid = false
        if look.glass, #available(macOS 26.0, *) {
            let g: NSGlassEffectView
            if let existing = liquid as? NSGlassEffectView { g = existing } else {
                g = NSGlassEffectView()
                g.style = .regular
                addSubview(g, positioned: .below, relativeTo: material)
                liquid = g
            }
            g.cornerRadius = PanelRootView.windowCornerRadius
            // Tuning knobs while the look is being designed (defaults GlassTint / GlassStyle).
            let d = UserDefaults.standard
            let tint = d.object(forKey: "GlassTint") as? Double ?? (d.string(forKey: "GlassTint").flatMap(Double.init) ?? 0.32)
            g.tintColor = tint > 0 ? Palette.rgb(0x07090D, CGFloat(tint)) : nil
            g.style = d.string(forKey: "GlassStyle") == "clear" ? .clear : .regular
            g.frame = bounds
            usesLiquid = true
        }
        liquid?.isHidden = !usesLiquid
        material.isHidden = !(look.glass && !usesLiquid)
        tint.isHidden = !(look.glass && !usesLiquid)
        edge.isHidden = look.edge == .none

        let appearance = window?.effectiveAppearance ?? NSApp.effectiveAppearance
        let c = look.colors(dark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        if let top = c.backgroundTop, !look.glass {
            backdrop.gradient.colors = [Palette.rgb(c.background).cgColor, Palette.rgb(top).cgColor]
            backdrop.isHidden = false
        } else {
            backdrop.isHidden = true
        }
        if c.rim > 0 {
            rim.gradient.colors = [Palette.rgb(0xFFFFFF, 0).cgColor, Palette.rgb(0xFFFFFF, c.rim).cgColor,
                                   Palette.rgb(0xFFFFFF, 0).cgColor]
            rim.isHidden = false
        } else {
            rim.isHidden = true
        }
        var accent: CGColor?, chip: CGColor?, border: CGColor?
        appearance.performAsCurrentDrawingAppearance {
            accent = Palette.accent.cgColor
            chip = Palette.chipFill.cgColor
            border = Palette.hairline.cgColor
        }
        edge.layer?.backgroundColor = accent
        edge.alphaValue = active ? 1 : 0.22
        footer.setChip(look.chip, fill: chip, border: border)
        sheet.lookChanged()
        picker.lookChanged()
        usage.lookChanged()
        needsDisplay = true
    }

    func setDropTargeted(_ on: Bool) {
        var c: CGColor?
        (window?.effectiveAppearance ?? NSApp.effectiveAppearance).performAsCurrentDrawingAppearance { c = Palette.accent.cgColor }
        dropRing.layer?.borderColor = c
        dropRing.layer?.backgroundColor = c?.copy(alpha: 0.05)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = on ? 0.12 : 0.18
            dropRing.animator().alphaValue = on ? 1 : 0
        }
    }

    /// Titled windows on macOS 26 have larger corners than before.
    static var windowCornerRadius: CGFloat {
        if #available(macOS 26.0, *) { return 16 }
        return 10
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        apply(look)
    }
}

/// A one-line bar of quiet labels. The footer doubles as the window's drag handle.
final class ChromeBar: DragHandle {
    let left = ChromeBar.label()
    let right = ChromeBar.label()
    /// The footer's target capsule, drawn behind the left label.
    private let chip: NSView = {
        let v = NSView()
        v.wantsLayer = true
        v.isHidden = true
        return v
    }()
    private var chipEnabled = false
    var compact = false { didSet { if compact != oldValue { right.isHidden = compact; needsLayout = true; layoutLabels() } } }

    init() {
        super.init(frame: .zero)
        addSubview(chip)
        addSubview(left)
        addSubview(right)
        right.alignment = .right
    }

    required init?(coder: NSCoder) { fatalError() }

    static func label() -> NSTextField {
        let l = NSTextField(labelWithString: "")
        l.font = ChromeFont.label
        l.textColor = Palette.mute
        l.lineBreakMode = .byTruncatingTail
        l.maximumNumberOfLines = 1
        l.cell?.truncatesLastVisibleLine = true
        return l
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) { layoutLabels() }

    private func layoutLabels() {
        let b = bounds
        let h: CGFloat = 15
        let y = ((b.height - h) / 2).rounded()
        let rightW = compact ? 0 : min(ceil(right.attributedStringValue.size().width) + 6, b.width * 0.5)
        right.frame = NSRect(x: b.width - 14 - rightW, y: y, width: rightW, height: h)
        let leftMax = b.width - 28 - (rightW > 0 ? rightW + 10 : 0)
        left.frame = NSRect(x: 14, y: y, width: max(0, leftMax), height: h)
        let text = left.attributedStringValue
        if chipEnabled, !isToasting, text.length > 0 {
            let w = min(ceil(text.size().width) + 2, leftMax)
            chip.frame = NSRect(x: 7, y: y - 4, width: w + 14, height: h + 8)
            chip.layer?.cornerRadius = (h + 8) / 2
            chip.isHidden = false
        } else {
            chip.isHidden = true
        }
    }

    func setChip(_ on: Bool, fill: CGColor?, border: CGColor?) {
        chipEnabled = on
        chip.layer?.backgroundColor = fill
        chip.layer?.borderColor = border
        chip.layer?.borderWidth = 1 / (window?.backingScaleFactor ?? 2)
        layoutLabels()
    }

    private var resting: NSAttributedString?
    private var toastToken = 0

    func set(left l: NSAttributedString?, right r: String?) {
        if let l {
            resting = l
            if toastToken == 0 || !isToasting { left.attributedStringValue = l }
        }
        if let r { right.stringValue = r }
        layoutLabels()
    }

    private var isToasting = false

    /// A tiny confirmation in place of the left label; no dialogs.
    func toast(_ message: String, seconds: Double = 2.5) {
        toastToken += 1
        let token = toastToken
        isToasting = true
        chip.isHidden = true
        left.attributedStringValue = NSAttributedString(string: message, attributes: [.font: ChromeFont.label, .foregroundColor: Palette.toast])
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.toastToken == token else { return }
            self.isToasting = false
            if let r = self.resting { self.left.attributedStringValue = r }
            self.layoutLabels()
        }
    }

    /// End the toast showing now (it offered something that no longer works).
    func endToast() {
        guard isToasting else { return }
        toastToken += 1
        isToasting = false
        if let r = resting { left.attributedStringValue = r }
        layoutLabels()
    }

    /// Redraw the labels after a look change (their colors resolve at draw time).
    func refresh() {
        for l in [left, right] {
            l.textColor = Palette.mute
            l.needsDisplay = true
        }
        if let r = resting, !isToasting { left.attributedStringValue = NSAttributedString(attributedString: r) }
    }
}

/// Where the panel is grabbed to move it: its top edge (invisible, above the
/// text) and its footer, over the draft and over ⌘P, ⌘J and ⌘U. The pointer
/// there is an open hand, so it's plain that a drag there moves the panel
/// (its edges resize it; the text takes a caret). The window server moves it.
class DragHandle: NSView {
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Set as the mouse moves: cursorUpdate comes only to a key window or an
    // active app, and Munja is never active and its panel isn't always key.
    private var handArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let handArea { removeTrackingArea(handArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        handArea = area
    }
    override func mouseEntered(with event: NSEvent) { NSCursor.openHand.set() }
    override func mouseMoved(with event: NSEvent) { NSCursor.openHand.set() }
    override func mouseExited(with event: NSEvent) { NSCursor.arrow.set() }
}

/// A view backed by a CAGradientLayer. It is layer-*backed* (AppKit owns the
/// layer and suppresses implicit animations), so during a live resize the
/// gradient tracks the window frame for frame instead of easing after it.
final class GradientView: NSView {
    private let grain: CALayer?

    init(grain: Bool) {
        if grain {
            // A gradient this subtle spans only ~10 levels per channel, so it
            // bands. A fixed tile of white specks adding 0 to 2 levels breaks
            // the bands up without reading as texture.
            let g = CALayer()
            g.backgroundColor = GradientView.grainTile.map { NSColor(patternImage: $0).cgColor }
            g.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "contents": NSNull()]
            self.grain = g
        } else {
            self.grain = nil
        }
        super.init(frame: .zero)
        wantsLayer = true
        if let g = self.grain { layer?.addSublayer(g) }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer { CAGradientLayer() }
    var gradient: CAGradientLayer { layer as! CAGradientLayer }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        grain?.frame = bounds
        CATransaction.commit()
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        needsLayout = true
    }

    private static let grainTile: NSImage? = {
        let n = 96
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: n * 4, bitsPerPixel: 32),
              let p = rep.bitmapData else { return nil }
        var seed: UInt32 = 0x9E3779B9
        for i in 0..<(n * n) {
            seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
            let a = UInt8(seed % 3)            // 0, 1 or 2 out of 255: invisible as texture
            p[i * 4 + 0] = a; p[i * 4 + 1] = a; p[i * 4 + 2] = a; p[i * 4 + 3] = a   // premultiplied white
        }
        let img = NSImage(size: NSSize(width: n / 2, height: n / 2))   // 2× tile
        img.addRepresentation(rep)
        return img
    }()
}
