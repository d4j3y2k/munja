import AppKit

/// One set of colors, for one appearance.
struct Colors {
    var background: UInt32
    var text: UInt32
    var strong: UInt32
    var mute: UInt32
    var dim: UInt32
    var accent: UInt32
    var selectionAlpha: CGFloat
    var hairline: (UInt32, CGFloat)
    var codeBackground: (UInt32, CGFloat)
    var codeText: UInt32
    /// Top color of a faint vertical gradient (bottom is `background`); nil is flat.
    var backgroundTop: UInt32? = nil
    /// Strength of the 1 px lit rim along the top edge (0 for none).
    var rim: CGFloat = 0
    /// The target capsule in the footer.
    var chipFill: (UInt32, CGFloat) = (0xFFFFFF, 0)
}

/// A look: colors for dark and light, the writing face and one signature
/// detail. All system fonts; nothing loads at runtime. Looks switch live
/// (⌘⌥T cycles them).
struct Look: Equatable {
    enum Face: Equatable { case sans, serif, rounded }
    enum Edge: Equatable { case none, top }

    let id: String
    let name: String
    let dark: Colors
    let light: Colors
    let face: Face
    let bodySize: CGFloat
    let lineHeight: CGFloat
    /// Translucent panel (NSVisualEffectView) instead of a solid background.
    let glass: Bool
    /// A 2 pt line of accent along the top edge, lit while Munja has focus.
    let edge: Edge
    /// A small accent dot before the header title, lit while focused.
    let dot: Bool
    /// Ignore the system appearance (the card is always light, glass always dark).
    let forced: NSAppearance.Name?
    /// The footer names the target inside a small capsule.
    var chip: Bool = false

    static func == (a: Look, b: Look) -> Bool { a.id == b.id }

    func colors(dark isDark: Bool) -> Colors {
        if let forced { return forced == .darkAqua ? dark : light }
        return isDark ? dark : light
    }

    // MARK: The looks

    /// Milestone 1's look, made more premium: a deep blue-black with a faint
    /// top-lit gradient, a lit rim along the top edge, the target in a capsule.
    static let classic = Look(
        id: "classic", name: "Classic",
        dark: Colors(background: 0x131418, text: 0xE7E8EC, strong: 0xFFFFFF, mute: 0x8C919B, dim: 0x545964,
                     accent: 0x86A8FF, selectionAlpha: 0.28, hairline: (0xFFFFFF, 0.08),
                     codeBackground: (0xFFFFFF, 0.055), codeText: 0xD9DEEA,
                     backgroundTop: 0x1D1F25, rim: 0.16, chipFill: (0xFFFFFF, 0.06)),
        light: Colors(background: 0xF4F5F7, text: 0x1B1D21, strong: 0x000000, mute: 0x6A6F78, dim: 0xAAAEB5,
                      accent: 0x2F62E0, selectionAlpha: 0.20, hairline: (0x000000, 0.08),
                      codeBackground: (0x000000, 0.045), codeText: 0x262A33,
                      backgroundTop: 0xFFFFFF, rim: 0.9, chipFill: (0x000000, 0.045)),
        face: .sans, bodySize: 14.5, lineHeight: 23, glass: false, edge: .none, dot: false, forced: nil, chip: true)

    /// Near-black and grey, with one hot signal-orange: caret, markers, the
    /// target, and a lit edge while focused.
    static let signal = Look(
        id: "signal", name: "Signal",
        dark: Colors(background: 0x111214, text: 0xE6E6E8, strong: 0xFFFFFF, mute: 0x8A8D94, dim: 0x50535B,
                     accent: 0xFF6B3D, selectionAlpha: 0.28, hairline: (0xFFFFFF, 0.06),
                     codeBackground: (0xFFFFFF, 0.055), codeText: 0xF0D9CF),
        light: Colors(background: 0xFBFBFA, text: 0x1A1B1E, strong: 0x000000, mute: 0x6B6F77, dim: 0xB3B6BC,
                      accent: 0xE8501F, selectionAlpha: 0.18, hairline: (0x000000, 0.08),
                      codeBackground: (0x000000, 0.045), codeText: 0x5A2A18),
        face: .sans, bodySize: 14.5, lineHeight: 23, glass: false, edge: .top, dot: true, forced: nil)

