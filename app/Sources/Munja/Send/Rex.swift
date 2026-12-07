import Foundation
import CoreServices

/// Rex, the terminal multiplexer: the agents running in its panes, and typing
/// the draft into one of them wherever it is, without going there (no focus
/// change, no clipboard). All through the server's control API, off the main
/// thread. A pane is on this Mac's Rex server or on another Mac's (its
/// `host`): whatever is asked of a pane is asked of its own server.
enum Rex {
    /// Another Mac's Rex server.
    struct Host: Codable, Equatable {
        /// The server's own ID for its machine and account (`host_id`).
        var id: String
        /// What to call the Mac: "iMac".
        var name: String
    }

    /// A pane ⌘↵ can send to: the one Rex shows, or a ⌘J row's.
    struct Pane: Codable, Equatable {
        var session: String
        var block: String
        /// What the footer calls it, from when it was last listed.
        var label: String
        var sessionLabel: String
        /// The Mac it's on (nil: this one).
        var host: Host?

        /// The same pane, whatever it's called now.
        func isSame(_ o: Pane) -> Bool { session == o.session && block == o.block && host?.id == o.host?.id }
        /// Its Mac and its block: what a visit to it is kept under (`RexVisit.key`).
        var key: String { (host?.id ?? "") + "/" + block }
        /// " on iMac" for a pane on another Mac, for a message about it.
        var onMac: String { host.map { " on \($0.name)" } ?? "" }
    }

    /// An agent's pane, as ⌘J lists it.
    struct AgentPane: Equatable {
        var pane: Pane
        /// The pane's tab, counted from 1.
        var window: Int
        /// What runs in it, as the agent reports it: claude-code, codex, antigravity.
        var app: String
        /// idle, working, done (finished, not looked at yet), blocked, error,
        /// or unknown (it hasn't reported yet: Codex before its first task).
        var state: String
        /// blocked: permission, question or auth.
        var blockedKind: String?
        var updated: Date?
        /// Its working directory's name.
        var project: String
        /// Its other names, which typing in ⌘J finds it by too: the agent's
        /// own title where the tab's name is the one shown, and the pane's
        /// and the tab's labels.
        var aka = ""

        var agentName: String {
            switch app {
            case "claude-code": return "Claude Code"
            case "codex": return "Codex"
            case "antigravity": return "Antigravity"
            default: return app.isEmpty ? "Agent" : app
            }
        }
    }

    // MARK: The other Macs

    /// The other Macs' servers Munja follows, one RexLive each (RexSessions
    /// keeps the list). Read from any thread.
    final class Remotes {
        private let lock = NSLock()
        private var lives: [RexLive] = []

        var all: [RexLive] {
            get { lock.lock(); defer { lock.unlock() }; return lives }
            set { lock.lock(); lives = newValue; lock.unlock() }
        }
        func live(for host: Host) -> RexLive? { all.first { $0.host?.id == host.id } }
        /// The server that has this session, if one of them does (and is connected).
        func live(showing session: String) -> RexLive? { all.first { $0.has(session: session) } }
    }
    static let remotes = Remotes()

    /// This Mac's server and Rex app, as the server last named them: how
    /// another Mac's server is told apart from this one, and how this Mac's
    /// Rex app is found among another server's clients.
    struct ThisMac {
        var hostID: String?
        var appLabel: String?
    }
    private static let macLock = NSLock()
    private static var mac = ThisMac()
    static var thisMac: ThisMac {
        get { macLock.lock(); defer { macLock.unlock() }; return mac }
        set { macLock.lock(); mac = newValue; macLock.unlock() }
    }

    /// A server in this Mac's host list that Munja can reach: its label there
    /// and its https address.
    struct Listed: Equatable {
        var label: String
        var endpoint: URL
    }

    /// The other servers you connect to, as this Mac's server lists them
    /// (`hosts.list`), each at its first https address; one without (ssh
    /// only) is left out. Also reads what this Mac is called (`thisMac`).
    /// `appPIDs`: the Rex apps running here. Blocking; throws if Rex isn't
    /// running here.
    static func listedHosts(appPIDs: Set<Int32>) throws -> [Listed] {
        let c = try RexConnection()
        defer { c.close() }
        var me = ThisMac()
        me.hostID = (try? c.call("server.status") as? [String: Any])?["host_id"] as? String
        me.appLabel = (try? localApp(c, pids: appPIDs))?.label
        // Rex not open right now: keep the name it had. The server didn't say who it
        // is this once: it's who it was (without it, this Mac's own server, listed
        // among the hosts, would be followed as another Mac and its agents listed twice).
        let was = thisMac
        if me.appLabel == nil { me.appLabel = was.appLabel }
        if me.hostID == nil { me.hostID = was.hostID }
        thisMac = me
        let list = try c.call("hosts.list") as? [String: Any]
        var out: [Listed] = []
        for h in list?["hosts"] as? [[String: Any]] ?? [] {
            guard let label = h["label"] as? String,
                  let first = (h["endpoints"] as? [String])?.first(where: { $0.hasPrefix("https://") }),
                  let url = URL(string: first), url.host != nil,
                  !out.contains(where: { $0.endpoint == url }) else { continue }
            // Known to be this Mac's own server: nothing to add.
            if let id = h["host_id"] as? String, id == me.hostID { continue }
            out.append(Listed(label: label, endpoint: url))
        }
        return out
    }

