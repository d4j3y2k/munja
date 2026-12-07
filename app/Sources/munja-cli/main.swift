import Foundation
import MunjaCore

// `munja`: how agents save notes into Munja and find the ones there.
//
// It writes only new notes, only inside the Munja folder, with the same rules
// as ⌘S (names, Finder tags, safe writes), so a note an agent saves is like
// one you saved. It never edits, moves or deletes a note, and never writes
// Munja's own files (state.json, draft.md); it reads them. Handoffs are new
// files too, in the Munja folder's hidden .handoffs; the app expires them.
//
// MUNJA_NOTES_FOLDER and MUNJA_DATA_FOLDER point it somewhere else (tests).

let env = ProcessInfo.processInfo.environment
let fm = FileManager.default

var root: URL {
    if let p = env["MUNJA_NOTES_FOLDER"], !p.isEmpty {
        return URL(fileURLWithPath: (p as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
    }
    return MunjaPlaces.notesFolder
}
var dataFolder: URL {
    if let p = env["MUNJA_DATA_FOLDER"], !p.isEmpty {
        return URL(fileURLWithPath: (p as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
    }
    return MunjaPlaces.dataFolder
}

// MARK: Output

func out(_ s: String) { FileHandle.standardOutput.write(Data((s + "\n").utf8)) }
func err(_ s: String) { FileHandle.standardError.write(Data(("munja: " + s + "\n").utf8)) }
func fail(_ s: String, code: Int32 = 1) -> Never { err(s); exit(code) }

func json(_ v: Any) -> String {
    let d = (try? JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
    return String(decoding: d, as: UTF8.self)
}

func tilde(_ p: String) -> String {
    let home = fm.homeDirectoryForCurrentUser.standardizedFileURL.path
    return p == home ? "~" : p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p
}

let iso: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
}()

/// The note's folder as ⌘P shows it: "Munja", "Munja › ideas".
func display(_ folder: String) -> String {
    folder.isEmpty ? "Munja" : "Munja › " + folder.split(separator: "/").joined(separator: " › ")
}

/// Permission problems get one line that says what to do.
func explain(_ error: Error, writing what: String) -> Never {
    let code = (error as? POSIXError)?.code.rawValue
        ?? ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError).map { Int32($0.code) }
        ?? 0
    let cocoaDenied = (error as NSError).domain == NSCocoaErrorDomain
        && [NSFileWriteNoPermissionError, NSFileWriteVolumeReadOnlyError].contains((error as NSError).code)
    if code == EPERM || code == EACCES || code == EROFS || cocoaDenied {
        fail("""
        can't write \(what): permission denied.
          In Codex, the Munja folder must be a writable root: add it to [sandbox_workspace_write] writable_roots in ~/.codex/config.toml (\(tilde(root.path))).
          macOS may also be asking, once per app, to allow access to the Documents folder.
          Tell the user; don't save the note anywhere else.
        """)
    }
    fail("can't write \(what): \(error.localizedDescription)")
}

// MARK: Reading the Munja folder

struct Note {
    let url: URL
    let folder: String          // relative to the Munja folder, "" for the top
    let name: String
    let tags: [String]
    let modified: Date
    let bytes: Int
    var relative: String { folder.isEmpty ? url.lastPathComponent : folder + "/" + url.lastPathComponent }
    var source: String? { NoteRules.source(url) }

    var dict: [String: Any] {
        ["path": url.path, "relative": relative, "folder": folder, "name": name, "tags": tags,
         "modified": iso.string(from: modified), "bytes": bytes, "source": source ?? NSNull()]
    }
}

struct Library {
    var notes: [Note] = []
    var folders: [String] = [""]         // relative paths, the top first
}

func scan() -> Library {
    var lib = Library()
    let base = root.path
    let keys: [URLResourceKey] = [.isDirectoryKey, .tagNamesKey, .contentModificationDateKey, .fileSizeKey]
    guard let en = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                                 options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return lib }
    var n = 0
    for case let u as URL in en {
        n += 1
        if n > 20000 { break }
        let v = try? u.resourceValues(forKeys: Set(keys))
        let path = u.standardizedFileURL.path
        guard path.hasPrefix(base + "/") else { continue }
        let rel = String(path.dropFirst(base.count + 1))
        if v?.isDirectory == true { lib.folders.append(rel); continue }
        guard u.pathExtension.lowercased() == "md" else { continue }
        let folder = (rel as NSString).deletingLastPathComponent
        lib.notes.append(Note(url: u.standardizedFileURL, folder: folder, name: u.deletingPathExtension().lastPathComponent,
                              tags: v?.tagNames ?? [], modified: v?.contentModificationDate ?? .distantPast,
                              bytes: v?.fileSize ?? 0))
    }
    lib.notes.sort { $0.modified > $1.modified }
    lib.folders = [""] + lib.folders.dropFirst().sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    return lib
}

/// Tag counts, most used first (the spelling used most wins).
func tagCounts(_ lib: Library) -> [(tag: String, n: Int)] {
    var byKey: [String: (tag: String, n: Int)] = [:]
    for note in lib.notes {
        for t in note.tags {
            let k = t.lowercased()
            byKey[k] = (byKey[k]?.tag ?? t, (byKey[k]?.n ?? 0) + 1)
        }
    }
    return byKey.values.sorted { $0.n != $1.n ? $0.n > $1.n : $0.tag.localizedStandardCompare($1.tag) == .orderedAscending }
}

func folderCounts(_ lib: Library) -> [(folder: String, n: Int)] {
    var counts: [String: Int] = [:]
    for note in lib.notes { counts[note.folder, default: 0] += 1 }
    return lib.folders.map { ($0, counts[$0] ?? 0) }
}

/// A folder as given ("prompts", "Ideas/later", "~/Documents/Munja/prompts")
/// to a path relative to the Munja folder: the part that exists, spelled as on
/// disk, and the parts that don't exist yet. Exits if it's outside the Munja folder.
func resolveFolder(_ given: String, _ lib: Library) -> (existing: String, missing: [String]) {
    var s = (given as NSString).expandingTildeInPath
    if s.hasPrefix("/") {
        let p = URL(fileURLWithPath: s, isDirectory: true).standardizedFileURL.path
        if p == root.path { return ("", []) }
        guard p.hasPrefix(root.path + "/") else {
            fail("notes go in the Munja folder (\(tilde(root.path))); \(given) is outside it")
        }
        s = String(p.dropFirst(root.path.count + 1))
    }
    var parts = s.split(separator: "/").map(String.init).filter { !$0.isEmpty && $0 != "." }
    if parts.first?.lowercased() == "munja", !lib.folders.contains(where: { $0.lowercased() == "munja" }) { parts.removeFirst() }
    if parts.contains("..") { fail("a folder can't contain \"..\"") }
    var existing = ""
    var i = 0
    while i < parts.count {
        let want = existing.isEmpty ? parts[i] : existing + "/" + parts[i]
        guard let hit = lib.folders.first(where: { $0.lowercased() == want.lowercased() }) else { break }
        existing = hit
        i += 1
    }
    return (existing, Array(parts[i...]).map(NoteRules.sanitize))
}

// MARK: Arguments

struct Args {
    var positional: [String] = []
    var values: [String: [String]] = [:]
    var flags: Set<String> = []

    init(_ argv: ArraySlice<String>, valued: Set<String>, flags known: Set<String>) {
        var it = argv.makeIterator()
        while let a = it.next() {
            if a == "--" { while let rest = it.next() { positional.append(rest) }; break }
            if a.hasPrefix("--") {
                var name = String(a.dropFirst(2))
                var inline: String?
                if let eq = name.firstIndex(of: "=") { inline = String(name[name.index(after: eq)...]); name = String(name[..<eq]) }
                if valued.contains(name) {
                    guard let v = inline ?? it.next() else { fail("--\(name) needs a value", code: 2) }
                    values[name, default: []].append(v)
                } else if known.contains(name) {
                    flags.insert(name)
                } else {
                    fail("unknown option --\(name) (see munja help)", code: 2)
                }
            } else {
                positional.append(a)
            }
        }
    }
    func one(_ k: String) -> String? { values[k]?.last }
}

// MARK: Commands

/// --name, as a file name: required, ".md" dropped, characters a file name can't hold replaced.
func requiredName(_ a: Args, _ why: String) -> String {
    guard let rawName = a.one("name") else { fail("--name is required: \(why)", code: 2) }
    var name = rawName.trimmingCharacters(in: .whitespaces)
    if name.lowercased().hasSuffix(".md") { name = String(name.dropLast(3)) }
    name = NoteRules.sanitize(name)
    guard !name.isEmpty else { fail("--name is empty after removing characters a file name can't hold", code: 2) }
    return name
}

/// The text: a file argument, or stdin.
func inputText(_ a: Args, _ what: String, usage: String) -> String {
    let data: Data
    if let file = a.positional.first {
        guard let d = fm.contents(atPath: (file as NSString).expandingTildeInPath) else { fail("can't read \(file)") }
        data = d
    } else {
        guard isatty(0) == 0 else { fail("give the \(what)'s text on stdin or as a file: \(usage)", code: 2) }
        data = FileHandle.standardInput.readDataToEndOfFile()
    }
    guard data.count <= 4 << 20 else { fail("that's over 4 MB; a \(what) is text") }
    guard let text = String(data: data, encoding: .utf8) else { fail("the text isn't UTF-8") }
    guard text.contains(where: { !$0.isWhitespace }) else { fail("the \(what) is empty") }
    return text
}

/// Who's saving: --from, or Claude Code (which says so in its environment).
func source(_ a: Args) -> String? { a.one("from") ?? (env["CLAUDECODE"] == "1" ? "claude" : nil) }

func save(_ a: Args) {
    let lib = scan()
    let name = requiredName(a, "a short, specific name for the note (it's the file name, and what ⌘P matches first)")
    let text = inputText(a, "note", usage: "munja save --name … < note.md")

    // The folder: one that exists, unless the user asked for a new one.
    let (existing, missing) = resolveFolder(a.one("folder") ?? "", lib)
    if !missing.isEmpty && !a.flags.contains("new-folder") {
        let near = lib.folders.dropFirst().filter { f in missing.first.map { f.lowercased().contains($0.lowercased().prefix(3)) } ?? false }
        let list = (near.isEmpty ? Array(lib.folders.dropFirst()) : Array(near)).prefix(12).joined(separator: ", ")
        fail("""
        there's no folder \(([existing] + missing).filter { !$0.isEmpty }.joined(separator: "/")) in Munja.
          Folders: \(list.isEmpty ? "(none yet: only the top of the Munja folder)" : list)
          Use one of these, or pass --new-folder if the user asked for a new folder.
        """, code: 3)
    }
    let rel = ([existing] + missing).filter { !$0.isEmpty }.joined(separator: "/")
    let folder = rel.isEmpty ? root : root.appendingPathComponent(rel, isDirectory: true)

    // Tags: ones in use (spelled as they are), unless the user asked for new ones.
    let known = Dictionary(tagCounts(lib).map { ($0.tag.lowercased(), $0.tag) }, uniquingKeysWith: { a, _ in a })
    var tags: [String] = []
    var unknown: [String] = []
    for t in (a.values["tag"] ?? []).flatMap(TagSyntax.parse) where !tags.contains(where: { $0.lowercased() == t.lowercased() }) {
        if let k = known[t.lowercased()] { tags.append(k) } else { tags.append(t); unknown.append(t) }
    }
    if !unknown.isEmpty && !a.flags.contains("new-tag") {
        let list = tagCounts(lib).prefix(30).map { TagSyntax.written($0.tag) }.joined(separator: " ")
        fail("""
        no note has the tag \(unknown.map(TagSyntax.written).joined(separator: ", ")) yet.
          Tags in use: \(list.isEmpty ? "(none yet)" : list)
          Use one of these, or pass --new-tag if the user asked for a new tag.
        """, code: 3)
    }

    let from = source(a)

    // The same text under the same name here already: that's the note.
    var n = 1
    while n < 1000 {
        let u = folder.appendingPathComponent(n == 1 ? "\(name).md" : "\(name) \(n).md")
        guard fm.fileExists(atPath: u.path) else { break }
        if fm.contents(atPath: u.path) == Data(text.utf8) {
            report(u, folder: rel, tags: NoteRules.tags(u), created: false, a)
            return
        }
        n += 1
    }

    // The Munja folder itself is made on the first save, as ⌘S would.
    if !missing.isEmpty || !fm.fileExists(atPath: folder.path) {
        do { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch { explain(error, writing: "the folder \(tilde(folder.path))") }
    }
    do {
        let u = try NoteRules.create(text, name: name, in: folder, tags: tags, source: from)
        report(u, folder: rel, tags: tags, created: true, a)
    } catch {
        explain(error, writing: "into \(tilde(folder.path))")
    }
}

func report(_ u: URL, folder: String, tags: [String], created: Bool, _ a: Args) {
    if a.flags.contains("json") {
        out(json(["path": u.path, "folder": folder, "name": u.deletingPathExtension().lastPathComponent,
                  "tags": tags, "created": created]))
        return
    }
    let where_ = display(folder) + " › " + u.deletingPathExtension().lastPathComponent
    let t = tags.isEmpty ? "" : "  " + TagSyntax.display(tags)
    out((created ? "Saved: " : "Already saved (same text): ") + where_ + t)
    out(u.path)
}

func list(_ a: Args) {
    let lib = scan()
    var notes = lib.notes
    if let f = a.one("folder") {
        let (existing, missing) = resolveFolder(f, lib)
        if !missing.isEmpty { fail("there's no folder \(f) in Munja (munja folders lists them)", code: 3) }
        if !existing.isEmpty { notes = notes.filter { $0.folder == existing || $0.folder.hasPrefix(existing + "/") } }
    }
    let want = (a.values["tag"] ?? []).flatMap(TagSyntax.parse).map { $0.lowercased() }
    if !want.isEmpty {
        notes = notes.filter { n in let have = Set(n.tags.map { $0.lowercased() }); return want.allSatisfy(have.contains) }
    }
    if a.flags.contains("json") { out(json(notes.map(\.dict))); return }
    if notes.isEmpty { out("(no notes)"); return }
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd HH:mm"
    for n in notes {
        var line = n.relative
        if !n.tags.isEmpty { line += "  " + TagSyntax.display(n.tags) }
        line += "  " + df.string(from: n.modified)
        if let s = n.source { line += "  (by \(s))" }
        out(line)
    }
}

func read(_ a: Args) {
    guard let q = a.positional.first else { fail("which note? munja read <name or path>", code: 2) }
    let u = find(q)
    guard let d = fm.contents(atPath: u.path) else { fail("can't read \(tilde(u.path))") }
    FileHandle.standardOutput.write(d)
}

/// A note by path (absolute, ~, relative to here or to the Munja folder) or by name.
func find(_ q: String) -> URL {
    let expanded = (q as NSString).expandingTildeInPath
    var candidates = [expanded, expanded + ".md"]
    if !expanded.hasPrefix("/") {
        candidates += [root.appendingPathComponent(q).path, root.appendingPathComponent(q + ".md").path]
    }
    for c in candidates {
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: c, isDirectory: &isDir), !isDir.boolValue { return URL(fileURLWithPath: c).standardizedFileURL }
    }
    let lib = scan()
    var name = q
    if name.lowercased().hasSuffix(".md") { name = String(name.dropLast(3)) }
    let exact = lib.notes.filter { $0.name.lowercased() == name.lowercased() }
    if exact.count == 1 { return exact[0].url }
    let pool = exact.isEmpty ? lib.notes.filter { $0.name.lowercased().contains(name.lowercased()) } : exact
    if pool.count == 1 { return pool[0].url }
    if pool.isEmpty {
        // A handoff by name, the newest if several.
        if let h = scanHandoffs().first(where: { $0.name.lowercased() == name.lowercased() })
            ?? scanHandoffs().first(where: { $0.name.lowercased().contains(name.lowercased()) }) { return h.url }
        fail("no note named \(q) in Munja (munja list shows them all; munja handoffs, the handoffs)")
    }
    fail("\(q) could be any of these; give the path:\n" + pool.prefix(10).map { "  " + $0.relative }.joined(separator: "\n"))
}

func draft(_ a: Args) {
    let d = dataFolder
    let text = (try? String(contentsOf: d.appendingPathComponent("draft.md"), encoding: .utf8)) ?? ""
    if a.flags.contains("json") {
        var note: Any = NSNull()
        if let s = try? Data(contentsOf: d.appendingPathComponent("state.json")),
           let o = try? JSONSerialization.jsonObject(with: s) as? [String: Any],
           let p = o["notePath"] as? String, !p.isEmpty { note = p }
        out(json(["text": text, "note": note]))
        return
    }
    FileHandle.standardOutput.write(Data(text.utf8))
}

func folders(_ a: Args) {
    let c = folderCounts(scan())
    if a.flags.contains("json") { out(json(c.map { ["folder": $0.folder, "notes": $0.n] })); return }
    for (f, n) in c { out("\(f.isEmpty ? "(top of the Munja folder)" : f)  \(n) note\(n == 1 ? "" : "s")") }
}

func tags(_ a: Args) {
    let c = tagCounts(scan())
    if a.flags.contains("json") { out(json(c.map { ["tag": $0.tag, "notes": $0.n] })); return }
    if c.isEmpty { out("(no tags yet)"); return }
    for (t, n) in c { out("#\(TagSyntax.written(t))  \(n) note\(n == 1 ? "" : "s")") }
}

// MARK: Handoffs: what an agent passes to the user's next session (a day long)

struct Handoff {
    let url: URL
    let name: String
    let tags: [String]
    let created: Date
    var project: String? { tags.first { $0.lowercased() != Handoffs.tag } }
    var source: String? { NoteRules.source(url) }

    var dict: [String: Any] {
        ["path": url.path, "name": name, "tags": tags, "project": project ?? NSNull(),
         "created": iso.string(from: created), "expires": iso.string(from: created + Handoffs.lifetime),
         "source": source ?? NSNull()]
    }
}

/// The handoffs of the last day, newest first. (Older ones are waiting for
/// the app to move them to the Trash; they don't count.)
func scanHandoffs() -> [Handoff] {
    let dir = Handoffs.folder(in: root)
    let keys: [URLResourceKey] = [.tagNamesKey, .creationDateKey, .isRegularFileKey]
    guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
    else { return [] }
    let now = Date()
    return items.compactMap { u -> Handoff? in
        guard u.pathExtension.lowercased() == "md", let v = try? u.resourceValues(forKeys: Set(keys)),
              v.isRegularFile == true, let created = v.creationDate,
              !Handoffs.isExpired(created: created, now: now) else { return nil }
        return Handoff(url: u.standardizedFileURL, name: u.deletingPathExtension().lastPathComponent,
                       tags: v.tagNames ?? [], created: created)
    }.sorted { $0.created > $1.created }
}

/// "now", "12 min ago", "3 h ago".
func ago(_ d: Date) -> String {
    let s = Date().timeIntervalSince(d)
    return s < 60 ? "now" : s < 3600 ? "\(Int(s / 60)) min ago" : "\(Int(s / 3600)) h ago"
}

/// The project named by --project (a name or a path), else the one this
/// directory is in (its git folder).
func projectName(_ a: Args) -> String? {
    if let p = a.one("project") {
        let t = p.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return nil }
        return t.contains("/") ? URL(fileURLWithPath: (t as NSString).expandingTildeInPath).standardizedFileURL.lastPathComponent : t
    }
    return Handoffs.project(of: URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true))?.name
}

