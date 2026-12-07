import AppKit

/// A block format a line can carry: a heading or one kind of list item, and
/// independently a quote around it.
enum LineFormat: Equatable {
    case heading(Int), bullet, numbered, task, quote
}

/// One line's block prefix taken apart, so a format can be swapped without
/// touching the words after it.
struct LineParts: Equatable {
    enum List: Equatable {
        case bullet(String)
        case numbered(Int, String)
        case task(String, checked: Bool)
    }

    var quote = false
    var heading = 0
    var indent = ""
    var list: List?
    var content = ""

    init(_ line: String) {
        var s = line as NSString
        if let m = MarkdownStyler.quote.firstMatch(in: s as String, range: NSRange(location: 0, length: s.length)) {
            quote = true
            s = s.substring(from: NSMaxRange(m.range)) as NSString
        }
        let full = NSRange(location: 0, length: s.length)
        if let m = MarkdownStyler.heading.firstMatch(in: s as String, range: full) {
            heading = m.range(at: 1).length
            content = s.substring(from: NSMaxRange(m.range))
        } else if let m = MarkdownStyler.list.firstMatch(in: s as String, range: full) {
            indent = s.substring(with: m.range(at: 1))
            let marker = s.substring(with: m.range(at: 2))
            if m.range(at: 4).location != NSNotFound {
                list = .task(marker, checked: s.substring(with: m.range(at: 4)).lowercased().contains("x"))
            } else if let n = Int(marker.dropLast()) {
                list = .numbered(n, String(marker.last!))
            } else {
                list = .bullet(marker)
            }
            content = s.substring(from: NSMaxRange(m.range))
        } else {
            let str = s as String
            let ws = str.prefix { $0 == " " || $0 == "\t" }
            indent = String(ws)
            content = String(str.dropFirst(ws.count))
        }
    }

    var text: String {
        var p = quote ? "> " : ""
        if heading > 0 {
            p += String(repeating: "#", count: heading) + " "
        } else {
            p += indent
            switch list {
            case .bullet(let m): p += m + " "
            case .numbered(let n, let d): p += "\(n)\(d) "
            case .task(let m, let checked): p += m + (checked ? " [x] " : " [ ] ")
            case nil: break
            }
        }
        return p + content
    }

    func has(_ f: LineFormat) -> Bool {
        switch f {
        case .heading(let n): return heading == n
        case .bullet: if case .bullet = list { return true }; return false
        case .numbered: if case .numbered = list { return true }; return false
        case .task: if case .task = list { return true }; return false
        case .quote: return quote
        }
    }
}

extension TextKit2Editor {
    /// The whole lines the selection touches. A selection ending at the very
    /// start of a line doesn't include that line.
    func lineBlock(for sel: NSRange) -> NSRange {
        let ns = textView.string as NSString
        var block = ns.paragraphRange(for: sel)
        if sel.length > 0, NSMaxRange(sel) == NSMaxRange(block), NSMaxRange(sel) > 0,
           ns.character(at: NSMaxRange(sel) - 1) == 10, block.length > 0 {
            block = ns.paragraphRange(for: NSRange(location: sel.location, length: sel.length - 1))
        }
        return block
    }

    private func blockLines() -> (block: NSRange, lines: [String], trailingNewline: Bool, targets: [Int]) {
        let ns = textView.string as NSString
        let block = lineBlock(for: textView.selectedRange())
        let original = ns.substring(with: block)
        let trailing = original.hasSuffix("\n")
        var lines = original.components(separatedBy: "\n")
        if trailing { lines.removeLast() }
        if lines.isEmpty { lines = [""] }
        // Several lines: blank ones stay blank (no stray "- " between paragraphs).
        let targets = lines.indices.filter { lines.count == 1 || !lines[$0].trimmingCharacters(in: .whitespaces).isEmpty }
        return (block, lines, trailing, targets.isEmpty ? [0] : targets)
    }

    /// Whether every selected line already has this format (the button is lit,
    /// and pressing it again takes the format off).
    func linesHave(_ f: LineFormat) -> Bool {
        let b = blockLines()
        return b.targets.allSatisfy { LineParts(b.lines[$0]).has(f) }
    }

