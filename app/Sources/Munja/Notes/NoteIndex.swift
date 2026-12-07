import AppKit

/// What ⌘P's actions do (the controller runs them).
enum PickAction: String {
    case newDraft, save, rename, reveal, revealFolder, stress, nextLook, mono, hud
}

/// Something ⌘P can find: a note, a folder to browse, a tag to filter by, an
/// action, a file or folder under a typed path. Everything used for matching
/// is worked out once, off the main thread.
struct PickEntry {
    enum Kind { case note, folder, tag, action, path, header, session }
    let kind: Kind
    /// Stable across rescans, so the highlight stays on the same thing.
    let id: String
    let title: String
    var detail = ""
    var tags: [String] = []
    var date: Date?
    /// Folders and tags: the notes in them.
    var count = 0
    var url: URL?
    /// The file or folder's path (notes, folders).
    var path = ""
    var action: PickAction?
    var symbol = ""
    var shortcut = ""
    var isFolder = false
    /// A handoff (an agent's, for a day), not a note you kept.
    var handoff = false
    /// ⌘J: the Rex pane a session row sends to (nil: where the cursor was).
    var pane: Rex.Pane?
    /// Drawn in the accent color: an agent that's done or wants you.
    var accent = false
    /// ⌘J: picked with ⌘ and this digit (⌘0 where the cursor was, ⌘1–⌘5 the top agents).
    var number: Int?

    /// Matched with Fuzzy (names, folders, tags, actions); `lastStart` is
    /// where the name starts after its folders.
    var key: [UInt8] = []
    var lastStart = 0
    var mask: UInt64 = 0
    /// The beginning of a note's text (lowercased UTF-8), matched by whole words.
    var body: [UInt8] = []
    var lowerTags: [String] = []
    /// The folder it is in (notes, folders), for scoping to a folder.
    var parent = ""

    init(kind: Kind, id: String, title: String) {
        self.kind = kind
        self.id = id
        self.title = title
    }

    static func header(_ title: String) -> PickEntry { PickEntry(kind: .header, id: "header:" + title, title: title) }
}

/// What's typed in the picker: words (fuzzy over names and folders, whole
/// words in the text), #tags given in full, and the #tag being typed.
struct PickQuery {
    var words: [[UInt8]] = []
    var masks: [UInt64] = []
    var tags: [String] = []
    var tagPrefix: String?

    var isEmpty: Bool { words.isEmpty && tags.isEmpty && tagPrefix == nil }

    init(_ raw: String) {
        let tokens = TagSyntax.tokens(raw)
        let typing = !TagSyntax.trailingToken(raw).text.isEmpty
        for (i, t) in tokens.enumerated() {
            if t.hasPrefix("#") {
                let tag = TagSyntax.clean(t).lowercased()
                if typing, i == tokens.count - 1 { tagPrefix = tag } else if !tag.isEmpty { tags.append(tag) }
            } else {
                let w = String(t.filter { !TagSyntax.isQuote($0) })
                guard !w.isEmpty else { continue }
                let k = Fuzzy.key(w)
                words.append(k)
                masks.append(Fuzzy.mask(k))
            }
        }
    }
}

/// Everything ⌘P searches: what you saved. Every .md in the Munja folder (all
/// the way down) and the notes Munja knows elsewhere, their folders and Finder
/// tags. Rescanned off the main thread each time the picker opens (only
/// changed files are read again); the picker shows what it has at once and
/// merges the rest in.
final class NoteIndex {
    struct Sources {
        let root: URL
        let known: [KnownNote]
        /// The note the draft is: never expired out from under it.
        var keep: String?
    }

    /// One scan's results, swapped in whole on the main thread.
    struct Snapshot {
        var notes: [PickEntry] = []
        var folders: [PickEntry] = []
        var tags: [PickEntry] = []
        /// Notes, newest first (the start of "Recent").
        var recent: [PickEntry] = []
        /// Handoffs of the last day, newest first.
        var handoffs: [PickEntry] = []
        /// The folders "Folders" lists with nothing typed: the Munja folder,
        /// the folders in it by name, then folders of notes kept elsewhere.
        var topFolders: [PickEntry] = []
        var table = SearchTable()
    }