func handoff(_ a: Args) {
    let name = requiredName(a, "what the handoff is about, short (\"Hub work\"): the user finds it in ⌘P by it")
    let text = inputText(a, "handoff", usage: "munja handoff --name … < handoff.md")
    let live = scanHandoffs()
    let known = tagCounts(scan()).map(\.tag) + live.flatMap(\.tags)
    let tags = Handoffs.tags(project: projectName(a), known: known)
    let dir = Handoffs.folder(in: root)

    // The same text under the same name already: that's the handoff.
    if let same = live.first(where: { $0.name.lowercased().hasPrefix(name.lowercased()) && fm.contents(atPath: $0.url.path) == Data(text.utf8) }) {
        reportHandoff(same.url, tags: same.tags, created: false, a)
        return
    }
    do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    catch { explain(error, writing: "the handoffs folder \(tilde(dir.path))") }
    do {
        let u = try NoteRules.create(text, name: name, in: dir, tags: tags, source: source(a))
        reportHandoff(u, tags: tags, created: true, a)
    } catch {
        explain(error, writing: "into \(tilde(dir.path))")
    }
}

func reportHandoff(_ u: URL, tags: [String], created: Bool, _ a: Args) {
    if a.flags.contains("json") {
        out(json(["path": u.path, "name": u.deletingPathExtension().lastPathComponent, "tags": tags, "created": created]))
        return
    }
    out((created ? "Handed off: " : "Already handed off (same text): ") + u.deletingPathExtension().lastPathComponent
        + "  " + TagSyntax.display(tags))
    out("  The user finds it in Munja with ⌘P (#handoff, newest first) for the next day; then it goes to the Trash.")
    out(u.path)
}