    /// ⌘1–⌘3, ⇧⌘7, ⇧⌘8, ⇧⌘9, ⇧⌘. : put a format on the selected lines, or
    /// take it off if they all have it. The words, and chips, stay as they are.
    func toggleLine(_ f: LineFormat) {
        let (block, lines, trailing, targets) = blockLines()
        let old = lines.map(LineParts.init)
        var parts = old
        let allOn = targets.allSatisfy { old[$0].has(f) }
        var numbers: [String: Int] = [:]
        for i in targets {
            var p = parts[i]
            switch f {
            case .heading(let n):
                p.heading = allOn ? 0 : n
                if !allOn { p.list = nil; p.indent = "" }
            case .bullet:
                if allOn { p.list = nil } else { p.heading = 0; p.list = .bullet("-") }
            case .numbered:
                if allOn { p.list = nil } else {
                    p.heading = 0
                    let n = (numbers[p.indent] ?? 0) + 1
                    numbers[p.indent] = n
                    p.list = .numbered(n, ".")
                }
            case .task:
                if allOn { p.list = nil } else if !p.has(.task) { p.heading = 0; p.list = .task("-", checked: false) }
            case .quote:
                p.quote = !allOn
            }
            parts[i] = p
        }
        var newLines = lines
        for i in lines.indices where parts[i] != old[i] { newLines[i] = parts[i].text }
        guard newLines != lines else { return }
        let replacement = newLines.joined(separator: "\n") + (trailing ? "\n" : "")

        // Keep the caret (or selection) on the same words.
        let oldLens = lines.map { ($0 as NSString).length }, newLens = newLines.map { ($0 as NSString).length }
        let oldPre = zip(lines, old).map { ($0.0 as NSString).length - ($0.1.content as NSString).length }
        let newPre = zip(newLines, parts).map { l, p in l == p.text ? (l as NSString).length - (p.content as NSString).length : 0 }
        func map(_ loc: Int) -> Int {
            var o = block.location, n = block.location
            for i in lines.indices {
                if loc <= o + oldLens[i] {
                    let off = loc - o
                    if newLines[i] == lines[i] { return n + off }
                    return n + (off <= oldPre[i] ? newPre[i] : off - oldPre[i] + newPre[i])
                }
                o += oldLens[i] + 1
                n += newLens[i] + 1
            }
            return loc + (replacement as NSString).length - block.length
        }
        let sel = textView.selectedRange()
        let start = map(sel.location)
        let end = sel.length == 0 ? start : max(start, map(NSMaxRange(sel)))
        replace(block, with: replacement, select: NSRange(location: start, length: end - start))
    }

    /// ⌘K: [text](url). The URL comes from the clipboard when it holds one;
    /// otherwise the caret waits between the parentheses. On a link already,
    /// back to plain text.
    func toggleLink() {
        let ns = textView.string as NSString
        let sel = textView.selectedRange()
        let inner = ns.substring(with: sel)
        guard !inner.contains("\n") else { return }
        if let r = linkAround(sel) {
            replace(r, with: inner, select: NSRange(location: r.location, length: sel.length))
            return
        }
        if sel.length > 0, Self.isURL(inner) {
            replace(sel, with: "[](\(inner))", select: NSRange(location: sel.location + 1, length: 0))
            return
        }
        let clip = Sender.inFlight ? nil : NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = clip, Self.isURL(url) {
            replace(sel, with: "[\(inner)](\(url))",
                    select: NSRange(location: sel.location + 1, length: sel.length))
        } else {
            replace(sel, with: "[\(inner)]()",
                    select: NSRange(location: sel.location + sel.length + 3, length: 0))
        }
    }

