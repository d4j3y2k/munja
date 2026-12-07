import Foundation
import QuartzCore

/// Everything Munja keeps lives in ~/Library/Application Support/Munja/ as plain
/// files. Writes happen on a background queue, atomically. The main thread only
/// hands over value snapshots.
struct AppState: Codable, Equatable {
    var version = 1
    var selectionLocation = 0
    var selectionLength = 0
    /// UTF-16 offset of the first visible line, plus how far it is scrolled past.
    var scrollAnchorLocation: Int?
    var scrollAnchorDelta: Double?
    var frame: String?
    var visible = false
    var hud = false
    var mono = false
    /// The chosen look (Theme.swift). Optional so older state files still load.
    var look: String?
    /// Files of the attachment chips in the draft (draft.md holds their paths).
    var attachments: [String]?
    /// The note file the draft is, if it is one: every edit saves to it too.
    var notePath: String?
    /// Its modification date as Munja last wrote or read it (seconds since 2001),
    /// to notice another app changing it.
    var noteMTime: Double?
    /// Finds the note again if it is moved or renamed in Finder.
    var noteBookmark: Data?
    /// Folders saved to, most recent first, and tags used.
    var recentFolders: [String]?
    var recentTags: [String]?
    /// Notes saved or opened, most recent first: how ⌘P finds notes outside
    /// the Munja folder (in a project, say), and what "Recent" lists first.
    var knownNotes: [KnownNote]?
    /// ⌘J's Recent: the threads you went to in Rex, the latest first (at
    /// most `RexVisit.kept`).
    var rexVisits: [RexVisit]?
    /// What older versions kept instead (picks and sends, by block): read
    /// once, as visits, and not written again.
    var rexTouched: [String: Double]?
}

/// A thread you went to in Rex: Rex showed it for a moment or more, or you
/// picked it in ⌘J or sent to it. Never what an agent did on its own.
struct RexVisit: Codable, Equatable {
    /// The Mac it's on (its server's `host_id`; nil: this one).
    var host: String?
    var block: String
    /// When (seconds since 2001).
    var at: Double
    /// How often and how lately you went there, as of `at`: each visit adds 1
    /// and the total halves every `halfLife`, so a thread you keep going back
    /// to outweighs one you looked at once. nil (older files): one visit.
    var weight: Double? = nil

    static let kept = 50
    static let halfLife: Double = 24 * 3600
    /// Back within this long (seconds) is the same visit, not one more.
    static let sameVisit: Double = 60

    /// The same as its pane's (`Rex.Pane.key`).
    var key: String { (host ?? "") + "/" + block }

    /// `weight` as of `now`.
    func strength(at now: Double) -> Double {
        (weight ?? 1) * pow(0.5, max(0, now - at) / RexVisit.halfLife)
    }

    /// `visits` with one more, now the latest; the oldest go past `kept`.
    static func adding(_ pane: Rex.Pane, at: Double, to visits: [RexVisit]) -> [RexVisit] {
        var v = RexVisit(host: pane.host?.id, block: pane.block, at: at)
        let old = visits.first { $0.key == v.key }
        v.weight = (old?.strength(at: at) ?? 0) + (old.map { at - $0.at < sameVisit } == true ? 0 : 1)
        return Array(([v] + visits.filter { $0.key != v.key }).prefix(kept))
    }

    /// What an older state file kept: picks and sends by block, this Mac's.
    static func from(touched: [String: Double]) -> [RexVisit] {
        Array(touched.sorted { $0.value > $1.value }.prefix(kept).map { RexVisit(host: nil, block: $0.key, at: $0.value) })
    }
}

struct KnownNote: Codable, Equatable {
    var path: String
    /// When it was last saved or opened (seconds since 2001).
    var at: Double
}

/// A note read for opening (⌘P), with the chips to show again.
struct NoteRead {
    let text: String
    let mtime: Double?
    let bookmark: Data?
    let attachments: [String]
}

/// How writing or checking a note went (reported on the main thread).
enum NoteIO {
    case written(mtime: Double?)
    /// Unchanged since Munja last wrote or read it.
    case same
    /// Another app changed it: its text now.
    case changedOnDisk(text: String, mtime: Double?)
    /// Not at its path any more: where it went, if Finder moved it.
    case missing(movedTo: URL?)
    case failed(String)
}