func handoffs(_ a: Args) {
    var list = scanHandoffs()
    if a.flags.contains("latest") {
        let want = projectName(a)
        let pick = want.map { p in list.first { $0.project?.lowercased() == p.lowercased() } } ?? list.first
        guard let h = pick else {
            let others = list.prefix(8).map { "  \($0.name)  \(TagSyntax.display($0.tags))  \(ago($0.created))" }.joined(separator: "\n")
            fail("no handoff\(want.map { " for \($0)" } ?? "") in the last day." + (others.isEmpty ? "" : " Others:\n" + others
                 + "\n  munja read <path> reads one; munja handoffs lists them with their paths."))
        }
        if a.flags.contains("json") {
            var d = h.dict
            d["text"] = (try? String(contentsOf: h.url, encoding: .utf8)) ?? ""
            out(json(d))
            return
        }
        guard let d = fm.contents(atPath: h.url.path) else { fail("can't read \(tilde(h.url.path))") }
        FileHandle.standardOutput.write(d)
        return
    }
    if a.one("project") != nil {
        let p = projectName(a)?.lowercased()
        list = list.filter { $0.project?.lowercased() == p }
    }
    if a.flags.contains("json") { out(json(list.map(\.dict))); return }
    if list.isEmpty { out("(no handoffs in the last day)"); return }
    for h in list {
        var line = h.name + "  " + TagSyntax.display(h.tags) + "  " + ago(h.created)
        if let s = h.source { line += "  (by \(s))" }
        out(line + "\n  " + h.url.path)
    }
}