    private var snap = Snapshot()
    var notes: [PickEntry] { snap.notes }
    var folders: [PickEntry] { snap.folders }
    var tags: [PickEntry] { snap.tags }
    private(set) var root = ""
    private(set) var ready = false
    private(set) var scanMs = 0.0
    var count: Int { snap.table.items.count }

    private var generation = 0
    private let queue = DispatchQueue(label: "com.davidkim.munja.notes", qos: .userInitiated)

    // The queue's own caches.
    private struct Head { let mtime: Double; let text: String; let source: String? }
    private var heads: [String: Head] = [:]

    static let headBytes = 1200

    /// Forget everything (the sources changed); a scan in flight is dropped.
    func clear() {
        generation += 1
        snap = Snapshot()
        root = ""
        ready = false
    }

    /// Rescan; `done` runs on the main thread.
    func refresh(_ src: Sources, done: @escaping () -> Void) {
        generation += 1
        let g = generation
        queue.async { [weak self] in
            guard let self else { return }
            let t0 = CACurrentMediaTime()
            let scan = self.scan(src)
            let ms = (CACurrentMediaTime() - t0) * 1000
            DispatchQueue.main.async {
                guard self.generation == g else { return }
                self.snap = scan
                self.root = src.root.standardizedFileURL.path
                self.ready = true
                self.scanMs = ms
                DebugLog.add(String(format: "note index: %d notes, %d folders, %d tags in %.1f ms (%d KB to search)",
                                    scan.notes.count, scan.folders.count, scan.tags.count,
                                    ms, scan.table.arena.count / 1024))
                done()
            }
        }
    }

    // MARK: Scanning (on the queue)

