import Foundation

// What the Munja app and the `munja` command share: where notes live, how a
// note is named, written and tagged. One copy of the rules, so a note an agent
// saves is exactly like one saved with ⌘S.

/// Where Munja's things are.
public enum MunjaPlaces {
    public static let bundleID = "com.davidkim.munja"

    /// The version of the app and of the `munja` command. scripts/package.sh
    /// and app/run.sh read it from this line for the bundle's Info.plist.
    public static let version = "0.1.0"

    /// ~/Documents/Munja, or `defaults write com.davidkim.munja NotesFolder <path>`.
    /// Read through CFPreferences so any process (the app or the `munja`
    /// command) sees the app's setting.
    public static var notesFolder: URL {
        if let p = CFPreferencesCopyAppValue("NotesFolder" as CFString, bundleID as CFString) as? String, !p.isEmpty {
            return URL(fileURLWithPath: (p as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Munja", isDirectory: true).standardizedFileURL
    }

    /// ~/Library/Application Support/Munja: draft.md, state.json, attachments.
    public static var dataFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Munja", isDirectory: true)
    }
}

/// Notes are plain `.md` files. A note sits in one folder; Finder tags (stored
/// by macOS beside the file, never in its text) put it in more groups.
public enum NoteRules {
    // MARK: Names

    /// A file name from the first line that has words: Markdown markers
    /// dropped, characters a file name can't hold replaced, at most ~60 characters.
    public static func suggestedName(for text: String) -> String {
        var line = ""
        text.enumerateLines { l, stop in
            let t = l.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty, t.rangeOfCharacter(from: .alphanumerics) != nil { line = t; stop = true }
        }
        var s = line
        // Leading block markers: headings, quotes, list bullets, tasks, numbers.
        if let r = s.range(of: #"^(\s*(#{1,6}|>|[-*+]|\d+[.)])\s+)*(\[[ xX]\]\s+)?"#, options: .regularExpression) {
            s.removeSubrange(r)
        }
        // Inline markers.
        for m in ["**", "__", "~~", "`", "*"] { s = s.replacingOccurrences(of: m, with: "") }
        s = s.replacingOccurrences(of: #"\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        s = sanitize(s)
        if s.count > 60 {
            let cut = s.prefix(60)
            if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > 30 {
                s = String(cut[..<space])
            } else {
                s = String(cut)
            }
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " .-–—,;"))
        return s.isEmpty ? "Untitled" : s
    }

    /// What a file name can't hold: "/" (and ":", which Finder shows as "/"),
    /// control characters, a leading dot (hidden file).
    public static func sanitize(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        out = String(out.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(Character.init))
        out = out.trimmingCharacters(in: .whitespaces)
        while out.hasPrefix(".") { out.removeFirst() }
        return out
    }

    /// `name.md` in `folder`, or `name 2.md`, `name 3.md`... if taken.
    public static func availableURL(name: String, in folder: URL, except: URL? = nil) -> URL {
        let fm = FileManager.default
        var n = 1
        while true {
            let u = folder.appendingPathComponent(fileName(name, n), isDirectory: false)
            if u.standardizedFileURL.path == except?.standardizedFileURL.path || !fm.fileExists(atPath: u.path) { return u }
            n += 1
        }
    }

    static func fileName(_ name: String, _ n: Int) -> String { n == 1 ? "\(name).md" : "\(name) \(n).md" }

    // MARK: Files

    /// Seconds since the reference date the file was last modified (not cached,
    /// unlike URL resource values).
    public static func mtime(_ url: URL) -> Double? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate
    }

    public static func tags(_ url: URL) -> [String] {
        var u = url
        u.removeAllCachedResourceValues()
        return (try? u.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
    }

    public static func setTags(_ tags: [String], on url: URL) throws {
        try (url as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
    }

    /// Who made a note, when it wasn't you: "claude", "codex"... Kept in an
    /// extended attribute beside the file, like its tags: not in its text
    /// (⌘↵ sends the text exactly) and not a tag (it would crowd the tag list).
    public static let sourceAttribute = "com.davidkim.munja.source"

    public static func source(_ url: URL) -> String? {
        let n = getxattr(url.path, sourceAttribute, nil, 0, 0, 0)
        guard n > 0, n < 256 else { return nil }
        var buf = [UInt8](repeating: 0, count: n)
        guard getxattr(url.path, sourceAttribute, &buf, n, 0, 0) == n else { return nil }
        return String(decoding: buf, as: UTF8.self)
    }

    public static func setSource(_ source: String, on url: URL) {
        let b = Array(source.utf8.prefix(255))
        _ = setxattr(url.path, sourceAttribute, b, b.count, 0, 0)
    }

    /// Write the note safely: a new file atomically; an existing one through a
    /// replacement file swapped in (so a crash never leaves half a note), keeping
    /// its Finder tags, who made it and its creation date.
    public static func write(_ text: String, to url: URL) throws {
        let data = Data(text.utf8)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            try data.write(to: url, options: .atomic)
            return
        }
        let tags = self.tags(url)
        let source = self.source(url)
        let dir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? fm.removeItem(at: dir) }
        let tmp = dir.appendingPathComponent(url.lastPathComponent)
        try data.write(to: tmp)
        _ = try fm.replaceItemAt(url, withItemAt: tmp)
        if self.tags(url) != tags { try? setTags(tags, on: url) }
        if let source, self.source(url) != source { setSource(source, on: url) }
    }

    /// A new note `name.md` in `folder` (or `name 2.md`... if taken), never
    /// replacing a file, even if another process creates the same name at the
    /// same moment. The text, tags and source are in place before the file
    /// appears (written beside it, then renamed in exclusively).
    public static func create(_ text: String, name: String, in folder: URL, tags: [String], source: String?) throws -> URL {
        let fm = FileManager.default
        let tmp = folder.appendingPathComponent(".munja-\(UUID().uuidString).md.tmp")
        try Data(text.utf8).write(to: tmp, options: .atomic)
        defer { try? fm.removeItem(at: tmp) }
        if !tags.isEmpty { try setTags(tags, on: tmp) }
        if let source, !source.isEmpty { setSource(source, on: tmp) }
        var n = 1
        while n < 1000 {
            let dest = folder.appendingPathComponent(fileName(name, n), isDirectory: false)
            if renamex_np(tmp.path, dest.path, UInt32(RENAME_EXCL)) == 0 { return dest.standardizedFileURL }
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            n += 1
        }
        throw POSIXError(.EEXIST)
    }
}

/// Handoffs: text an agent passes to your next session ("where things
/// stand, what's next"). Not notes: they live in a hidden folder in the Munja
/// folder (so the notes list, the folder list and the save sheet never see
/// them, and Codex's one writable root covers them), carry the Finder tags
/// `handoff` and their project's name, and last a day. ⌘P finds them
/// (`#handoff`, newest first); the app moves expired ones to the Trash. One
/// worth keeping is saved as a note (⌘S on it moves it out).
public enum Handoffs {
    public static let folderName = ".handoffs"
    public static let tag = "handoff"
    public static let lifetime: TimeInterval = 24 * 3600