// MARK: The guide (what the skill stubs run)

func guide() {
    let lib = scan()
    let exists = fm.fileExists(atPath: root.path)
    let fc = folderCounts(lib).map { ($0.folder.isEmpty ? "(top)" : $0.folder) + " \($0.n)" }.joined(separator: " · ")
    let tc = tagCounts(lib).map { "#" + TagSyntax.written($0.tag) + " \($0.n)" }.joined(separator: " · ")
    let hand = scanHandoffs()
    out("""
    # Munja: the user's notes

    Munja is the user's floating Markdown panel: they write prompts in it and send them to agents like you. The notes they keep are plain .md files in the Munja folder, \(tilde(root.path)), in folders, with Finder tags. They find them with ⌘P by name, folder or #tag. A note you save there shows up the next time they open ⌘P.

    ## Rules

    - Save only when the user asks you to in this conversation ("save this to Munja", "put the plan in Munja", "write a handoff"). Never on your own: Munja holds only what they chose to keep.
    - Create new notes with `munja save`, handoffs with `munja handoff`. Never edit, rename, move or delete a note or a handoff, and don't write into the Munja folder any other way.
    - Tags are Finder tags, never text: no "#tag" lines or front matter in the note. Its text is sent to agents exactly as written.
    - Use the folders and tags that exist (below). A new folder or tag only when the user named it: pass --new-folder or --new-tag.
    - Give every note a short, specific name, without ".md": it's the file name and what ⌘P matches first.
    - Write plain Markdown that stands on its own. A reusable prompt is just the prompt text, so the user can drop it into a draft with ⇧↵ in ⌘P.
    - Pass --from with your name (claude, codex, antigravity). It's kept beside the file, out of the text and the tags.
    - `munja draft` is what the user is writing in Munja right now, unsent. Read it only when they ask you to look at it.

    ## Commands

    munja save --name "Code review" --folder prompts --tag prompt --from claude < note.md
        A new note; prints where it went. The text comes from stdin or a file argument.
        Never overwrites: a taken name becomes "Code review 2"; the same text saved again returns the existing note.
        Several tags: repeat --tag, or one list: --tag 'prompt "To Read"' (a tag with a space goes in quotes).
    munja list [--folder F] [--tag T]... [--json]
        Every note, newest first: path, folder, tags, modified. Use --json, then search it yourself.
    munja read <name or path>     print a note
    munja folders | munja tags     what exists, with counts
    munja draft [--json]           the user's current Munja draft (read only; --json adds the note it is, if any)

    If a save fails with "permission denied", tell the user what it says. Don't save the note anywhere else.

    ## Handoffs

    A handoff passes your work to the user's next session or another agent. It isn't a note: it lasts a day, then Munja moves it to the Trash. When the user asks you for a handoff, write it with `munja handoff`, not as a file in the project or a temp folder (unless they name a place).

    - Write it for an agent that knows nothing yet: where things stand, the decisions made (and not to reopen), what to do next, how to test, what to leave alone. Plain Markdown.
    - It gets the Finder tags `handoff` and this project's name (the git folder you're in) by itself: no --tag or --folder.
    - The user finds it with ⌘P (#handoff, newest first) and puts it in a new session's prompt with ⇧↵. One worth keeping (a handoff prompt they'll reuse) they save as a note themselves, or ask you to `munja save` it.
    - Picking one up, when the user asks ("pick up the Munja handoff"): `munja handoffs --latest` prints the newest one for this project.

    munja handoff --name "Hub work" --from claude < handoff.md
        A new handoff, tagged handoff and the project; prints where it went. --project NAME if you're not in its folder.
    munja handoffs [--latest] [--project P] [--json]
        The handoffs of the last day, newest first, with their paths; --latest prints the newest one's text.

    ## Now

    Munja folder: \(tilde(root.path))\(exists ? "" : " (doesn't exist yet: the first save creates it)"), \(lib.notes.count) note\(lib.notes.count == 1 ? "" : "s")
    Folders: \(fc)
    Tags: \(tc.isEmpty ? "(none yet)" : tc)
    Handoffs (last day): \(hand.isEmpty ? "none" : hand.prefix(5).map { "\($0.name) (\($0.project ?? "no project"), \(ago($0.created)))" }.joined(separator: " · "))
    """)
}

