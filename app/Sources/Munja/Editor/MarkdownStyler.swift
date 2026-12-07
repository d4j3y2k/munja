import AppKit

extension NSAttributedString.Key {
    /// Per paragraph: 0 prose, 1 a fence line (```), 2 inside a fenced block.
    /// Read by the layout delegate to draw the code block's background.
    static let munjaBlock = NSAttributedString.Key("munjaBlock")
    /// Per paragraph: whether it was styled as starting inside a fenced block.
    /// Lets an edit stop restyling as soon as the fence state downstream agrees.
    static let munjaFenceIn = NSAttributedString.Key("munjaFenceIn")
}

/// Light Markdown styling, done incrementally. Only attributes change, never
/// the characters: the markers stay visible (dimmed), so what is sent is
/// exactly what was typed.
final class MarkdownStyler {
    var typography: Typography { didSet { cache = FontCache(typography) } }
    private var cache: FontCache

    init(typography: Typography) {
        self.typography = typography
        cache = FontCache(typography)
    }

    /// Fonts are built once per typography, not per keystroke.
    private struct FontCache {
        let body, bold, italic, boldItalic, code, codeBold, h1, h2, h3: NSFont
        let paragraph: NSParagraphStyle
        let baseline: CGFloat
        init(_ t: Typography) {
            body = t.bodyFont
            bold = t.font(weight: .semibold)
            italic = t.font(italic: true)
            boldItalic = t.font(weight: .semibold, italic: true)
            code = t.codeFont
            codeBold = t.mono ? t.font(weight: .semibold) : t.font(weight: .semibold, size: t.codeFont.pointSize, code: true)
            h1 = t.font(weight: .bold, size: (t.bodySize * 1.14).rounded())
            h2 = t.font(weight: .bold, size: (t.bodySize * 1.06).rounded())
            h3 = t.font(weight: .bold)
            paragraph = t.paragraphStyle()
            baseline = t.baselineOffset
        }
    }

    // MARK: Entry points

    /// After an edit: restyle the paragraphs in `edited`, then keep going only
    /// while the fence state handed to the next paragraph differs from what it
    /// was styled with.
    func restyle(_ storage: NSTextStorage, edited: NSRange) {
        let ns = storage.string as NSString
        guard ns.length > 0 else { return }
        let start = ns.paragraphRange(for: NSRange(location: min(edited.location, ns.length - 1), length: 0)).location
        let end = NSMaxRange(edited)
        var loc = start
        var fence = fenceIn(at: start, storage)
        while loc < ns.length {
            let para = ns.paragraphRange(for: NSRange(location: loc, length: 0))
            if para.location >= end, let styledIn = storage.attribute(.munjaFenceIn, at: para.location, effectiveRange: nil) as? Bool,
               styledIn == fence {
                break   // downstream already agrees
            }
            fence = style(paragraph: para, in: storage, string: ns, fenceIn: fence)
            loc = NSMaxRange(para)
        }
    }

    /// Everything, e.g. after loading or a look change. O(document), once.
    func restyleAll(_ storage: NSTextStorage) {
        let ns = storage.string as NSString
        var loc = 0
        var fence = false
        while loc < ns.length {
            let para = ns.paragraphRange(for: NSRange(location: loc, length: 0))
            fence = style(paragraph: para, in: storage, string: ns, fenceIn: fence)
            loc = NSMaxRange(para)
        }
    }

    private func fenceIn(at location: Int, _ storage: NSTextStorage) -> Bool {
        guard location > 0 else { return false }
        let prev = storage.attribute(.munjaBlock, at: location - 1, effectiveRange: nil) as? Int ?? 0
        let prevIn = storage.attribute(.munjaFenceIn, at: location - 1, effectiveRange: nil) as? Bool ?? false
        // After a fence line the state flips; inside a block it stays inside.
        if prev == 1 { return !prevIn }
        return prev == 2
    }

    // MARK: One paragraph