final class Store {
    let dir: URL
    private let io = DispatchQueue(label: "com.davidkim.munja.io", qos: .utility)
    private var draftURL: URL { dir.appendingPathComponent("draft.md") }
    private var stateURL: URL { dir.appendingPathComponent("state.json") }

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("Munja", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func loadDraft() -> String? {
        guard let d = try? Data(contentsOf: draftURL) else { return nil }
        return String(decoding: d, as: UTF8.self)
    }

    func loadState() -> AppState? {
        guard let d = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(AppState.self, from: d)
    }

    /// Hand over snapshots; the encode and the disk write happen off the main thread.
    func write(draft: String?, state: AppState?) {
        let draftURL = self.draftURL, stateURL = self.stateURL
        io.async {
            if let draft {
                try? Data(draft.utf8).write(to: draftURL, options: .atomic)
            }
            if let state {
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                if let d = try? enc.encode(state) { try? d.write(to: stateURL, options: .atomic) }
            }
        }
    }

    /// Wait for queued writes (quit / relaunch only).
    func drain() { io.sync {} }

    // MARK: Notes. On the same queue as the draft, so writes stay in order.

    /// What Munja last wrote or read for each note (I/O queue only). Main's
    /// copy can lag a write still in flight; this one can't.
    private var noteMTimes: [String: Double] = [:]

    /// Save the draft's text to its note, unless another app changed the file
    /// since Munja last wrote or read it.
    func writeNote(_ text: String, to url: URL, known: Double?, bookmark: Data?, done: @escaping (NoteIO) -> Void) {
        io.async {
            let r = self.writeNoteNow(text, to: url, known: known, bookmark: bookmark)
            DispatchQueue.main.async { done(r) }
        }
    }

    private func writeNoteNow(_ text: String, to url: URL, known: Double?, bookmark: Data?) -> NoteIO {
        let path = url.standardizedFileURL.path
        guard let disk = NoteLibrary.mtime(url) else {
            return .missing(movedTo: bookmark.flatMap(NoteLibrary.resolve).flatMap { $0.path == path ? nil : $0 })
        }
        if let expected = noteMTimes[path] ?? known, abs(disk - expected) > 0.0005 {
            let now = (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            if now == text { noteMTimes[path] = disk; return .written(mtime: disk) }   // same text: nothing to resolve
            return .changedOnDisk(text: now, mtime: disk)
        }
        do {
            try NoteLibrary.write(text, to: url)
            let m = NoteLibrary.mtime(url)
            noteMTimes[path] = m
            return .written(mtime: m)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Has another app changed the note (or moved it) since Munja last wrote or read it?
    func checkNote(_ url: URL, known: Double?, bookmark: Data?, done: @escaping (NoteIO) -> Void) {
        io.async {
            let path = url.standardizedFileURL.path
            let r: NoteIO
            if let disk = NoteLibrary.mtime(url) {
                if let expected = self.noteMTimes[path] ?? known, abs(disk - expected) > 0.0005 {
                    let now = (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } ?? ""
                    r = .changedOnDisk(text: now, mtime: disk)
                } else {
                    r = .same
                }
            } else {
                r = .missing(movedTo: bookmark.flatMap(NoteLibrary.resolve).flatMap { $0.path == path ? nil : $0 })
            }
            DispatchQueue.main.async { done(r) }
        }
    }

    /// ⌘⌫ in ⌘P: move a note to the Trash, after any write still queued for
    /// it. Reports where it went in the Trash (nil if the volume didn't say).
    func trashNote(_ url: URL, done: @escaping (Result<URL?, Error>) -> Void) {
        io.async {
            let r = Result<URL?, Error> {
                var out: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &out)
                return out as URL?
            }
            DispatchQueue.main.async { done(r) }
        }
    }

    /// ⌘Z after ⌘⌫: the note goes back from the Trash to where it was.
    func putBack(_ trashed: URL, to url: URL, done: @escaping (Error?) -> Void) {
        io.async {
            let fm = FileManager.default
            var err: Error?
            if fm.fileExists(atPath: url.path) {
                err = NoteError("“\(url.lastPathComponent)” is there now")
            } else if !fm.fileExists(atPath: trashed.path) {
                err = NoteError("it isn't in the Trash any more")
            } else {
                do {
                    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: trashed, to: url)
                } catch { err = error }
            }
            DispatchQueue.main.async { done(err) }
        }
    }

    /// Munja has read the note at `mtime` (after reloading it, or following a move).
    func noteSeen(_ url: URL, mtime: Double?) {
        io.async { self.noteMTimes[url.standardizedFileURL.path] = mtime }
    }

    /// ⌘P: read a note to make it the draft. Only UTF-8 text, up to 4 MB, so
    /// writing it back can never mangle a file that isn't a note. The read
    /// counts as seen (noteSeen), in queue order with the note writes.
    func readNote(_ url: URL, done: @escaping (Result<NoteRead, Error>) -> Void) {
        let queued = CACurrentMediaTime()
        io.async {
            var marks: [(String, CFTimeInterval)] = [("queued", queued), ("start", CACurrentMediaTime())]
            defer {
                let parts = zip(marks.dropFirst(), marks).map { String(format: "%@ %.1f", $0.0, ($0.1 - $1.1) * 1000) }
                let line = "readNote io: " + parts.joined(separator: ", ") + " ms"
                DispatchQueue.main.async { DebugLog.add(line) }
            }
            let r: Result<NoteRead, Error>
            do {
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                if size > 4 << 20 { throw NoteError("it's over 4 MB") }
                let data = try Data(contentsOf: url)
                guard let text = String(data: data, encoding: .utf8) else { throw NoteError("it isn't UTF-8 text") }
                let m = NoteLibrary.mtime(url)
                self.noteMTimes[url.standardizedFileURL.path] = m
                marks.append(("read", CACurrentMediaTime()))
                let bm = NoteLibrary.bookmark(url)
                marks.append(("bookmark", CACurrentMediaTime()))
                let paths = Attachments.paths(in: text)
                marks.append(("chips", CACurrentMediaTime()))
                r = .success(NoteRead(text: text, mtime: m, bookmark: bm, attachments: paths))
            } catch {
                r = .failure(error)
            }
            DispatchQueue.main.async { done(r) }
        }
    }

    /// ⌘S: save the draft as a new note in `folder` (creating the folder), or
    /// rename, move and retag the note it already is. Reports the file it ended up as.
    func saveNote(_ text: String, name: String, folder: URL, tags: [String], existing: URL?,
                  done: @escaping (Result<(url: URL, mtime: Double?, bookmark: Data?), Error>) -> Void) {
        io.async {
            let fm = FileManager.default
            var marks: [(String, CFTimeInterval)] = [("start", CACurrentMediaTime())]
            defer {
                let parts = zip(marks.dropFirst(), marks).map { String(format: "%@ %.1f", $0.0, ($0.1 - $1.1) * 1000) }
                let line = "saveNote io: " + parts.joined(separator: ", ") + " ms"
                DispatchQueue.main.async { DebugLog.add(line) }   // the log is main-thread only
            }
            let r: Result<(url: URL, mtime: Double?, bookmark: Data?), Error>
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                var url: URL
                if let existing, fm.fileExists(atPath: existing.path) {
                    url = existing.standardizedFileURL
                    let sameFolder = existing.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path
                    if !sameFolder || existing.deletingPathExtension().lastPathComponent != name {
                        url = NoteLibrary.availableURL(name: name, in: folder, except: existing)
                        if url.path != existing.standardizedFileURL.path {
                            try fm.moveItem(at: existing, to: url)
                            self.noteMTimes[existing.standardizedFileURL.path] = nil
                        }
                    }
                } else {
                    url = NoteLibrary.availableURL(name: name, in: folder)
                }
                marks.append(("folder+move", CACurrentMediaTime()))
                try NoteLibrary.write(text, to: url)
                marks.append(("write", CACurrentMediaTime()))
                if !tags.isEmpty || existing != nil { try NoteLibrary.setTags(tags, on: url) }
                marks.append(("tags", CACurrentMediaTime()))
                let m = NoteLibrary.mtime(url)
                self.noteMTimes[url.standardizedFileURL.path] = m
                let bm = NoteLibrary.bookmark(url)
                marks.append(("bookmark", CACurrentMediaTime()))
                r = .success((url.standardizedFileURL, m, bm))
            } catch {
                r = .failure(error)
            }
            DispatchQueue.main.async { done(r) }
        }
    }
}

struct NoteError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
