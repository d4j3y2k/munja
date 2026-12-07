import AppKit
@_exported import MunjaCore

/// Notes are plain `.md` files. They live in the Munja folder
/// (~/Documents/Munja, any subfolder) or anywhere else on disk, such as a
/// project's docs folder. A note sits in one folder; Finder tags (stored by
/// macOS beside the file, never in its text) put it in more groups.
enum NoteLibrary {
    /// Overrides the Munja folder for this run only (tests, over the control
    /// socket). While set, project folders come only from `projectsOverride`.
    static var rootOverride: URL?
    static var projectsOverride: URL?

    /// ~/Documents/Munja, or `defaults write com.davidkim.munja NotesFolder <path>`.
    static var root: URL { rootOverride ?? MunjaPlaces.notesFolder }

    static let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path

    /// How a folder is named in the save sheet: "Munja › ideas", "~/Developer/rex".
    static func display(_ url: URL) -> String { display(url, root: root.path) }

    /// The same, for work off the main thread (the root is read on main).
    static func display(_ url: URL, root r: String) -> String {
        let p = url.standardizedFileURL.path
        if p == r { return "Munja" }
        if p == r + "/" + Handoffs.folderName { return "Handoffs" }
        if p.hasPrefix(r + "/") {
            return "Munja › " + p.dropFirst(r.count + 1).split(separator: "/").joined(separator: " › ")
        }
        return tildePath(p)
    }

    static func tildePath(_ p: String) -> String {
        if p == home { return "~" }
        if p.hasPrefix(home + "/") { return "~" + p.dropFirst(home.count) }
        return p
    }

    // MARK: Names and files: the rules the `munja` command shares (MunjaCore)

    static func suggestedName(for text: String) -> String { NoteRules.suggestedName(for: text) }
    static func sanitize(_ s: String) -> String { NoteRules.sanitize(s) }
    static func availableURL(name: String, in folder: URL, except: URL? = nil) -> URL {
        NoteRules.availableURL(name: name, in: folder, except: except)
    }
    static func mtime(_ url: URL) -> Double? { NoteRules.mtime(url) }
    static func tags(_ url: URL) -> [String] { NoteRules.tags(url) }
    static func setTags(_ tags: [String], on url: URL) throws { try NoteRules.setTags(tags, on: url) }
    static func write(_ text: String, to url: URL) throws { try NoteRules.write(text, to: url) }

    static func bookmark(_ url: URL) -> Data? {
        try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// Where a note went if it was moved or renamed in Finder.
    static func resolve(_ bookmark: Data) -> URL? {
        var stale = false
        guard let u = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                               relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        return FileManager.default.fileExists(atPath: u.path) ? u.standardizedFileURL : nil
    }
}

/// A folder the save sheet can offer.
struct FolderChoice: Equatable {
    enum Kind { case library, recent, project, path }
    let url: URL
    let display: String
    let kind: Kind
    /// For the sheet's "New folder" row: created only when the note is saved.
    var isNew = false

    /// The last path component (what the row shows big) and the rest (dim).
    var title: String {
        if display == "Munja" || display == "~" || display == "/" { return display }
        return url.lastPathComponent
    }
    var parentDisplay: String {
        if display == "Munja" { return NoteLibrary.tildePath(url.path) }
        if let r = display.range(of: " › ", options: .backwards) { return String(display[..<r.lowerBound]) }
        let parent = (display as NSString).deletingLastPathComponent
        return parent.isEmpty ? "" : parent
    }

    static func == (a: FolderChoice, b: FolderChoice) -> Bool { a.url.path == b.url.path && a.isNew == b.isNew }

    init(url: URL, kind: Kind, isNew: Bool = false) {
        self.url = url.standardizedFileURL
        self.display = NoteLibrary.display(url)
        self.kind = kind
        self.isNew = isNew
    }
}

/// What the sheet searches: every folder in the Munja folder, project folders
/// (two levels under ~/Developer and the like) and recent places, plus every
/// tag on a note in the Munja folder. Gathered off the main thread when the
/// sheet opens; the sheet shows recent places at once and merges the rest in.
final class FolderIndex {
    struct Entry {
        let choice: FolderChoice
        /// Lowercased display as UTF-8, " › " written as "/", for matching.
        let key: [UInt8]
        /// Where the last path component starts in `key`.
        let lastStart: Int
        /// Which bytes occur in `key` (a 64-bit Bloom mask): a quick "can't match".
        let mask: UInt64
        let length: Int
    }

    private(set) var entries: [Entry] = []
    private(set) var tags: [String] = []
    private(set) var ready = false
    private var generation = 0
    private let queue = DispatchQueue(label: "com.davidkim.munja.folders", qos: .userInitiated)