    private func scan(_ src: Sources) -> Snapshot {
        let fm = FileManager.default
        let rootPath = src.root.standardizedFileURL.path
        var notes: [PickEntry] = []
        var seen = Set<String>()
        var folderPaths: [String] = [rootPath]
        var outside = Set<String>()
        var counts: [String: Int] = [:]
        var latest: [String: Date] = [:]
        var tagCounts: [String: (name: String, n: Int)] = [:]
        let opened = Dictionary(src.known.map { ($0.path, $0.at) }, uniquingKeysWith: max)
        var alive = Set<String>()

        /// A handoff (`created` set) is dated by when it was made, matched
        /// under "handoff/<project>/", and counted in no folder.
        func addNote(_ u: URL, mtime: Date?, tagNames: [String], created: Date? = nil) {
            let path = u.standardizedFileURL.path
            guard seen.insert(path).inserted else { return }
            alive.insert(path)
            let m = mtime?.timeIntervalSinceReferenceDate ?? 0
            let head: String, source: String?
            if let h = heads[path], h.mtime == m { head = h.text; source = h.source } else {
                head = NoteIndex.readHead(u)
                source = NoteRules.source(u)
                heads[path] = Head(mtime: m, text: head, source: source)
            }
            let folder = (path as NSString).deletingLastPathComponent
            let name = u.deletingPathExtension().lastPathComponent
            let isHandoff = created != nil
            let display = isHandoff ? "Handoffs" : NoteLibrary.display(URL(fileURLWithPath: folder, isDirectory: true), root: rootPath)
            let project = tagNames.first { $0.lowercased() != Handoffs.tag }
            let pre = isHandoff ? Fuzzy.key("handoff/" + (project.map { $0 + "/" } ?? ""))
                : Fuzzy.key(display.replacingOccurrences(of: " › ", with: "/") + "/")
            var e = PickEntry(kind: .note, id: path, title: name)
            e.handoff = isHandoff
            // Who made it, quietly: "Munja › prompts · codex"; a handoff: "from codex".
            if isHandoff { e.detail = source.map { "from " + $0 } ?? "handoff" }
            else { e.detail = source.map { display + " · " + $0 } ?? display }
            e.tags = tagNames
            e.lowerTags = tagNames.map { $0.lowercased() }
            let at = opened[path].map { Date(timeIntervalSinceReferenceDate: $0) } ?? .distantPast
            let date = created ?? max(mtime ?? .distantPast, at)
            e.date = date
            e.url = u.standardizedFileURL
            e.path = path
            e.key = pre + Fuzzy.key(name)
            e.lastStart = pre.count
            e.mask = Fuzzy.mask(e.key)
            e.body = Fuzzy.key(head)
            e.parent = folder
            notes.append(e)
            for t in tagNames {
                let k = t.lowercased()
                tagCounts[k] = (tagCounts[k]?.name ?? t, (tagCounts[k]?.n ?? 0) + 1)
            }
            if isHandoff { return }
            // Count it in its folder and every folder above it in the Munja folder.
            var f = folder
            while true {
                counts[f, default: 0] += 1
                latest[f] = max(latest[f] ?? .distantPast, date)
                guard f.hasPrefix(rootPath + "/") else { break }
                f = (f as NSString).deletingLastPathComponent
            }
        }

        let keys: [URLResourceKey] = [.isDirectoryKey, .tagNamesKey, .contentModificationDateKey]
        if let en = fm.enumerator(at: src.root, includingPropertiesForKeys: keys,
                                  options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            var n = 0
            for case let u as URL in en {
                n += 1
                if n > 20000 { break }
                let v = try? u.resourceValues(forKeys: Set(keys))
                if v?.isDirectory == true { folderPaths.append(u.standardizedFileURL.path) }
                else if u.pathExtension.lowercased() == "md" {
                    addNote(u, mtime: v?.contentModificationDate, tagNames: v?.tagNames ?? [])
                }
            }
        }
        // Handoffs: the last day's; older ones go to the Trash (not the draft's).
        var trashed = 0
        let hkeys: [URLResourceKey] = [.isRegularFileKey, .tagNamesKey, .contentModificationDateKey, .creationDateKey]
        let now = Date()
        for u in (try? fm.contentsOfDirectory(at: Handoffs.folder(in: src.root), includingPropertiesForKeys: hkeys,
                                              options: [.skipsHiddenFiles])) ?? [] where u.pathExtension.lowercased() == "md" {
            guard let v = try? u.resourceValues(forKeys: Set(hkeys)), v.isRegularFile == true else { continue }
            let created = v.creationDate ?? v.contentModificationDate ?? now
            if Handoffs.isExpired(created: created, now: now) {
                if u.standardizedFileURL.path != src.keep, (try? fm.trashItem(at: u, resultingItemURL: nil)) != nil { trashed += 1 }
                continue
            }
            addNote(u, mtime: v.contentModificationDate, tagNames: v.tagNames ?? [], created: created)
        }
        if trashed > 0 { DispatchQueue.main.async { DebugLog.add("handoffs: \(trashed) older than a day moved to the Trash") } }

        // Notes saved or opened elsewhere (a project's docs, say).
        for k in src.known where !k.path.hasPrefix(rootPath + "/") {
            let u = URL(fileURLWithPath: k.path)
            guard let v = try? u.resourceValues(forKeys: [.isRegularFileKey, .tagNamesKey, .contentModificationDateKey]),
                  v.isRegularFile == true else { continue }
            addNote(u, mtime: v.contentModificationDate, tagNames: v.tagNames ?? [])
            outside.insert((u.standardizedFileURL.path as NSString).deletingLastPathComponent)
        }

        var folders: [PickEntry] = []
        var listed = Set<String>()
        for p in folderPaths + outside.sorted() where listed.insert(p).inserted {
            folders.append(NoteIndex.folderEntry(p, root: rootPath, count: counts[p] ?? 0, latest: latest[p]))
        }
        let tags = tagCounts.values.sorted { $0.n != $1.n ? $0.n > $1.n : $0.name < $1.name }.map { t -> PickEntry in
            var e = PickEntry(kind: .tag, id: "tag:" + t.name.lowercased(), title: t.name)
            e.count = t.n
            e.key = Fuzzy.key(t.name)
            e.mask = Fuzzy.mask(e.key)
            return e
        }

        heads = heads.filter { alive.contains($0.key) }

        // What a keystroke searches, in one table; the entries keep only what rows show.
        var out = Snapshot()
        var table = SearchTable()
        func add(_ list: [PickEntry], _ kind: SearchTable.Kind) -> [PickEntry] {
            list.map { e in
                table.add(e, kind)
                var lean = e
                if kind != .tag { lean.key = []; lean.body = [] }
                return lean
            }
        }
        out.notes = add(notes, .note)
        out.folders = add(folders, .folder)
        out.tags = add(tags, .tag)
        out.table = table
        let byDate = out.notes.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        out.recent = Array(byDate.lazy.filter { !$0.handoff }.prefix(8))
        out.handoffs = byDate.filter(\.handoff)
        // Folders by name once here (localized comparison is slow for a keystroke).
        out.folders.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        func rank(_ e: PickEntry) -> Int { e.path == rootPath ? 0 : (e.parent == rootPath ? 1 : 2) }
        out.topFolders = out.folders.filter { f in
            if f.path == rootPath { return true }
            return f.path.hasPrefix(rootPath + "/") ? f.parent == rootPath : f.count > 0
        }
        out.topFolders.sort { a, b in
            rank(a) != rank(b) ? rank(a) < rank(b) : a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
        return out
    }

    static func folderEntry(_ path: String, root: String, count: Int, latest: Date?) -> PickEntry {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let display = NoteLibrary.display(url, root: root)
        var e = PickEntry(kind: .folder, id: "folder:" + path, title: display == "Munja" ? "Munja" : url.lastPathComponent)
        if display == "Munja" { e.detail = NoteLibrary.tildePath(path) }
        else if let r = display.range(of: " › ", options: .backwards) { e.detail = String(display[..<r.lowerBound]) }
        else { e.detail = (display as NSString).deletingLastPathComponent }
        e.url = url
        e.path = path
        e.count = count
        e.date = latest
        e.key = Fuzzy.key(display.replacingOccurrences(of: " › ", with: "/"))
        for (i, b) in e.key.enumerated() where b == UInt8(ascii: "/") { e.lastStart = i + 1 }
        e.mask = Fuzzy.mask(e.key)
        e.parent = (path as NSString).deletingLastPathComponent
        return e
    }

    static func readHead(_ u: URL) -> String {
        guard let h = try? FileHandle(forReadingFrom: u) else { return "" }
        defer { try? h.close() }
        let d = (try? h.read(upToCount: headBytes)) ?? Data()
        return String(decoding: d, as: UTF8.self)
    }

    // MARK: Searching (main thread, every keystroke)

    /// With nothing typed: the newest handoffs, recent notes, the folders to
    /// browse, then the actions.
    func home(actions: [PickEntry]) -> [PickEntry] {
        var out: [PickEntry] = []
        if !snap.handoffs.isEmpty { out.append(.header("Handoffs")); out += snap.handoffs.prefix(3) }
        if !snap.recent.isEmpty { out.append(.header("Recent")); out += snap.recent }
        if !snap.topFolders.isEmpty { out.append(.header("Folders")); out += snap.topFolders.prefix(12) }
        if !actions.isEmpty { out.append(.header("Actions")); out += actions }
        return out
    }

    /// In a folder with nothing typed: its folders by name, then its notes, newest first.
    func browse(_ scope: String) -> [PickEntry] {
        let subs = folders.filter { $0.parent == scope && $0.path != scope }     // by name already
        let here = notes.filter { $0.parent == scope }.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        if subs.isEmpty || here.isEmpty { return subs + here }
        return [.header("Folders")] + subs + [.header("Notes")] + here
    }

    /// Everything that matches, best first. In a folder (`scope`): its notes
    /// and folders, all the way down. A #tag being typed lists matching tags
    /// first. The loop runs over the search table: numbers and one byte
    /// arena, nothing reference-counted, nothing allocated per item.
    func search(_ q: PickQuery, scope: String?, actions: [PickEntry], limit: Int = 80) -> [PickEntry] {
        let now = Date().timeIntervalSinceReferenceDate
        let hasTags = !q.tags.isEmpty || q.tagPrefix != nil
        let hasWords = !q.words.isEmpty
        let scopePrefix = scope.map { $0 + "/" }
        @inline(__always) func recency(_ d: Double) -> Double { d == 0 ? 0 : 6 / (1 + max(0, now - d) / 259_200) }

        // The query's words in one buffer too.
        var qa: [UInt8] = []
        var qw: [(start: Int, len: Int, mask: UInt64)] = []
        for (i, w) in q.words.enumerated() { qw.append((qa.count, w.count, q.masks[i])); qa += w }

        var hits: [SearchTable.Hit] = []
        hits.reserveCapacity(512)
        let entries = snap.table.entries
        snap.table.arena.withUnsafeBufferPointer { a in
            qa.withUnsafeBufferPointer { qb in
                snap.table.items.withUnsafeBufferPointer { items in
                    for it in items {
                        let bonus: Double
                        switch it.kind {
                        case .note:
                            if let sp = scopePrefix, entries[Int(it.entry)].handoff || !entries[Int(it.entry)].path.hasPrefix(sp) { continue }
                            if hasTags {
                                let lt = entries[Int(it.entry)].lowerTags
                                if !q.tags.allSatisfy(lt.contains) { continue }
                                if let p = q.tagPrefix, !lt.contains(where: { $0.hasPrefix(p) }) { continue }
                            }
                            bonus = 6 + recency(it.date)
                        case .folder:
                            guard hasWords, !hasTags else { continue }
                            if let sp = scopePrefix, !entries[Int(it.entry)].path.hasPrefix(sp) { continue }
                            bonus = 5 + recency(it.date) / 2
                        case .tag:
                            // A word that names a tag offers it as a filter.
                            guard qw.count == 1, !hasTags, scope == nil,
                                  let s = SearchTable.score(it, a, qb, qw), s >= 70 else { continue }
                            hits.append(SearchTable.Hit(entry: it.entry, score: s - 4, date: it.date))
                            continue
                        }
                        guard let s = SearchTable.score(it, a, qb, qw) else { continue }
                        hits.append(SearchTable.Hit(entry: it.entry, score: s + bonus, date: it.date))
                    }
                }
            }
        }
        hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.date > $1.date }
        var out: [(e: PickEntry, s: Double, d: Double)] = hits.prefix(limit).map { (entries[Int($0.entry)], $0.score, $0.date) }

        // Tags being typed: the tags themselves first, to complete.
        if let p = q.tagPrefix {
            let tok = Fuzzy.key(p)
            for t in tags where !q.tags.contains(t.title.lowercased()) {
                if p.isEmpty { out.append((t, 1000 + Double(t.count) / 1000, 0)); continue }
                if let s = Fuzzy.score([tok], t.key, lastStart: 0) { out.append((t, 1000 + s, 0)) }
            }
        }
        if hasWords, !hasTags, scope == nil {
            for e in actions {
                var total = 0.0
                for w in q.words {
                    guard let s = Fuzzy.score([w], e.key, lastStart: 0) else { total = -1; break }
                    total += s
                }
                if total >= 0 { out.append((e, total + 2, 0)) }
            }
        }
        out.sort { $0.s != $1.s ? $0.s > $1.s : $0.d > $1.d }
        return out.prefix(limit).map(\.e)
    }
}