// MARK: Setup: the command on PATH, and a skill stub for each agent

let stubMarker = "munja-stub"

func stub(_ binary: String) -> String {
    """
    ---
    name: munja
    description: Save notes into the user's Munja notes (plain Markdown files with Finder tags, in ~/Documents/Munja) and find, read or reuse the ones there, such as their saved prompts; write handoffs for their next session. Use when the user asks to save something to Munja, put a plan, prompt or note in Munja, find or read a note or prompt they saved, look at what they're writing in Munja right now, write a handoff (to pass the work to a new session or another agent), or pick up a handoff.
    metadata:
      \(stubMarker): "1"
    ---
    <!-- Installed by "munja setup". Remove it with "munja setup --remove". -->

    Run `munja guide` and follow it. It prints Munja's rules, its commands, and the folders and tags that exist now, from the installed `munja` command.

    If `munja` isn't found, it's at \(binary). Don't write notes into the Munja folder by hand: tell the user.

    """
}

func setup(_ a: Args) {
    let home = fm.homeDirectoryForCurrentUser
    // The binary itself, wherever it was run from (argv[0] can be a bare name found on PATH).
    var size = UInt32(PATH_MAX)
    var buf = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buf, &size) == 0 else { fail("can't tell where this munja is") }
    let me = URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().standardizedFileURL.path
    let link = home.appendingPathComponent(".local/bin/munja")
    let agents: [(name: String, config: String, skills: String)] = [
        ("Claude Code", ".claude", ".claude/skills/munja"),
        ("Codex", ".codex", ".codex/skills/munja"),
        ("Antigravity", ".gemini/config", ".gemini/config/skills/munja"),
    ]
    let remove = a.flags.contains("remove")

    // The command.
    let current = try? fm.destinationOfSymbolicLink(atPath: link.path)
    if remove {
        if current.map({ URL(fileURLWithPath: $0).standardizedFileURL.path }) == me { try? fm.removeItem(at: link); out("Removed \(tilde(link.path))") }
    } else if current == nil && fm.fileExists(atPath: link.path) {
        err("\(tilde(link.path)) is a file, not a link; leaving it alone")
    } else if current != me {
        try? fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: link)
        do { try fm.createSymbolicLink(atPath: link.path, withDestinationPath: me); out("Linked \(tilde(link.path)) → \(tilde(me))") }
        catch { err("couldn't link \(tilde(link.path)): \(error.localizedDescription)") }
    } else {
        out("\(tilde(link.path)) → \(tilde(me)) (already)")
    }

    // The skill stubs, for each agent that's installed.
    for ag in agents {
        guard fm.fileExists(atPath: home.appendingPathComponent(ag.config).path) else { continue }
        let dir = home.appendingPathComponent(ag.skills, isDirectory: true)
        let file = dir.appendingPathComponent("SKILL.md")
        let existing = try? String(contentsOf: file, encoding: .utf8)
        if let existing, !existing.contains(stubMarker) {
            err("\(tilde(file.path)) isn't one of munja's stubs; leaving it alone")
            continue
        }
        if remove {
            if existing != nil { try? fm.removeItem(at: dir); out("Removed the \(ag.name) skill (\(tilde(dir.path)))") }
            continue
        }
        let text = stub(me)
        if existing == text { out("\(ag.name) skill: \(tilde(file.path)) (already)"); continue }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
            out("\(ag.name) skill: \(tilde(file.path))")
        } catch {
            err("couldn't write \(tilde(file.path)): \(error.localizedDescription)")
        }
    }
    if remove { return }

    // Codex can write only inside its workspace unless told otherwise.
    let codex = home.appendingPathComponent(".codex/config.toml")
    if let toml = try? String(contentsOf: codex, encoding: .utf8), toml.contains("workspace-write"),
       !toml.contains(root.path) {
        out("""

        Codex: its sandbox can't write to the Munja folder yet. Add to ~/.codex/config.toml:
          [sandbox_workspace_write]
          writable_roots = ["\(root.path)"]
        """)
    }
}