    static let projectRoots = ["Developer", "Projects", "Code", "code", "src", "dev", "repos", "GitHub", "Sites"]
    static let skip: Set<String> = ["node_modules", "build", "dist", "target", "Pods", "DerivedData", "vendor",
                                    "__pycache__", "venv", "out", "coverage", "tmp"]

    /// Rescan; `done` runs on the main thread. `notes`: notes Munja knows
    /// outside the Munja folder, whose tags are offered too.
    func refresh(recents: [String], notes: [String] = [], done: @escaping () -> Void) {
        generation += 1
        let g = generation
        let root = NoteLibrary.root
        queue.async { [weak self] in
            let fm = FileManager.default
            var seen = Set<String>()
            var out: [Entry] = []
            var tagSet: [String: Int] = [:]
            func add(_ url: URL, _ kind: FolderChoice.Kind) {
                let u = url.standardizedFileURL
                guard seen.insert(u.path).inserted else { return }
                out.append(FolderIndex.entry(FolderChoice(url: u, kind: kind)))
            }
            for p in recents where fm.fileExists(atPath: p) { add(URL(fileURLWithPath: p, isDirectory: true), .recent) }
            // The Munja folder, all the way down (folders and the tags on its notes).
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
            add(root, .library)
            if let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .tagNamesKey],
                                     options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                var n = 0
                for case let u as URL in e {
                    n += 1
                    if n > 20000 { break }
                    let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .tagNamesKey])
                    if v?.isDirectory == true { add(u, .library) }
                    else if u.pathExtension.lowercased() == "md" { for t in v?.tagNames ?? [] { tagSet[t, default: 0] += 1 } }
                }
            }
            for p in notes where !p.hasPrefix(root.path + "/") {
                var u = URL(fileURLWithPath: p)
                u.removeAllCachedResourceValues()
                for t in (try? u.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? [] { tagSet[t, default: 0] += 1 }
            }
            // Projects: two levels under the usual code folders.
            let home = URL(fileURLWithPath: NoteLibrary.home, isDirectory: true)
            let bases: [URL]
            if NoteLibrary.rootOverride != nil {
                bases = NoteLibrary.projectsOverride.map { [$0] } ?? []
            } else {
                bases = FolderIndex.projectRoots.map { home.appendingPathComponent($0, isDirectory: true) }
            }
            for base in bases {
                guard let level1 = FolderIndex.subfolders(base) else { continue }
                add(base, .project)
                for d in level1 {
                    add(d, .project)
                    for d2 in FolderIndex.subfolders(d) ?? [] { add(d2, .project) }
                }
            }
            let tags = tagSet.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
            DispatchQueue.main.async {
                guard let self, self.generation == g else { return }
                self.entries = out
                self.tags = tags
                self.ready = true
                done()
            }
        }
    }

    static func subfolders(_ dir: URL) -> [URL]? {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey], options: [.skipsHiddenFiles]) else { return nil }
        return items.filter {
            let v = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            return v?.isDirectory == true && v?.isPackage != true && !skip.contains($0.lastPathComponent)
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    static func entry(_ c: FolderChoice) -> Entry {
        let key = Fuzzy.key(c.display.replacingOccurrences(of: " › ", with: "/"))
        var last = 0
        for (i, b) in key.enumerated() where b == UInt8(ascii: "/") { last = i + 1 }
        return Entry(choice: c, key: key, lastStart: last, mask: Fuzzy.mask(key), length: key.count)
    }

    // MARK: Searching

    /// Folders for what's typed in the sheet's folder field. Empty: recent places,
    /// then the Munja folder's. "~/..." or "/...": that path's subfolders, as a
    /// shell completes them. Anything else: fuzzy over every folder, plus a
    /// "New folder" row (in the Munja folder; "a/b" makes b inside Munja › a).
    func search(_ raw: String, recents: [String], limit: Int = 60) -> [FolderChoice] {
        let q = raw.trimmingCharacters(in: .whitespaces)
        if q.isEmpty {
            var out: [FolderChoice] = []
            var seen = Set<String>()
            for p in recents where FileManager.default.fileExists(atPath: p) {
                let c = FolderChoice(url: URL(fileURLWithPath: p, isDirectory: true), kind: .recent)
                if seen.insert(c.url.path).inserted { out.append(c) }
            }
            for e in entries where e.choice.kind == .library && seen.insert(e.choice.url.path).inserted {
                out.append(e.choice)
                if out.count >= limit { break }
            }
            if out.isEmpty { out.append(FolderChoice(url: NoteLibrary.root, kind: .library)) }
            return out
        }
        if q.hasPrefix("~") || q.hasPrefix("/") { return completePath(q, limit: limit) }

        var results: [(index: Int, score: Double)] = []
        let tokens = q.lowercased().split(separator: " ").map { Fuzzy.key(String($0)) }
        let need = tokens.reduce(UInt64(0)) { $0 | Fuzzy.mask($1) }
        let recentRank = Dictionary(recents.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        var bestMatch = 0.0
        for (i, e) in entries.enumerated() where e.mask & need == need {
            guard var s = Fuzzy.score(tokens, e.key, lastStart: e.lastStart) else { continue }
            bestMatch = max(bestMatch, s / Double(max(1, tokens.count)))
            if let r = recentRank[e.choice.url.path] { s += 12 - Double(min(r, 10)) }
            if e.choice.kind == .library { s += 4 }
            results.append((i, s))
        }
        results.sort { $0.score != $1.score ? $0.score > $1.score : entries[$0.index].length < entries[$1.index].length }
        var out = results.prefix(limit).map { entries[$0.index].choice }

        // A new folder in the Munja folder, unless one by that name is already offered.
        let rel = q.split(separator: "/").map { NoteLibrary.sanitize(String($0)) }.filter { !$0.isEmpty }
        if !rel.isEmpty {
            let url = rel.reduce(NoteLibrary.root) { $0.appendingPathComponent($1, isDirectory: true) }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                let c = FolderChoice(url: url, kind: .library)
                out.removeAll { $0 == c }
                out.insert(c, at: 0)
            } else {
                let new = FolderChoice(url: url, kind: .library, isNew: true)
                // First unless an existing folder matches well (its name, a
                // prefix, initials: not just a word somewhere in its path).
                out.insert(new, at: bestMatch >= 40 && !q.contains("/") ? min(3, out.count) : 0)
            }
        }
        return out
    }

    /// Shell-style completion of a typed path: the folder itself if it exists,
    /// its subfolders matching what follows the last "/", and a "New folder" row.
    private func completePath(_ q: String, limit: Int) -> [FolderChoice] {
        let expanded = (q as NSString).expandingTildeInPath
        let fm = FileManager.default
        var out: [FolderChoice] = []
        var isDir: ObjCBool = false
        let endsWithSlash = q.hasSuffix("/")
        let parentPath = endsWithSlash ? expanded : (expanded as NSString).deletingLastPathComponent
        let partial = endsWithSlash ? "" : (expanded as NSString).lastPathComponent
        if fm.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
            out.append(FolderChoice(url: URL(fileURLWithPath: expanded, isDirectory: true), kind: .path))
        }
        let parent = URL(fileURLWithPath: parentPath.isEmpty ? "/" : parentPath, isDirectory: true)
        let showHidden = partial.hasPrefix(".")
        if let items = try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
                                                     options: showHidden ? [] : [.skipsHiddenFiles]) {
            let token = Fuzzy.key(partial)
            var scored: [(URL, Double)] = []
            for u in items {
                let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                guard v?.isDirectory == true, v?.isPackage != true else { continue }
                let name = Fuzzy.key(u.lastPathComponent)
                if token.isEmpty { scored.append((u, 0)); continue }
                if let s = Fuzzy.score([token], name, lastStart: 0) { scored.append((u, s)) }
            }
            scored.sort { $0.1 != $1.1 ? $0.1 > $1.1
                : $0.0.lastPathComponent.localizedStandardCompare($1.0.lastPathComponent) == .orderedAscending }
            for (u, _) in scored.prefix(limit) {
                let c = FolderChoice(url: u, kind: .path)
                if !out.contains(c) { out.append(c) }
            }
        }
        if !partial.isEmpty, !(fm.fileExists(atPath: expanded, isDirectory: &isDir) && isDir.boolValue),
           fm.fileExists(atPath: parent.path) {
            let name = NoteLibrary.sanitize(partial)
            if !name.isEmpty {
                let new = FolderChoice(url: parent.appendingPathComponent(name, isDirectory: true), kind: .path, isNew: true)
                out.insert(new, at: out.first?.url.lastPathComponent.lowercased() == partial.lowercased() ? 1 : min(1, out.count))
            }
        }
        return out
    }

    /// Tags for the token being typed: known tags (recent first), minus those already given.
    func searchTags(_ token: String, recents: [String], excluding: [String], limit: Int = 30) -> [String] {
        var pool: [String] = []
        var seen = Set(excluding.map { $0.lowercased() })
        for t in recents + tags where seen.insert(t.lowercased()).inserted { pool.append(t) }
        let q = TagSyntax.clean(token).lowercased()
        guard !q.isEmpty else { return Array(pool.prefix(limit)) }
        let tok = [Fuzzy.key(q)]
        return pool.compactMap { t -> (String, Double)? in
            Fuzzy.score(tok, Fuzzy.key(t), lastStart: 0).map { (t, $0) }
        }.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
    }
}