/// The search's view of the index: per item, where its name key and text are
/// in one shared byte arena, plus a few numbers.
struct SearchTable {
    enum Kind: UInt8 { case note, folder, tag }
    struct Item {
        var entry: Int32
        var kind: Kind
        var keyStart: Int32 = 0, keyLen: Int32 = 0, lastStart: Int32 = 0
        var bodyStart: Int32 = 0, bodyLen: Int32 = 0
        var mask: UInt64 = 0
        var date: Double = 0
    }
    struct Hit {
        var entry: Int32
        var score: Double
        var date: Double
    }

    var items: [Item] = []
    var arena: [UInt8] = []
    var entries: [PickEntry] = []

    mutating func add(_ e: PickEntry, _ kind: Kind) {
        var it = Item(entry: Int32(entries.count), kind: kind)
        it.keyStart = Int32(arena.count); arena += e.key; it.keyLen = Int32(e.key.count)
        it.lastStart = Int32(e.lastStart)
        it.bodyStart = Int32(arena.count); arena += e.body; it.bodyLen = Int32(e.body.count)
        it.mask = e.mask
        it.date = e.date?.timeIntervalSinceReferenceDate ?? 0
        items.append(it)
        var lean = e
        lean.key = []
        lean.body = []
        entries.append(lean)
    }