    /// The whole `[sel](…)` when the selection is exactly a link's text.
    func linkAround(_ sel: NSRange) -> NSRange? {
        let ns = textView.string as NSString
        guard sel.location > 0, ns.character(at: sel.location - 1) == 0x5B else { return nil }   // [
        let after = NSMaxRange(sel)
        let lineEnd = NSMaxRange(line(at: after).range)
        guard after + 2 <= lineEnd, ns.substring(with: NSRange(location: after, length: 2)) == "](" else { return nil }
        let close = ns.range(of: ")", options: .literal, range: NSRange(location: after + 2, length: lineEnd - after - 2))
        guard close.location != NSNotFound else { return nil }
        return NSRange(location: sel.location - 1, length: NSMaxRange(close) - sel.location + 1)
    }

    static func isURL(_ s: String) -> Bool {
        guard !s.isEmpty, s.count < 4096, !s.contains(where: { $0.isWhitespace }) else { return false }
        if s.hasPrefix("www.") { return true }
        guard let r = s.range(of: "://"), r.lowerBound > s.startIndex else { return false }
        return s[s.startIndex..<r.lowerBound].allSatisfy { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }
    }

    /// ⌘E: inline code, or a code block when the selection's words span lines.
    func toggleCode() {
        if wrapSegments(textView.selectedRange()).count > 1 {
            toggleCodeBlock()
        } else {
            toggleWrap("`")
        }
    }

    /// The fences of the code block around a location, if it is inside one.
    func enclosingFence(at location: Int) -> (open: NSRange, close: NSRange?)? {
        guard let storage = textView.textStorage, storage.length > 0 else { return nil }
        let ns = storage.string as NSString
        func para(_ loc: Int) -> NSRange { ns.paragraphRange(for: NSRange(location: min(loc, ns.length), length: 0)) }
        func kind(_ r: NSRange) -> Int {
            r.location < storage.length ? (storage.attribute(.munjaBlock, at: r.location, effectiveRange: nil) as? Int ?? 0) : 0
        }
        func opens(_ r: NSRange) -> Bool {
            kind(r) == 1 && !((storage.attribute(.munjaFenceIn, at: r.location, effectiveRange: nil) as? Bool) ?? false)
        }
        var p = para(location)
        guard kind(p) != 0 else { return nil }
        while !opens(p) {
            guard p.location > 0 else { return nil }
            p = para(p.location - 1)
            if kind(p) == 0 { return nil }
        }
        let open = p
        var loc = NSMaxRange(open)
        while loc < ns.length {
            let r = para(loc)
            if kind(r) == 1 { return (open, r) }
            if kind(r) == 0 { break }
            loc = NSMaxRange(r)
        }
        return (open, nil)
    }

    /// ⇧⌘E: put ``` fences around the selected lines, or take them away when
    /// the selection is inside a code block.
    func toggleCodeBlock() {
        let ns = textView.string as NSString
        let sel = textView.selectedRange()
        if let f = enclosingFence(at: sel.location) {
            let end = f.close.map { NSMaxRange($0) } ?? NSMaxRange(f.open)
            let innerStart = NSMaxRange(f.open), innerEnd = f.close?.location ?? innerStart
            var inner = ns.substring(with: NSRange(location: innerStart, length: innerEnd - innerStart))
            // The closing fence's newline (if any) stays with the text after it.
            if let c = f.close, ns.substring(with: c).hasSuffix("\n") {
                if !inner.hasSuffix("\n") { inner += "\n" }
            } else if inner.hasSuffix("\n") {
                inner.removeLast()
            }
            let shift = f.open.length
            // Unclosed, only the opening line goes and everything after it stays.
            let lo = f.open.location, hi = f.close == nil ? Int.max : lo + (inner as NSString).length
            let s = min(max(sel.location - shift, lo), hi), e = min(max(NSMaxRange(sel) - shift, s), hi)
            replace(NSRange(location: lo, length: end - lo), with: inner, select: NSRange(location: s, length: e - s))
            return
        }
        let block = lineBlock(for: sel)
        var inner = ns.substring(with: block)
        let trailing = inner.hasSuffix("\n")
        if trailing { inner.removeLast() }
        let replacement = "```\n" + inner + "\n```" + (trailing ? "\n" : "")
        let select = inner.isEmpty ? NSRange(location: block.location + 4, length: 0)
                                   : NSRange(location: sel.location + 4, length: sel.length)
        replace(block, with: replacement, select: select)
    }
}