    /// Styles one paragraph (including its newline) and returns the fence
    /// state after it.
    @discardableResult
    private func style(paragraph para: NSRange, in storage: NSTextStorage, string ns: NSString, fenceIn: Bool) -> Bool {
        var lineLen = para.length
        if lineLen > 0, ns.character(at: NSMaxRange(para) - 1) == 10 { lineLen -= 1 }
        let lineRange = NSRange(location: para.location, length: lineLen)
        let line = ns.substring(with: lineRange) as NSString

        let isFence = MarkdownStyler.fence.firstMatch(in: line as String, range: NSRange(location: 0, length: line.length)) != nil
        let kind = isFence ? 1 : (fenceIn ? 2 : 0)
        let fenceOut = isFence ? !fenceIn : fenceIn

        var base: [NSAttributedString.Key: Any] = [
            .font: (kind == 0 ? cache.body : cache.code),
            .foregroundColor: (kind == 0 ? Palette.text : (kind == 1 ? Palette.dim : Palette.codeText)),
            .paragraphStyle: cache.paragraph,
            .baselineOffset: cache.baseline,
            .munjaBlock: kind,
            .munjaFenceIn: fenceIn,
        ]
        if kind != 0 && typography.mono { base[.font] = cache.body }
        // Attachment chips (U+FFFC) carry their attachment and tooltip through the reset.
        var chips: [(NSRange, Any, Any?)] = []
        if ns.range(of: "\u{FFFC}", options: .literal, range: para).location != NSNotFound {
            storage.enumerateAttribute(.attachment, in: para) { v, r, _ in
                if let v { chips.append((r, v, storage.attribute(.toolTip, at: r.location, effectiveRange: nil))) }
            }
        }
        storage.setAttributes(base, range: para)
        for (r, a, tip) in chips {
            storage.addAttribute(.attachment, value: a, range: r)
            if let tip { storage.addAttribute(.toolTip, value: tip, range: r) }
        }
        guard kind == 0, lineLen > 0 else { return fenceOut }

        let full = NSRange(location: 0, length: line.length)
        let off = para.location
        func at(_ r: NSRange) -> NSRange { NSRange(location: off + r.location, length: r.length) }
        func dim(_ r: NSRange) { if r.length > 0 { storage.addAttribute(.foregroundColor, value: Palette.dim, range: at(r)) } }

        // Block-level: heading, quote, list, rule.
        var contentStart = 0
        if let m = MarkdownStyler.heading.firstMatch(in: line as String, range: full) {
            let level = m.range(at: 1).length
            let font = level == 1 ? cache.h1 : (level == 2 ? cache.h2 : cache.h3)
            storage.addAttributes([.font: font, .foregroundColor: Palette.strong], range: at(NSRange(location: m.range.location, length: line.length - m.range.location)))
            dim(m.range(at: 1))
            contentStart = NSMaxRange(m.range)
        } else if let m = MarkdownStyler.rule.firstMatch(in: line as String, range: full) {
            dim(m.range)
            return fenceOut
        } else {
            if let m = MarkdownStyler.quote.firstMatch(in: line as String, range: full) {
                storage.addAttribute(.foregroundColor, value: Palette.mute, range: at(full))
                storage.addAttribute(.foregroundColor, value: Palette.accent, range: at(m.range(at: 1)))
                contentStart = NSMaxRange(m.range)
            }
            if let m = MarkdownStyler.list.firstMatch(in: line as String, range: NSRange(location: contentStart, length: line.length - contentStart)) {
                storage.addAttribute(.foregroundColor, value: Palette.accent, range: at(m.range(at: 2)))
                if m.range(at: 4).location != NSNotFound {
                    storage.addAttribute(.foregroundColor, value: Palette.accent, range: at(m.range(at: 4)))
                    if line.substring(with: m.range(at: 4)).lowercased().contains("x") {
                        let rest = NSRange(location: NSMaxRange(m.range), length: line.length - NSMaxRange(m.range))
                        storage.addAttributes([.foregroundColor: Palette.mute, .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                                               .strikethroughColor: Palette.dim], range: at(rest))
                    }
                }
                contentStart = NSMaxRange(m.range)
            }
        }

        // Inline: code spans first; nothing else is styled inside them.
        let inline = NSRange(location: contentStart, length: line.length - contentStart)
        guard inline.length > 0 else { return fenceOut }
        var protected: [NSRange] = []
        let isHeading = contentStart > 0 && MarkdownStyler.heading.firstMatch(in: line as String, range: full) != nil
        for m in MarkdownStyler.code.matches(in: line as String, range: inline) {
            let ticks = m.range(at: 1).length
            let inner = NSRange(location: m.range.location + ticks, length: m.range.length - 2 * ticks)
            storage.addAttributes([.font: isHeading ? cache.codeBold : cache.code, .foregroundColor: Palette.codeText,
                                   .backgroundColor: Palette.codeBackground], range: at(inner))
            dim(NSRange(location: m.range.location, length: ticks))
            dim(NSRange(location: NSMaxRange(m.range) - ticks, length: ticks))
            protected.append(m.range)
        }
        func free(_ r: NSRange) -> Bool { !protected.contains { NSIntersectionRange($0, r).length > 0 } }

        for m in MarkdownStyler.link.matches(in: line as String, range: inline) where free(m.range) {
            storage.addAttribute(.foregroundColor, value: Palette.accent, range: at(m.range(at: 1)))
            dim(NSRange(location: m.range.location, length: 1))
            dim(NSRange(location: NSMaxRange(m.range(at: 1)), length: NSMaxRange(m.range) - NSMaxRange(m.range(at: 1))))
            protected.append(m.range)
        }
        for m in MarkdownStyler.url.matches(in: line as String, range: inline) where free(m.range) {
            storage.addAttribute(.foregroundColor, value: Palette.accent, range: at(m.range))
        }
        for m in MarkdownStyler.bold.matches(in: line as String, range: inline) where free(m.range) {
            let inner = m.range(at: 2)
            storage.addAttribute(.foregroundColor, value: Palette.strong, range: at(inner))
            storage.enumerateAttribute(.font, in: at(inner)) { value, r, _ in
                let f = value as? NSFont
                storage.addAttribute(.font, value: f == cache.italic ? cache.boldItalic : (f == cache.code ? cache.codeBold : cache.bold), range: r)
            }
            dim(m.range(at: 1))
            dim(NSRange(location: NSMaxRange(inner), length: m.range(at: 1).length))
        }
        for re in [MarkdownStyler.italicStar, MarkdownStyler.italicUnderscore] {
            for m in re.matches(in: line as String, range: inline) where free(m.range) {
                let inner = m.range(at: 1)
                storage.enumerateAttribute(.font, in: at(inner)) { value, r, _ in
                    let f = value as? NSFont
                    if f == cache.code || f == cache.codeBold { return }
                    storage.addAttribute(.font, value: (f == cache.bold || f == cache.boldItalic) ? cache.boldItalic : cache.italic, range: r)
                }
                dim(NSRange(location: m.range.location, length: 1))
                dim(NSRange(location: NSMaxRange(m.range) - 1, length: 1))
            }
        }
        for m in MarkdownStyler.strike.matches(in: line as String, range: inline) where free(m.range) {
            storage.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue, .strikethroughColor: Palette.mute,
                                   .foregroundColor: Palette.mute], range: at(m.range(at: 1)))
            dim(NSRange(location: m.range.location, length: 2))
            dim(NSRange(location: NSMaxRange(m.range) - 2, length: 2))
        }
        return fenceOut
    }

    // MARK: Patterns (compiled once)

    private static func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
    static let fence = re("^ {0,3}(```|~~~)")
    static let heading = re("^ {0,3}(#{1,6})(?:[ \\t]+|$)")
    static let rule = re("^ {0,3}([-*_])(?:[ \\t]*\\1){2,}[ \\t]*$")
    static let quote = re("^ {0,3}(>)[ \\t]?")
    static let list = re("^([ \\t]*)([-*+]|\\d{1,9}[.)])([ \\t]+)(\\[[ xX]\\](?:[ \\t]+|$))?")
    static let code = re("(`+)(?!`)(.+?)(?<!`)\\1(?!`)")
    static let link = re("\\[([^\\]\\n]+)\\]\\(([^)\\s]+)\\)")
    static let url = re("https?://[^\\s)>\\]]+")
    // Bold, italic and strike stay styled with a space before the closing
    // marker (CommonMark wouldn't): that's the state while typing inside a
    // ⌘B pair, and stepping out moves the space after the marker.
    static let bold = re("(\\*\\*|__)(?=\\S)(.+?)\\1")
    static let italicStar = re("(?<![*\\\\])\\*(?![\\s*])(.+?)(?<![*\\\\])\\*(?!\\*)")
    static let italicUnderscore = re("(?<![\\w_])_(?![\\s_])(.+?)(?<![\\s_])_(?![\\w_])")
    static let strike = re("~~(?=\\S)(.+?)~~")
}

/// Draws the quiet background behind a fenced code block, edge to edge of the
/// text column, so consecutive lines form one block.
final class CodeBlockFragment: NSTextLayoutFragment {
    private static let pad: CGFloat = 8

    private var columnWidth: CGFloat { textLayoutManager?.textContainer?.size.width ?? layoutFragmentFrame.width }

    override var renderingSurfaceBounds: CGRect {
        let f = layoutFragmentFrame
        let block = CGRect(x: -f.minX - CodeBlockFragment.pad, y: 0, width: columnWidth + 2 * CodeBlockFragment.pad, height: f.height)
        return super.renderingSurfaceBounds.union(block)
    }

    override func draw(at point: CGPoint, in context: CGContext) {
        let f = layoutFragmentFrame
        let rect = CGRect(x: point.x - f.minX - CodeBlockFragment.pad, y: point.y,
                          width: columnWidth + 2 * CodeBlockFragment.pad, height: f.height)
        var cg: CGColor?
        NSAppearance.currentDrawing().performAsCurrentDrawingAppearance { cg = Palette.codeBackground.cgColor }
        if let cg {
            context.setFillColor(cg)
            context.fill(rect)
        }
        super.draw(at: point, in: context)
    }
}