func help() {
    out("""
    munja: save notes into Munja and find the ones there (for agents; see munja guide)

      munja guide                       the rules, the commands, and the folders and tags that exist now
      munja save --name N [--folder F] [--tag T]... [--from AGENT] [--new-folder] [--new-tag] [--json] [FILE]
                                        a new note (text from FILE or stdin); never overwrites
      munja list [--folder F] [--tag T]... [--json]
      munja read <name or path>
      munja folders [--json]
      munja tags [--json]
      munja draft [--json]              the user's current Munja draft (read only)
      munja handoff --name N [--from AGENT] [--project P] [--json] [FILE]
                                        a handoff for the user's next session: tagged handoff and the project, a day long
      munja handoffs [--latest] [--project P] [--json]
                                        the last day's handoffs, newest first; --latest prints the newest one's text
      munja setup [--remove]            link munja into ~/.local/bin and install the agents' skill stubs
      munja version                     the version of this command
    """)
}

// MARK: Main

let argv = CommandLine.arguments.dropFirst()
let command = argv.first ?? "help"
let rest = argv.dropFirst()
switch command {
case "save":
    save(Args(rest, valued: ["name", "folder", "tag", "from"], flags: ["new-folder", "new-tag", "json"]))
case "list", "ls":
    list(Args(rest, valued: ["folder", "tag"], flags: ["json"]))
case "read", "cat":
    read(Args(rest, valued: [], flags: []))
case "draft":
    draft(Args(rest, valued: [], flags: ["json"]))
case "handoff":
    handoff(Args(rest, valued: ["name", "from", "project"], flags: ["json"]))
case "handoffs":
    handoffs(Args(rest, valued: ["project"], flags: ["latest", "json"]))
case "folders":
    folders(Args(rest, valued: [], flags: ["json"]))
case "tags":
    tags(Args(rest, valued: [], flags: ["json"]))
case "guide":
    guide()
case "setup":
    setup(Args(rest, valued: [], flags: ["remove"]))
case "version", "--version":
    out("munja \(MunjaPlaces.version)")
case "help", "--help", "-h":
    help()
default:
    fail("unknown command \(command) (see munja help)", code: 2)
}