/// Folder and tag matching, on lowercased UTF-8. Only real matches count:
/// the whole name, a prefix, a substring, initials ("kcb" for
/// kite-club-backend) or two pieces that each start a word ("devmun"
/// for developer/munja). Letters scattered through a name don't: they find
/// everything and mean nothing. A single letter matches only where a word starts.
enum Fuzzy {
    static func key(_ s: String) -> [UInt8] { Array(s.lowercased().utf8) }

    static func mask(_ k: [UInt8]) -> UInt64 {
        var m: UInt64 = 0
        for b in k { m |= 1 << UInt64(b & 63) }
        return m
    }

    @inline(__always) static func isSeparator(_ b: UInt8) -> Bool {
        b == 0x2F || b == 0x20 || b == 0x2D || b == 0x5F || b == 0x2E     // / space - _ .
    }

    /// Every token must match; nil if one doesn't.
    static func score(_ tokens: [[UInt8]], _ s: [UInt8], lastStart: Int) -> Double? {
        var total = 0.0
        for t in tokens where !t.isEmpty {
            guard let sc = s.withUnsafeBufferPointer({ sp in
                t.withUnsafeBufferPointer { tp in tokenScore(tp, sp, lastStart: lastStart) }
            }) else { return nil }
            total += sc
        }
        return total
    }