    /// A writing desk: warm charcoal, ivory text, New York (the system serif).
    static let paper = Look(
        id: "paper", name: "Paper",
        dark: Colors(background: 0x1B1A18, text: 0xE9E3D8, strong: 0xFFF8EC, mute: 0x958D80, dim: 0x5F584E,
                     accent: 0xE2A256, selectionAlpha: 0.26, hairline: (0xFFFFFF, 0.06),
                     codeBackground: (0xFFFFFF, 0.05), codeText: 0xDCCFB8),
        light: Colors(background: 0xF7F3EA, text: 0x2A2620, strong: 0x000000, mute: 0x7A7266, dim: 0xB8AE9E,
                      accent: 0xB0661C, selectionAlpha: 0.20, hairline: (0x000000, 0.08),
                      codeBackground: (0x000000, 0.045), codeText: 0x4A3B26),
        face: .serif, bodySize: 15.5, lineHeight: 25, glass: false, edge: .none, dot: false, forced: nil)

    /// Dark Liquid Glass (macOS 26) over whatever is behind it, rounded SF, a
    /// mint accent. Older systems get a tinted blur instead.
    static let glass = Look(
        id: "glass", name: "Glass",
        dark: Colors(background: 0x000000, text: 0xF4F6F8, strong: 0xFFFFFF, mute: 0xB4BCC6, dim: 0x7A838F,
                     accent: 0x6FF0DC, selectionAlpha: 0.30, hairline: (0xFFFFFF, 0.14),
                     codeBackground: (0xFFFFFF, 0.09), codeText: 0xD8FBF5, chipFill: (0xFFFFFF, 0.10)),
        light: Colors(background: 0x000000, text: 0xF4F6F8, strong: 0xFFFFFF, mute: 0xB4BCC6, dim: 0x7A838F,
                      accent: 0x6FF0DC, selectionAlpha: 0.30, hairline: (0xFFFFFF, 0.14),
                      codeBackground: (0xFFFFFF, 0.09), codeText: 0xD8FBF5, chipFill: (0xFFFFFF, 0.10)),
        face: .rounded, bodySize: 14.5, lineHeight: 23, glass: true, edge: .none, dot: false, forced: .darkAqua, chip: true)

    /// A light card that stands out against dark terminals without glaring:
    /// warm light grey rather than white, cobalt accent.
    static let card = Look(
        id: "card", name: "Card",
        dark: Colors(background: 0xD3D1CB, text: 0x18191C, strong: 0x000000, mute: 0x5C5F66, dim: 0x96999F,
                     accent: 0x2F48C8, selectionAlpha: 0.20, hairline: (0x000000, 0.12),
                     codeBackground: (0x000000, 0.06), codeText: 0x1F2240,
                     backgroundTop: 0xDAD8D3, rim: 0.45, chipFill: (0x000000, 0.06)),
        light: Colors(background: 0xD3D1CB, text: 0x18191C, strong: 0x000000, mute: 0x5C5F66, dim: 0x96999F,
                      accent: 0x2F48C8, selectionAlpha: 0.20, hairline: (0x000000, 0.12),
                      codeBackground: (0x000000, 0.06), codeText: 0x1F2240,
                      backgroundTop: 0xDAD8D3, rim: 0.45, chipFill: (0x000000, 0.06)),
        face: .sans, bodySize: 14.5, lineHeight: 23, glass: false, edge: .none, dot: false, forced: .aqua, chip: true)

    /// The cycle ⌘⌥T goes through (Signal and Paper were tried and set aside).
    static let all: [Look] = [.classic, .glass, .card]
    static func named(_ id: String?) -> Look { all.first { $0.id == id } ?? .classic }

    /// The look every dynamic color resolves against. Main thread only.
    static var current: Look = .classic
}