    /// Every word must match: fuzzy in the name and folders, or (worth less)
    /// as the start of a word in the note's text.
    @inline(__always)
    static func score(_ it: Item, _ a: UnsafeBufferPointer<UInt8>, _ qb: UnsafeBufferPointer<UInt8>,
                      _ qw: [(start: Int, len: Int, mask: UInt64)]) -> Double? {
        var total = 0.0
        for w in qw {
            let word = UnsafeBufferPointer(rebasing: qb[w.start..<(w.start + w.len)])
            if it.keyLen > 0, it.mask & w.mask == w.mask {
                let k = Int(it.keyStart)
                let key = UnsafeBufferPointer(rebasing: a[k..<(k + Int(it.keyLen))])
                if let s = Fuzzy.tokenScore(word, key, lastStart: Int(it.lastStart)) { total += s; continue }
            }
            if it.bodyLen > 0 {
                let b = Int(it.bodyStart)
                let body = UnsafeBufferPointer(rebasing: a[b..<(b + Int(it.bodyLen))])
                if Fuzzy.wordIndex(word, body) != nil { total += 12; continue }
            }
            return nil
        }
        return total
    }
}

/// Row dates: "now", "5m", "3h", "2d", "Dec 3".
enum Snippet {
    private static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMd")
        return f
    }()
    private static let yearFormat: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("yMMMd")
        return f
    }()

    /// "now", "5m", "3h", "2d", "Dec 3", "Dec 3, 2025".
    static func when(_ d: Date?, now: Date) -> String {
        guard let d, d > .distantPast else { return "" }
        let s = now.timeIntervalSince(d)
        if s < 60 { return "now" }
        if s < 3600 { return "\(Int(s / 60))m" }
        if s < 86400 { return "\(Int(s / 3600))h" }
        if s < 7 * 86400 { return "\(Int(s / 86400))d" }
        let cal = Calendar.current
        return cal.component(.year, from: d) == cal.component(.year, from: now) ? dayFormat.string(from: d) : yearFormat.string(from: d)
    }
}

extension Fuzzy {
    /// Where `t` starts a word in `s` (after a byte that isn't an ASCII letter
    /// or digit), for matching in a note's text.
    static func wordIndex(_ tp: UnsafeBufferPointer<UInt8>, _ sp: UnsafeBufferPointer<UInt8>) -> Int? {
        let m = tp.count, n = sp.count
        guard m > 0, m <= n, let sb = sp.baseAddress, let tb = tp.baseAddress else { return nil }
        var i = 0
        while i + m <= n {
            guard let hit = memchr(sb + i, Int32(tb[0]), n - m + 1 - i) else { return nil }
            let j = sb.distance(to: hit.assumingMemoryBound(to: UInt8.self))
            if j == 0 || !isWordByte(sb[j - 1]), memcmp(sb + j, tb, m) == 0 { return j }
            i = j + 1
        }
        return nil
    }

    /// Letters and digits, and any byte of a non-ASCII character.
    @inline(__always) static func isWordByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A) || b >= 0x80
    }
}