    static func tokenScore(_ t: UnsafeBufferPointer<UInt8>, _ s: UnsafeBufferPointer<UInt8>, lastStart: Int) -> Double? {
        let n = s.count, m = t.count
        let tail = n - lastStart
        if tail >= m, equal(t, s, at: lastStart) { return tail == m ? 100 : 80 }
        if find(t, s, from: lastStart, wordStart: true) { return 70 }
        if m == 1 { return find(t, s, from: 0, wordStart: true) ? 45 : nil }
        if find(t, s, from: lastStart, wordStart: false) { return 55 }
        if find(t, s, from: 0, wordStart: true) { return 45 }
        if initials(t, s, from: lastStart) { return 40 }
        if find(t, s, from: 0, wordStart: false) { return 35 }
        if initials(t, s, from: 0) { return 25 }
        if m >= 4, let second = twoPieces(t, s) { return second >= lastStart ? 41 : 20 }   // devmun: ~/developer/munja
        return nil
    }

    @inline(__always) static func isWordStart(_ s: UnsafeBufferPointer<UInt8>, _ i: Int) -> Bool {
        i == 0 || isSeparator(s[i - 1])
    }

    @inline(__always) static func equal(_ t: UnsafeBufferPointer<UInt8>, _ s: UnsafeBufferPointer<UInt8>, at i: Int) -> Bool {
        var k = 0
        while k < t.count { if s[i + k] != t[k] { return false }; k += 1 }
        return true
    }

    /// Does `t` occur in `s` at or after `from` (at a word start, if asked)?
    static func find(_ t: UnsafeBufferPointer<UInt8>, _ s: UnsafeBufferPointer<UInt8>, from: Int, wordStart: Bool) -> Bool {
        firstIndex(t, s, from: from, wordStart: wordStart) != nil
    }

    static func firstIndex(_ t: UnsafeBufferPointer<UInt8>, _ s: UnsafeBufferPointer<UInt8>, from: Int, wordStart: Bool) -> Int? {
        let m = t.count
        guard m > 0, from + m <= s.count else { return nil }
        let first = t[0]
        var i = from
        while i + m <= s.count {
            if s[i] == first, !wordStart || isWordStart(s, i), equal(t, s, at: i) { return i }
            i += 1
        }
        return nil
    }

    /// Each byte of `t` starts a word of `s`, in order.
    static func initials(_ t: UnsafeBufferPointer<UInt8>, _ s: UnsafeBufferPointer<UInt8>, from: Int) -> Bool {
        var j = 0, i = from
        while i < s.count, j < t.count {
            if s[i] == t[j], isWordStart(s, i) { j += 1 }
            i += 1
        }
        return j == t.count
    }

    /// `t` splits into two pieces, each found at a word start, the second after
    /// the first: where the second piece starts (latest such split wins).
    static func twoPieces(_ t: UnsafeBufferPointer<UInt8>, _ s: UnsafeBufferPointer<UInt8>) -> Int? {
        var best: Int?
        for k in 2...(t.count - 2) {
            let a = UnsafeBufferPointer(rebasing: t[..<k]), b = UnsafeBufferPointer(rebasing: t[k...])
            if let i = firstIndex(a, s, from: 0, wordStart: true), let j = firstIndex(b, s, from: i + k, wordStart: true) {
                best = max(best ?? j, j)
            }
        }
        return best
    }
}