    /// A short name for another Mac, from what its own Rex app calls itself
    /// there ("Alex’s iMac": "iMac"); nil if that app isn't open, or can't
    /// be told from others. `clients`: that server's client list.
    static func macName(clients: [[String: Any]]) -> String? {
        // Its own app is on its unix socket. So is this Mac's app when it comes in over ssh: not that one.
        let mine = thisMac.appLabel
        var own: [String] = []
        for cl in clients {
            let info = cl["info"] as? [String: Any]
            guard info?["kind"] as? String == "app", (cl["principal"] as? [String: Any])?["kind"] as? String == "peer",
                  cl["connection_state"] as? String != "lost",
                  let l = info?["label"] as? String, !l.isEmpty, l != mine, !own.contains(l) else { continue }
            own.append(l)
        }
        if own.count == 1 {
            // "Alex’s iMac", "Alex's iMac": the Mac, without whose it is.
            let l = own[0]
            for mark in ["’s ", "'s "] {
                if let r = l.range(of: mark), !l[r.upperBound...].isEmpty { return String(l[r.upperBound...]) }
            }
            return l
        }
        return nil
    }

    /// Until its app says: the name you gave the host ("imac"), or the
    /// start of its address ("alexs-macbook-air").
    static func macName(_ listed: Listed) -> String {
        if !listed.label.contains(".") { return listed.label }
        var first = String((listed.endpoint.host ?? listed.label).split(separator: ".").first ?? Substring(listed.label))
        if first.hasSuffix("-rex"), first.count > 4 { first.removeLast(4) }
        return first
    }

    #if MUNJA_CONTROL
    /// Tests: only sessions whose label contains this are listed or sent to.
    static var testFence: String?
    /// Tests: the pane to take as the one Rex shows, instead of asking the app.
    static var testFront: (session: String, block: String)?
    /// Tests: how long a ⌘J jump takes (seconds), as one to a slow Mac.
    static var testShowDelay = 0.0
    #endif