/// Colors resolve per appearance and per the current look, at draw time, so a
/// look switch is a redraw, not a rebuild.
enum Palette {
    static func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                 green: CGFloat((hex >> 8) & 0xff) / 255,
                 blue: CGFloat(hex & 0xff) / 255,
                 alpha: alpha)
    }

    /// A new color object, for views that only redraw when handed a different
    /// one (the caret).
    static func fresh(_ pick: @escaping (Colors) -> NSColor) -> NSColor { dynamic(pick) }

    private static func dynamic(_ pick: @escaping (Colors) -> NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return pick(Look.current.colors(dark: isDark))
        }
    }

    static let background = dynamic { rgb($0.background) }
    static let text       = dynamic { rgb($0.text) }
    static let strong     = dynamic { rgb($0.strong) }
    static let mute       = dynamic { rgb($0.mute) }
    static let dim        = dynamic { rgb($0.dim) }
    static let accent     = dynamic { rgb($0.accent) }
    static let selection  = dynamic { rgb($0.accent, $0.selectionAlpha) }
    static let hairline   = dynamic { rgb($0.hairline.0, $0.hairline.1) }
    static let codeBackground = dynamic { rgb($0.codeBackground.0, $0.codeBackground.1) }
    static let codeText   = dynamic { rgb($0.codeText) }
    static let chipFill   = dynamic { rgb($0.chipFill.0, $0.chipFill.1) }
    static let toast      = dynamic { rgb($0.text) }
    /// A surface raised above the page (the format bar): lighter than the
    /// background on dark looks, nearly white on light ones.
    static let raised     = dynamic { c in
        let dark = luminance(c.background) < 0.5
        return mix(c.background, 0xFFFFFF, dark ? 0.085 : 0.62)
    }
    static let raisedEdge = dynamic { c in
        luminance(c.background) < 0.5 ? rgb(0xFFFFFF, 0.10) : rgb(0x000000, 0.12)
    }

    static func luminance(_ hex: UInt32) -> CGFloat {
        let r = CGFloat((hex >> 16) & 0xff), g = CGFloat((hex >> 8) & 0xff), b = CGFloat(hex & 0xff)
        return (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255
    }

    static func mix(_ a: UInt32, _ b: UInt32, _ t: CGFloat) -> NSColor {
        func c(_ h: UInt32, _ s: UInt32) -> CGFloat { CGFloat((h >> s) & 0xff) / 255 }
        return NSColor(srgbRed: c(a, 16) + (c(b, 16) - c(a, 16)) * t,
                       green: c(a, 8) + (c(b, 8) - c(a, 8)) * t,
                       blue: c(a, 0) + (c(b, 0) - c(a, 0)) * t, alpha: 1)
    }
}

/// Type for comfortable prose at a glance-able size. Line height is fixed, so
/// mixing faces (inline code, bold, headings) never makes lines jump.
struct Typography: Equatable {
    var mono: Bool
    var lookID: String = Look.current.id

    var look: Look { Look.named(lookID) }
    var bodySize: CGFloat { mono ? 13 : look.bodySize }
    var lineHeight: CGFloat { mono ? 22 : look.lineHeight }

    func font(weight: NSFont.Weight = .regular, italic: Bool = false, size: CGFloat? = nil, code: Bool = false) -> NSFont {
        let size = size ?? bodySize
        var base: NSFont
        if mono || code {
            base = NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        } else {
            base = NSFont.systemFont(ofSize: size, weight: weight)
            switch look.face {
            case .serif: if let d = base.fontDescriptor.withDesign(.serif) { base = NSFont(descriptor: d, size: size) ?? base }
            case .rounded: if let d = base.fontDescriptor.withDesign(.rounded) { base = NSFont(descriptor: d, size: size) ?? base }
            case .sans: break
            }
        }
        guard italic else { return base }
        let d = base.fontDescriptor.withSymbolicTraits(.italic)
        return NSFont(descriptor: d, size: size) ?? base
    }

    var bodyFont: NSFont { font() }
    /// Inline code in prose is set a touch smaller, so it sits optically level.
    var codeFont: NSFont { mono ? font() : font(size: (bodySize * 0.88).rounded(), code: true) }

    /// The widest comfortable measure; wider windows center the column.
    var maxMeasure: CGFloat { mono ? 740 : (look.face == .serif ? 680 : 700) }

    func paragraphStyle() -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = lineHeight
        p.maximumLineHeight = lineHeight
        p.lineBreakMode = .byWordWrapping
        p.tabStops = []
        p.defaultTabInterval = mono ? 4 * 7.8 : 28
        return p
    }

    /// With a fixed line height the extra leading would all sit above the
    /// glyphs. Shift the baseline so text sits optically centred in its line.
    var baselineOffset: CGFloat {
        let f = bodyFont
        let natural = f.ascender - f.descender
        return max(0, (lineHeight - natural) / 2 - 1)
    }

    func baseAttributes() -> [NSAttributedString.Key: Any] {
        [
            .font: bodyFont,
            .foregroundColor: Palette.text,
            .paragraphStyle: paragraphStyle(),
            .baselineOffset: baselineOffset,
        ]
    }
}

enum ChromeFont {
    static let label = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    static let hud = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    static let hudBold = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
}