    public static func folder(in root: URL) -> URL {
        root.appendingPathComponent(folderName, isDirectory: true)
    }

    /// Is this file a handoff (in the handoffs folder of `root`)?
    public static func contains(_ url: URL, root: URL) -> Bool {
        url.standardizedFileURL.deletingLastPathComponent().path == folder(in: root).standardizedFileURL.path
    }

    public static func isExpired(created: Date, now: Date = Date()) -> Bool {
        now.timeIntervalSince(created) >= lifetime
    }

    /// When the file was made (its creation date survives Munja's edits).
    public static func created(_ url: URL) -> Date? {
        var u = url
        u.removeAllCachedResourceValues()
        return (try? u.resourceValues(forKeys: [.creationDateKey]))?.creationDate
    }

    /// The project a directory belongs to: the nearest folder above it (or it)
    /// holding `.git`, else the directory itself. Nil for the home folder and
    /// above, which name no project.
    public static func project(of dir: URL) -> (name: String, path: String)? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.standardizedFileURL.path
        var d = dir.standardizedFileURL
        while d.path != "/" && d.path != home {
            if fm.fileExists(atPath: d.appendingPathComponent(".git").path) { return (d.lastPathComponent, d.path) }
            d = d.deletingLastPathComponent().standardizedFileURL
        }
        // No .git: the directory itself, unless it's home or above it.
        let here = dir.standardizedFileURL.path
        guard here != "/", here != home, !home.hasPrefix(here + "/") else { return nil }
        return ((here as NSString).lastPathComponent, here)
    }

    /// The tags a handoff gets: `handoff`, and its project's name (spelled
    /// as a tag already in use spells it, if one does).
    public static func tags(project: String?, known: [String]) -> [String] {
        var out = [tag]
        if let p = project.map(NoteRules.sanitize), !p.isEmpty, p.lowercased() != tag {
            out.append(known.first { $0.lowercased() == p.lowercased() } ?? p)
        }
        return out
    }
}

/// How tags are typed, in the save sheet's tags field and after # in the
/// picker. Spaces (or commas) go between tags, so plain words stay fast to
/// type. A Finder tag can hold a space itself ("To Read"): it is written in
/// quotes, "To Read", and completion adds the quotes for you.
public enum TagSyntax {
    public static func isQuote(_ c: Character) -> Bool { c == "\"" || c == "“" || c == "”" }
    public static func isSeparator(_ c: Character) -> Bool { c == " " || c == "," || c == "\t" }

    /// The raw tokens: split at spaces and commas outside quotes (quotes kept).
    public static func tokens(_ s: String) -> [String] {
        var out: [String] = [], cur = "", quoted = false
        for c in s {
            if isQuote(c) { quoted.toggle(); cur.append(c); continue }
            if !quoted, isSeparator(c) {
                if !cur.isEmpty { out.append(cur); cur = "" }
                continue
            }
            cur.append(c)
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    /// The tag a token names: quotes and a leading # dropped, runs of spaces made one.
    public static func clean(_ token: String) -> String {
        var s = String(token.filter { !isQuote($0) })
        while s.hasPrefix("#") { s.removeFirst() }
        return s.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
    }

    /// `ideas "To Read" #work,` → ideas, To Read, work (each once, any case).
    public static func parse(_ s: String) -> [String] {
        var seen = Set<String>()
        return tokens(s).map(clean).filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    /// A tag as it is typed: in quotes if it holds a space or a comma.
    public static func written(_ tag: String) -> String {
        tag.contains(where: isSeparator) ? "\"\(tag)\"" : tag
    }

    public static func format(_ tags: [String]) -> String { tags.map(written).joined(separator: " ") }

    /// For toasts and rows: #ideas #"To Read".
    public static func display(_ tags: [String]) -> String { tags.map { "#" + written($0) }.joined(separator: " ") }

    /// The token being typed at the end of `s`, and where it starts: after the
    /// last separator outside quotes (an open quote keeps its spaces). Empty
    /// when `s` ends with a separator.
    public static func trailingToken(_ s: String) -> (text: String, start: String.Index) {
        var quoted = false
        var start = s.startIndex
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if isQuote(c) { quoted.toggle() } else if !quoted, isSeparator(c) { start = s.index(after: i) }
            i = s.index(after: i)
        }
        return (String(s[start...]), start)
    }
}