    static func fenced(_ sessionLabel: String) -> Bool {
        #if MUNJA_CONTROL
        if let f = testFence { return !sessionLabel.contains(f) }
        #endif
        return false
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    static func date(_ s: String?) -> Date? {
        guard let s else { return nil }
        return iso.date(from: s) ?? ISO8601DateFormatter().date(from: s)
    }

    // MARK: Listing (blocking)

    /// Every pane in every session where an agent reports its status, asked
    /// in one go. RexLive keeps the same list current from the server's
    /// events; this is what it falls back to when events can't be had.
    /// `host`: the Mac `connect` reaches (nil: this one).
    static func agentPanes(_ connect: () throws -> RexConnection = { try RexConnection() }, host: Host? = nil) throws -> [AgentPane] {
        let c = try connect()
        defer { c.close() }
        let all = try c.call("session.attach_all", ["event_scope": "session"]) as? [String: Any]
        var out: [AgentPane] = []
        for s in all?["sessions"] as? [[String: Any]] ?? [] {
            guard let sid = s["session_id"] as? String else { continue }
            let slabel = s["label"] as? String ?? sid
            if fenced(slabel) { continue }
            guard let view = try? c.call("session.view", ["session_id": sid]) as? [String: Any] else { continue }
            for (wi, w) in (view["windows"] as? [[String: Any]] ?? []).enumerated() {
                let wlabel = w["label"] as? String ?? ""
                var tab: [(id: String, label: String, facts: Facts)] = []
                for layer in w["layers"] as? [[String: Any]] ?? [] {
                    for b in layer["blocks"] as? [[String: Any]] ?? [] {
                        guard b["creator_name"] as? String == "com.superlogical.terminal",
                              let bid = b["block_id"] as? String else { continue }
                        tab.append((bid, b["label"] as? String ?? "", try facts(c, session: sid, block: bid)))
                    }
                }
                let shared = tab.filter { app($0.facts) != nil }.count > 1
                for b in tab {
                    if let a = agentPane(b.facts, session: sid, sessionLabel: slabel, block: b.id, blockLabel: b.label,
                                         window: wi + 1, windowLabel: wlabel, shared: shared, host: host) {
                        out.append(a)
                    }
                }
            }
        }
        return out
    }

    /// What Rex says of a terminal pane: the status its program last reported
    /// (the root record; empty if none), its foreground process and its title.
    struct Facts {
        var root: [String: Any] = [:] { didSet { updated = Rex.date(root["updated_at"] as? String) } }
        var foreground: [String: Any]?
        var title = ""
        /// When the status was reported. Worked out once, as it arrives: the
        /// live list is rebuilt often, and reading a date is slow.
        private(set) var updated: Date?

        init(root: [String: Any] = [:], foreground: [String: Any]? = nil, title: String = "") {
            self.root = root
            self.foreground = foreground
            self.title = title
            updated = Rex.date(root["updated_at"] as? String)
        }
    }

    /// Asked of the server, in three calls. What Rex won't say (the pane
    /// just closed) stays empty; a connection that fails throws.
    static func facts(_ c: RexConnection, session sid: String, block bid: String) throws -> Facts {
        func ask(_ method: String) throws -> [String: Any]? {
            do { return try c.terminal(method, session: sid, block: bid) as? [String: Any] }
            catch let e as RexConnection.Failure where e.code != nil { return nil }
        }
        let root = (try ask("program_status")?["records"] as? [[String: Any]])?.first { $0["id"] == nil } ?? [:]
        let fg = try ask("process")?["foreground"] as? [String: Any]
        let title = try ask("title")?["title"] as? String ?? ""
        return Facts(root: root, foreground: fg, title: title)
    }

    /// The agent in a pane: what it reports, else what runs there (Codex
    /// says nothing before its first task); nil for a shell.
    static func app(_ f: Facts) -> String? {
        f.root["effective_app"] as? String ?? f.root["app"] as? String ?? agent(running: f.foreground)
    }

    /// A pane as a row names it: the agent in it (nil for a shell), its
    /// project, its name, and its other names (`AgentPane.aka`).
    /// `shared`: its tab holds more than one agent.
    static func named(_ f: Facts, blockLabel: String, window: String, shared: Bool = false)
        -> (app: String?, project: String, name: String, aka: String) {
        let app = app(f)
        let project = ((f.foreground?["cwd"] as? String ?? "") as NSString).lastPathComponent
        let name = paneName(title: f.title, app: app ?? "", block: blockLabel, window: window, project: project, shared: shared)
        let others = [bareTitle(f.title).trimmingCharacters(in: .whitespaces), generic.contains(blockLabel.lowercased()) ? "" : blockLabel,
                      tabName(window) ?? ""].filter { !$0.isEmpty && $0 != name }
        return (app, project, name, others.joined(separator: " "))
    }

    /// ⌘J's row for a pane; nil for one with no agent in it.
    /// `shared`: its tab holds more than one agent.
    static func agentPane(_ f: Facts, session sid: String, sessionLabel: String, block bid: String, blockLabel: String,
                          window: Int, windowLabel: String, shared: Bool = false, host: Host? = nil) -> AgentPane? {
        let d = named(f, blockLabel: blockLabel, window: windowLabel, shared: shared)
        guard let app = d.app else { return nil }
        return AgentPane(pane: Pane(session: sid, block: bid, label: d.name, sessionLabel: sessionLabel, host: host),
                         window: window, app: app, state: f.root["state"] as? String ?? "unknown",
                         blockedKind: f.root["kind"] as? String, updated: f.updated,
                         project: d.project, aka: d.aka)
    }

    // MARK: The pane Rex shows

    private static let frontQueue = DispatchQueue(label: "com.davidkim.munja.rex.front", qos: .userInitiated)

    /// What the Rex app on this Mac shows now.
    enum Front {
        /// A pane Munja can send into: ⌘↵ goes there.
        case pane(Pane)
        /// Rex answered, and the session it shows is one no server Munja
        /// follows has: ⌘↵ pastes, as into any app.
        case elsewhere
        /// The Rex app couldn't be asked which session it shows, or didn't
        /// say (why, in words you can act on): ⌘↵ sends nothing.
        case unasked(String)
        /// The session's server didn't say which thread that is (it didn't
        /// answer in time, or gave an error), or the thread is on another Mac
        /// that isn't answering (why): ⌘↵ sends nothing.
        case unreachable(String)

        var pane: Pane? { if case .pane(let p) = self { return p } else { return nil } }
    }

    /// The pane the Rex app on this Mac shows now, where ⌘↵ goes while Rex is
    /// where the cursor was: the app's current session (asked of the app; no
    /// server knows which one a window shows), then, from the server that has
    /// that session (this Mac's or another Mac's), its active tab and the
    /// pane focused in it. `done` runs on the main thread.
    static func frontPane(done: @escaping (Front) -> Void) {
        frontQueue.async {
            // Until the server has said otherwise, nothing is known: no send, and no paste.
            var front = Front.unreachable(unsaid)
            defer { DispatchQueue.main.async { [front] in done(front) } }
            var sid: String?
            var bid: String?
            #if MUNJA_CONTROL
            if testFence != nil {
                // Tests never ask your Rex what it shows.
                guard let f = testFront else { front = .elsewhere; return }
                sid = f.session
                bid = f.block
            }
            #endif
            if sid == nil {
                switch currentSessionID() {
                case .success(let s): sid = s
                case .failure(let e): front = .unasked(e.message); return
                }
            }
            guard let sid else { return }
            // On another Mac: that Mac's server says which tab and pane.
            if let live = remotes.live(showing: sid) {
                front = live.front(session: sid, block: bid)
                return
            }
            // (From here on, whatever this Mac's server doesn't say leaves `front` as it is.)
            guard let c = try? RexConnection() else { return }
            defer { c.close() }
            guard let all = try? c.call("session.attach_all", ["event_scope": "session"]) as? [String: Any],
                  let sessions = all["sessions"] as? [[String: Any]] else { return }
            // The server answered, and the session isn't here: it's on a host Munja doesn't follow.
            guard let s = sessions.first(where: { $0["session_id"] as? String == sid }) else { front = .elsewhere; return }
            let slabel = s["label"] as? String ?? sid
            if fenced(slabel) { front = .elsewhere; return }
            guard let view = try? c.call("session.view", ["session_id": sid]) as? [String: Any],
                  let at = focused(in: view, block: bid), let f = try? facts(c, session: sid, block: at.block) else { return }
            let d = named(f, blockLabel: at.blockLabel, window: at.windowLabel)
            front = .pane(Pane(session: sid, block: at.block, label: d.name, sessionLabel: slabel))
        }
    }

    private static let shownQueue = DispatchQueue(label: "com.davidkim.munja.rex.shown", qos: .utility)

    /// The session the Rex app on this Mac shows now, for ⌘J's Recent (which
    /// thread you are on): one Apple event, nothing asked of any server.
    /// nil if Rex isn't open, didn't say, or Munja may not ask (macOS isn't
    /// made to ask you here: nothing you did led to this). `done` runs on
    /// the main thread.
    static func shownSession(done: @escaping (String?) -> Void) {
        // (Not ⌘↵'s queue: a Rex slow to answer this never holds up a send's own question.)
        shownQueue.async {
            let sid = try? currentSessionID(ask: false).get()
            DispatchQueue.main.async { done(sid) }
        }
    }

    /// What ⌘↵ says when the server that has the session Rex shows didn't say which thread that is.
    static let unsaid = "Rex didn't say which thread it's on"

    /// In a session's view: the pane focused in its active tab (or `block`,
    /// if given), with its label and its tab's.
    static func focused(in view: [String: Any], block: String?) -> (block: String, blockLabel: String, windowLabel: String)? {
        let windows = view["windows"] as? [[String: Any]] ?? []
        let bid = block ?? windows.first { $0["window_id"] as? String == view["active_window_id"] as? String }?["focused_block_id"] as? String
        guard let bid else { return nil }
        for w in windows {
            for layer in w["layers"] as? [[String: Any]] ?? [] {
                guard let b = (layer["blocks"] as? [[String: Any]])?.first(where: { $0["block_id"] as? String == bid }) else { continue }
                return (bid, b["label"] as? String ?? "", w["label"] as? String ?? "")
            }
        }
        return nil
    }

    /// The id of the session the Rex app shows, asked with an Apple event (as
    /// Spleen does). macOS asks you once whether Munja may; until you
    /// answer, this waits.
    /// `ask`: if you haven't said yet whether Munja may, macOS asks you now
    /// (false: it doesn't, and this fails).
    private static func currentSessionID(ask: Bool = true) -> Result<String, RexConnection.Failure> {
        let target = NSAppleEventDescriptor(bundleIdentifier: appBundleID)
        switch AEDeterminePermissionToAutomateTarget(target.aeDesc, AEEventClass(typeWildCard), AEEventID(typeWildCard), ask) {
        case noErr: break
        case OSStatus(errAEEventNotPermitted):
            return .failure(.init("Munja may not ask Rex which thread it shows: allow it in System Settings › Privacy & Security › Automation"))
        default:
            return .failure(.init("Rex isn't open"))
        }
        func property(_ code: String, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
            let spec = NSAppleEventDescriptor.record().coerce(toDescriptorType: DescType(typeObjectSpecifier))!
            spec.setDescriptor(NSAppleEventDescriptor(typeCode: OSType(typeProperty)), forKeyword: AEKeyword(keyAEDesiredClass))
            spec.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(formPropertyID)), forKeyword: AEKeyword(keyAEKeyForm))
            spec.setDescriptor(NSAppleEventDescriptor(typeCode: code.utf8.reduce(0) { $0 << 8 | OSType($1) }), forKeyword: AEKeyword(keyAEKeyData))
            spec.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
            return spec
        }
        let ev = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData), targetDescriptor: target,
                                        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        // id of current session: the app's "HOST/session:…", where HOST names the server.
        ev.setParam(property("ID  ", of: property("RxCS", of: .null())), forKeyword: AEKeyword(keyDirectObject))
        guard let reply = try? ev.sendEvent(options: [.waitForReply, .neverInteract], timeout: 1),
              let id = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let session = id.split(separator: "/").last else { return .failure(.init("Rex didn't say which thread it shows")) }
        // HOST is the app's own name for a server, which no server knows: the
        // session is looked for by its ID in each server Munja follows.
        return .success(String(session))
    }

    /// The agent a pane's foreground process is, if it's one Munja knows.
    static func agent(running fg: [String: Any]?) -> String? {
        guard let fg else { return nil }
        let name = (fg["name"] as? String ?? "").lowercased()
        let argv0 = ((fg["argv0"] as? String ?? "") as NSString).lastPathComponent.lowercased()
        let path = fg["path"] as? String ?? ""
        if name == "codex" || argv0 == "codex" { return "codex" }
        if name == "agy" || argv0 == "agy" { return "antigravity" }
        if argv0 == "claude" || path.contains("/claude/versions/") { return "claude-code" }
        return nil
    }

    /// Whether an agent runs in a pane now: its foreground process is one
    /// Munja knows by name, or is the very process that reported the pane's
    /// status (`root`, whose owner Rex records: a Claude Code started under
    /// node, say). A shell left behind by an agent that quit is neither,
    /// though the agent's last status is still there.
    static func agentIsRunning(root: [String: Any]?, foreground fg: [String: Any]?) -> Bool {
        guard let fg else { return false }
        if agent(running: fg) != nil { return true }
        guard let owner = root?["owner"] as? [String: Any], let pid = owner["pid"] as? Int else { return false }
        return pid == fg["pid"] as? Int && owner["name"] as? String == fg["name"] as? String
    }

    /// A title without the spinner or mark an agent puts before its words.
    static func bareTitle(_ title: String) -> String {
        String(title.drop { !$0.isLetter && !$0.isNumber })
    }

    /// A pane's name for a row, which is the name its tab has in Rex's sidebar:
    /// - A tab you renamed (Rename Tab in Rex) is called that, as Rex's
    ///   sidebar calls it, whatever the agent in it calls its conversation.
    ///   Where the tab holds several agents (`shared`) each is "tab › its own
    ///   name", to tell them apart.
    /// - Any other tab: the agent's title for it (Claude Code names the
    ///   conversation; Codex writes "task | dir"), else the pane's own label
    ///   if someone gave it one, else its project.
    static func paneName(title: String, app: String, block: String, window: String, project: String, shared: Bool = false) -> String {
        var t = bareTitle(title)
        if app == "codex", let r = t.range(of: " | ", options: .backwards) { t = String(t[..<r.lowerBound]) }
        t = t.trimmingCharacters(in: .whitespaces)
        let own = !generic.contains(t.lowercased()) ? t : !generic.contains(block.lowercased()) ? block
            : project.isEmpty ? "Agent" : project
        guard let tab = tabName(window) else { return own }
        return shared && own != tab ? tab + " › " + own : tab
    }

    private static let generic: Set<String> = ["", "zsh", "bash", "fish", "shell", "claude", "claude code", "codex", "agy", "antigravity"]

    /// The name you gave a tab; nil for one nobody named, whose label is
    /// the one Rex makes from its ID ("Window 1a2b3c4d"; Rex's sidebar then
    /// shows the title of what runs in it).
    static func tabName(_ window: String) -> String? {
        let w = window.trimmingCharacters(in: .whitespaces)
        let id = w.dropFirst("Window ".count)
        let made = w.hasPrefix("Window ") && id.count == 8 && id.allSatisfy { $0.isHexDigit && !$0.isUppercase }
        return w.isEmpty || made ? nil : w
    }

    // MARK: Showing a pane in Rex

    static let appBundleID = "com.superlogical.rex"
    private static let showQueue = DispatchQueue(label: "com.davidkim.munja.rex.show", qos: .userInitiated)

    /// ⌘J's pick, in the Rex app on this Mac: its window goes to the pane's
    /// session and tab, with the pane focused. Rex's own "Go to Session" action
    /// (it takes actions from outside while Remote Control is on in its
    /// settings), so no keystrokes and no new permission. Asked of the pane's
    /// own server, where this Mac's Rex app is one of the clients; Rex on
    /// another Mac stays where it is. `appPIDs`: the Rex apps running here.
    /// `done` (main thread) gets why it didn't, or nil.
    static func show(_ pane: Pane, appPIDs: Set<Int32>, done: @escaping (String?) -> Void) {
        showQueue.async {
            var why: String?
            var said: String?
            do {
                if let host = pane.host {
                    guard let live = remotes.live(for: host) else { throw RexConnection.Failure("Munja isn't connected to \(host.name)") }
                    // What this Mac's Rex app is called, asked of this Mac's server now.
                    if let c = try? RexConnection() {
                        if let l = (try? localApp(c, pids: appPIDs))?.label { thisMac.appLabel = l }
                        c.close()
                    }
                    said = try live.show(pane, appLabel: thisMac.appLabel)
                } else {
                    let c = try RexConnection(timeout: 3)
                    defer { c.close() }
                    let all = try c.call("session.attach_all", ["event_scope": "session"]) as? [String: Any]
                    let session = (all?["sessions"] as? [[String: Any]])?.first { $0["session_id"] as? String == pane.session }
                    guard let session else { throw RexConnection.Failure("its session is gone") }
                    said = try reveal(c, pane, sessionLabel: session["label"] as? String ?? pane.session) {
                        guard let app = try localApp($0, pids: appPIDs) else { throw RexConnection.Failure("Rex isn't open on this Mac") }
                        return app.id
                    }
                }
            } catch let e as RexConnection.Failure {
                why = e.code == "not_found" ? "its pane is closed" : e.message
            } catch {
                why = error.localizedDescription
            }
            DispatchQueue.main.async {
                if let said { DebugLog.add(said) }
                done(why)
            }
        }
    }

    /// On the pane's server (`c`): focus the pane, then ask this Mac's Rex
    /// app (`app` finds it among that server's clients) to go to the pane's
    /// session and tab. In test mode Rex isn't asked: what would have been
    /// asked is returned, for the log.
    static func reveal(_ c: RexConnection, _ pane: Pane, sessionLabel: String, app: (RexConnection) throws -> String) throws -> String? {
        #if MUNJA_CONTROL
        if fenced(sessionLabel) { throw RexConnection.Failure("test mode: not showing outside \(testFence ?? "")") }
        #endif
        let view = try c.call("session.view", ["session_id": pane.session]) as? [String: Any]
        let window = (view?["windows"] as? [[String: Any]] ?? []).first { w in
            (w["layers"] as? [[String: Any]] ?? []).contains { layer in
                (layer["blocks"] as? [[String: Any]] ?? []).contains { $0["block_id"] as? String == pane.block }
            }
        }
        guard let wid = window?["window_id"] as? String else { throw RexConnection.Failure("its pane is closed") }
        try c.call("session.focus_block", ["session_id": pane.session, "block_id": pane.block])
        let client = try app(c)
        #if MUNJA_CONTROL
        if testFence != nil {
            // Tests never move your Rex window: say what would have been asked,
            // and take it as done (Rex would show the pane now).
            if testShowDelay > 0 { Thread.sleep(forTimeInterval: testShowDelay) }
            testFront = (pane.session, pane.block)
            return "rex show (test mode, Rex left alone): would ask \(client)\(pane.onMac) to select \(sessionLabel), window \(wid)"
        }
        #endif
        try c.call("client.perform", ["client_id": client, "action": "session.select", "session_id": pane.session,
                                      "args": ["session_id": pane.session, "window_id": wid], "timeout_ms": 2500])
        return nil
    }

    /// The Rex app on this Mac among its own server's clients, by its process.
    /// (The others may be Rex on another Mac, connected over ssh or the network.)
    private static func localApp(_ c: RexConnection, pids: Set<Int32>) throws -> (id: String, label: String?)? {
        let list = try c.call("client.list") as? [String: Any]
        let app = (list?["clients"] as? [[String: Any]] ?? []).first { cl in
            guard (cl["info"] as? [String: Any])?["kind"] as? String == "app",
                  let pid = (cl["principal"] as? [String: Any])?["pid"] as? Int else { return false }
            return pids.contains(Int32(pid))
        }
        guard let id = app?["client_id"] as? String else { return nil }
        let label = (app?["info"] as? [String: Any])?["label"] as? String
        return (id, label?.isEmpty == false ? label : nil)
    }

    /// The Rex app on this Mac among another Mac's server's clients. Its
    /// process there is no help (it's that Mac's sshd, or nothing), so:
    /// - a client the server knows by its Tailscale device is this Mac's if
    ///   the device is the one Munja's own connection comes from (`node`);
    /// - one that came in another way (over ssh) is this Mac's if it has the
    ///   label this Mac's Rex app has on its own server (`label`).
    /// Of several, one attached to the session, else the first.
    static func remoteApp(in clients: [[String: Any]], label: String?, node: String?, session: String) -> String? {
        let mine = clients.filter { cl in
            guard (cl["info"] as? [String: Any])?["kind"] as? String == "app", cl["connection_state"] as? String != "lost" else { return false }
            if let n = (cl["principal"] as? [String: Any])?["node"] as? String, !n.isEmpty { return n == node }
            guard let label, let l = (cl["info"] as? [String: Any])?["label"] as? String else { return false }
            return l == label
        }
        let attached = mine.first { ($0["session_ids"] as? [String])?.contains(session) == true }
        return (attached ?? mine.first)?["client_id"] as? String
    }

    // MARK: Sending

    private static let sendQueue = DispatchQueue(label: "com.davidkim.munja.rex.send", qos: .userInitiated)

    /// The text as one paste: bracketed, so a line break is a new line in the
    /// prompt, not Return. Control characters other than newline and tab are
    /// dropped, so nothing in the text can end the paste early or press keys.
    static func pasteText(_ text: String) -> String {
        let clean = text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.filter { s in
            s == "\n" || s == "\t" || !(s.value < 0x20 || s.value == 0x7f || (0x80...0x9f).contains(s.value))
        }
        return "\u{1b}[200~" + String(String.UnicodeScalarView(clean)) + "\u{1b}[201~"
    }

    /// How a send went: not sent (why), or pasted, and whether Return was pressed (or why not).
    enum Sent {
        case failed(String)
        /// The paste went out and the server didn't say it arrived (why): it
        /// may be there, so it isn't for sending again without a look.
        case unsure(String)
        case pasted(submitted: Bool, notSubmitted: String?)
    }

    /// Paste `text` into the pane, then press Return if `submit`.
    /// - Only into a pane whose program takes a paste (bracketed paste on), so
    ///   the text can't run as keystrokes in something else.
    /// - Not into an agent waiting on you (a permission or a question): a
    ///   paste or a Return could answer it.
    /// - Return into an agent only when it has said where it is. One that
    ///   hasn't reported yet may be showing a prompt of its own (Codex asks to
    ///   update at launch), and Return would answer that. A shell is fine.
    /// `agentOnly`: the pane was chosen in ⌘J, not looked at in Rex, so it's
    /// sent to only while an agent runs there (see `deliver`).
    /// `done` runs on the main thread.
    static func send(_ text: String, to pane: Pane, submit: Bool, agentOnly: Bool, done: @escaping (Sent) -> Void) {
        sendQueue.async {
            let r = sendNow(text, to: pane, submit: submit, agentOnly: agentOnly).sent
            DispatchQueue.main.async { done(r) }
        }
    }

    /// The send, on the calling thread (never the main one). `noAnswer`: the
    /// pane's Mac itself didn't answer, so nothing else asked of it now will
    /// be (and why).
    private static func sendNow(_ text: String, to pane: Pane, submit: Bool, agentOnly: Bool) -> (sent: Sent, noAnswer: String?) {
        do {
            let notSubmitted: String?
            if let host = pane.host {
                // On another Mac: over the connection that follows its server, which is open already.
                guard let live = remotes.live(for: host) else {
                    let why = "Munja isn't connected to \(host.name)"
                    throw RexConnection.Failure(why, noAnswer: why)
                }
                notSubmitted = try live.send(text, to: pane, submit: submit, agentOnly: agentOnly)
            } else {
                let c = try RexConnection()
                defer { c.close() }
                let all = try c.call("session.attach_all", ["event_scope": "session"]) as? [String: Any]
                let session = (all?["sessions"] as? [[String: Any]])?.first { $0["session_id"] as? String == pane.session }
                guard let session else { throw RexConnection.Failure("its session is gone") }
                var wrote = false
                do {
                    notSubmitted = try deliver(c, text, to: pane, sessionLabel: session["label"] as? String ?? "", submit: submit,
                                               agentOnly: agentOnly) { wrote = true }
                } catch let e as RexConnection.Failure where wrote && e.code == nil && c.broken {
                    // The paste had gone out, and the connection failed before Rex said it
                    // arrived (or that Return did): it may well be there, as on another Mac.
                    throw RexConnection.Failure("Rex didn't say it arrived: look there before sending it again", mayHaveArrived: true)
                }
            }
            return (.pasted(submitted: submit && notSubmitted == nil, notSubmitted: notSubmitted), nil)
        } catch let e as RexConnection.Failure where e.mayHaveArrived {
            return (.unsure(e.message), e.noAnswer)
        } catch let e as RexConnection.Failure {
            return (.failed(e.code == "not_found" ? "its pane is closed" : e.message), e.noAnswer)
        } catch {
            return (.failed(error.localizedDescription), nil)
        }
    }

    /// One send of a multi-send: where it went, how it went, and how long it took.
    struct Delivery {
        let pane: Pane
        let sent: Sent
        let ms: Double

        /// The text arrived (whether or not Return was pressed).
        var arrived: Bool { if case .pasted = sent { return true } else { return false } }
        /// It may have arrived: the server didn't say (why).
        var unsure: String? { if case .unsure(let why) = sent { return why } else { return nil } }
        /// Why it didn't arrive, or may not have.
        var whyNot: String? {
            switch sent {
            case .failed(let why), .unsure(let why): return why
            case .pasted: return nil
            }
        }
        var notSubmitted: String? { if case .pasted(_, let why) = sent { return why } else { return nil } }
    }

    private static let fanQueue = DispatchQueue(label: "com.davidkim.munja.rex.fan", qos: .userInitiated, attributes: .concurrent)

    /// ⌘↵ in ⌘J with threads marked: `text` into every one of `panes`, each
    /// exactly as `send` would (the same checks, the same Return rules), and
    /// only where an agent is running (they were chosen in ⌘J). The
    /// Macs are sent to at the same time, a thread of their own each; one
    /// Mac's panes go one after another, so each gets the whole of its
    /// server's time limit. A Mac that doesn't answer fails its remaining
    /// panes at once rather than after the limit again for each.
    /// `done` runs on the main thread, with the deliveries in `panes`' order.
    static func sendAll(_ text: String, to panes: [Pane], submit: Bool, done: @escaping ([Delivery]) -> Void) {
        var byMac: [String: [Int]] = [:]
        for (i, p) in panes.enumerated() { byMac[p.host?.id ?? "", default: []].append(i) }
        let lock = NSLock()
        var out = [Delivery?](repeating: nil, count: panes.count)
        let all = DispatchGroup()
        for indexes in byMac.values {
            fanQueue.async(group: all) {
                var gone: String?
                for i in indexes {
                    let pane = panes[i]
                    let t0 = CFAbsoluteTimeGetCurrent()
                    let sent: Sent
                    if let gone {
                        sent = .failed(gone)
                    } else {
                        let r = sendNow(text, to: pane, submit: submit, agentOnly: true)
                        sent = r.sent
                        gone = r.noAnswer
                    }
                    let d = Delivery(pane: pane, sent: sent, ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000)
                    lock.lock()
                    out[i] = d
                    lock.unlock()
                }
            }
        }
        all.notify(queue: .main) { done(out.compactMap { $0 }) }
    }

    /// How a send's reason starts when it's about the thread itself, and how
    /// that reads after the thread's name.
    private static let aboutThread = [("it's ", " is "), ("its ", "’s "), ("it ", " ")]

    /// The reason is about the thread ("it's asking…"), not about something
    /// else ("iMac isn't answering").
    static func isAboutThread(_ why: String) -> Bool { aboutThread.contains { why.hasPrefix($0.0) } }

    /// What a send said of "it" ("it's asking your permission: answer it in
    /// Rex first", "its pane is closed"), said of a thread by name, for a
    /// message about several: "Audit is asking your permission: …", "Audit’s
    /// pane is closed". `brief`: without the advice after the colon (the
    /// thread's row says what it's waiting for). A reason about something
    /// else is said whole: "Audit: iMac didn't say it arrived: look there…".
    static func said(_ name: String, _ why: String, brief: Bool) -> String {
        var w = why
        if brief, isAboutThread(w), let r = w.range(of: ": ") { w = String(w[..<r.lowerBound]) }
        for (it, to) in aboutThread where w.hasPrefix(it) { return name + to + String(w.dropFirst(it.count)) }
        return name + ": " + w
    }

    /// The send itself, on the pane's server: the checks, the paste, and
    /// Return if `submit`. Why Return wasn't pressed, if it wasn't.
    /// `writing` runs just before the paste goes out (after it, a failure no
    /// longer means nothing arrived).
    ///
    /// Whatever Rex doesn't say counts against sending: no word on what the
    /// pane's program is doing, and nothing is sent; no word on what runs
    /// there, and Return isn't pressed.
    ///
    /// `agentOnly`: only into a pane where an agent is running now. A pane
    /// picked in ⌘J isn't one you are looking at, and its agent may have
    /// quit since it was listed (a "done" status outlives the agent that
    /// reported it): the shell left there takes a paste too, and would run
    /// the draft as commands on Return.
    static func deliver(_ c: RexConnection, _ text: String, to pane: Pane, sessionLabel: String, submit: Bool,
                        agentOnly: Bool, writing: () -> Void = {}) throws -> String? {
        #if MUNJA_CONTROL
        if fenced(sessionLabel) { throw RexConnection.Failure("test mode: not sending outside \(testFence ?? "")") }
        #endif
        // The three things to know first, asked together: one round trip (it matters on another Mac).
        let at: [String: Any] = ["session_id": pane.session, "block_id": pane.block]
        let asked = try c.calls(["modes", "program_status", "process"].map { ("com.superlogical.terminal." + $0, at) })
        let modes = try asked[0].get() as? [String: Any]
        let paste = (modes?["modes"] as? [[String: Any]])?.first { $0["number"] as? Int == 2004 && $0["ansi"] as? Bool != true }
        guard paste?["set"] as? Bool == true else {
            throw RexConnection.Failure("nothing there is waiting for a message (no agent at its prompt)")
        }
        // No word on what it's doing: it may be asking something.
        guard let records = (try? asked[1].get() as? [String: Any])?["records"] as? [[String: Any]] else {
            throw RexConnection.Failure("Rex didn't say what it's doing")
        }
        let root = records.first { $0["id"] == nil }
        // Any record, not only the agent's own: an agent can sit at its prompt
        // while something it started (a record with an ID) waits for an answer.
        if let asking = records.first(where: { $0["state"] as? String == "blocked" }) {
            let kind = asking["kind"] as? String
            throw RexConnection.Failure(kind == "permission" ? "it's asking your permission: answer it in Rex first"
                : kind == "question" ? "it's asking you a question: answer it in Rex first"
                : "it's waiting on you: answer it in Rex first")
        }
        let process = try? asked[2].get() as? [String: Any]
        let fg = process?["foreground"] as? [String: Any]
        if agentOnly {
            guard process != nil else { throw RexConnection.Failure("Rex didn't say what's running there") }
            guard agentIsRunning(root: root, foreground: fg) else { throw RexConnection.Failure("its agent isn't running there any more") }
        }
        writing()
        try c.terminal("write", session: pane.session, block: pane.block, args: ["data": pasteText(text)])
        guard submit else { return nil }
        // No word on what runs there: it may be an agent that hasn't reported yet.
        guard process != nil else { return "Rex didn't say what's running there, so press Return there" }
        // An agent that hasn't reported yet may be on a prompt of its
        // own; a shell or another program takes Return as typed.
        if root == nil, agent(running: fg) != nil {
            return "it hasn't told Rex it's at its prompt yet, so press Return there"
        }
        try c.terminal("write", session: pane.session, block: pane.block, args: ["data": "\r"])
        return nil
    }
}
