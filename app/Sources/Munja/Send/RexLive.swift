import Foundation

/// The agents in one Rex server's panes, kept current for ⌘J and the footer.
/// One connection to the server for as long as Munja runs, on a thread of its
/// own: it attaches to every session, reads everything once, and from then on
/// follows the server's events (a status, a title, a foreground process, a
/// tab, a pane, a session), so nothing is asked again while nothing changes.
/// There's one of these for this Mac's server and one for each other Mac's.
///
/// The main thread only ever gets a finished list (`onChange`), so typing
/// never waits on Rex, however slow Rex is (or however asleep that Mac).
///
/// - Rex restarts, or the connection drops: connect again, at once and then
///   with a growing wait (0.5 s doubling to 30 s).
/// - The server says it dropped an event (one too large to send): connect and
///   read everything again at once. The list stays as it is until the new one
///   is read: nothing was lost but one event's news.
/// - A server that won't send events: ask for the whole list instead, as ⌘J
///   used to, every 2 s while ⌘J is open.
/// - Another Mac's server: its connection (TLS, slow to open) is also the one
///   a send, a jump or "which pane is focused" goes over (`perform`), so
///   those find it open.
final class RexLive {
    struct Snapshot {
        /// In Rex's sidebar order: session by session, tab by tab.
        var panes: [Rex.AgentPane] = []
        /// Why there's no list (Rex isn't running, say).
        var error: String?
        /// Kept current by events (false: asked again while ⌘J is open).
        var live = false
        /// How long reading everything took.
        var ms = 0.0
        /// The Mac whose list it is (nil: this one, or one not reached yet).
        var host: Rex.Host?
        /// Each session's focused pane: the one focused in its active tab
        /// (session ID to block ID), which is the thread Rex shows while it
        /// shows that session. Any pane, not only an agent's.
        var focus: [String: String] = [:]
    }

    /// Another Mac's server, as this Mac's host list has it (nil: this Mac's own).
    let listed: Rex.Listed?

    init(_ listed: Rex.Listed? = nil) {
        self.listed = listed
        tag = listed.map { "rex live [\($0.label)]" } ?? "rex live"
    }

    /// What the log calls it.
    private let tag: String

    /// A new list, on the main thread: at most one about every 100 ms, and
    /// only when something in it changed.
    var onChange: ((Snapshot) -> Void)?

    /// The shortest time between two lists (a burst of events makes one).
    static let pace = 0.1
    /// While the panel is hidden nobody is looking, so the thread reads what
    /// has arrived only this often (seconds) instead of waking for each event.
    static var hiddenNap = 0.25

    #if MUNJA_CONTROL
    /// Tests: take the server as one that sends no events.
    static var testNoEvents = false
    #endif

    private struct NoEvents: Error {}
    /// An event too large to send was dropped: what it said is lost.
    private struct Resync: Error {}
    /// The address reached this Mac's own server: nothing to follow twice.
    private struct Own: Error {}
    /// Told to stop.
    private struct Stopped: Error {}

    // Shared with other threads, under `cond`.
    private let cond = NSCondition()
    private var started = false
    private var stopped = false
    private var visible = false
    private var watching = false
    private var kicked = false
    private var connection: RexConnection?
    private var counts = Counts()
    /// The Mac, once its server has said who it is.
    private var hostNow: Rex.Host?
    /// The sessions the server has, or had when last connected.
    private var sessionIDs = Set<String>()
    /// What other threads asked of the connection (`perform`), oldest first.
    private var jobs: [Job] = []
    #if MUNJA_CONTROL
    private var stalled = false
    /// Tests: take the server as having just said it dropped an event.
    private var testDropped = false
    #endif

    /// The Mac this follows, once reached (nil for this Mac's own server).
    var host: Rex.Host? {
        cond.lock()
        defer { cond.unlock() }
        return hostNow
    }

    /// What to call the Mac in a message.
    var name: String { host?.name ?? listed.map(Rex.macName) ?? "this Mac" }

    /// Whether the server has this session (as of its last event; while the
    /// connection is down, as of when it dropped).
    func has(session: String) -> Bool {
        cond.lock()
        defer { cond.unlock() }
        return sessionIDs.contains(session)
    }

    private struct Counts {
        var connects = 0
        /// Events the server sent, and how many of them were parsed.
        var sent = 0
        var events = 0
        var lists = 0
        var mode = "starting"
    }

    func start() {
        cond.lock()
        defer { cond.unlock() }
        guard !started else { return }
        started = true
        let t = Thread { [self] in run() }
        t.name = "com.davidkim.munja.rex.live"
        t.qualityOfService = .userInitiated
        t.start()
    }

    /// The panel came on screen or left it. On screen, news shows as it happens.
    func setVisible(_ on: Bool) { set { if visible != on { visible = on; kicked = kicked || on } } }

    /// ⌘J opened or closed (without events, the list is asked for while it's open).
    func setWatching(_ on: Bool) { set { if watching != on { watching = on; kicked = kicked || on } } }

    private func set(_ change: () -> Void) {
        cond.lock()
        change()
        cond.broadcast()
        cond.unlock()
    }

    private var isVisible: Bool {
        cond.lock()
        defer { cond.unlock() }
        return visible
    }

    private var isStopped: Bool {
        cond.lock()
        defer { cond.unlock() }
        return stopped
    }

    /// For good (its Mac left the host list): the connection closes and the thread ends.
    func stop() {
        cond.lock()
        stopped = true
        kicked = true
        connection?.interrupt()
        cond.broadcast()
        cond.unlock()
    }

    /// Try to connect now, whatever the wait.
    func retry() { set { kicked = true } }

    /// ⌘J opened, or this Mac woke: make sure of the connection now. One
    /// that's waiting to try again tries now. One to another Mac that looks
    /// open is asked something small: a Mac that fell asleep says nothing,
    /// and its list should go rather than stay as it was.
    func check() {
        guard listed != nil else { retry(); return }
        DispatchQueue.global(qos: .utility).async {
            _ = try? self.perform(within: 2) { c in try c.call("server.status") }
        }
    }

    /// Sleep up to `seconds`; a kick (the panel shown, ⌘J opened) ends it early.
    private func rest(_ seconds: Double, while go: () -> Bool = { true }) {
        let until = Date().addingTimeInterval(seconds)
        cond.lock()
        while !kicked, go(), cond.wait(until: until) {}
        kicked = false
        cond.unlock()
    }

    private func note(_ change: (inout Counts) -> Void) {
        cond.lock()
        change(&counts)
        cond.unlock()
    }

    private func log(_ s: @autoclosure () -> String) {
        #if MUNJA_CONTROL
        let line = tag + ": " + s()
        DispatchQueue.main.async { DebugLog.add(line) }
        #endif
    }

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    // MARK: The thread

    private func run() {
        var delay = 0.5
        while !isStopped {
            var liveSince: Double?
            do {
                try follow { liveSince = RexLive.now }
            } catch is NoEvents {
                log("no events from this server, asking instead")
                note { $0.mode = "polling" }
                poll()
                continue
            } catch is Own {
                log("this is this Mac's own server: not followed twice")
                note { $0.mode = "own" }
                return
            } catch is Stopped {
                break
            } catch is Resync {
                // Not a lost connection: the server is there, and one event's news isn't.
                // The rows stay (no error, no wait) until everything has been read again.
                if isStopped { break }
                log("the server dropped an event: reading everything again")
                continue
            } catch {
                if isStopped { break }
                let why = (error as? RexConnection.Failure)?.message ?? "\(error)"
                log("\(liveSince != nil ? "dropped" : "not connected") (\(why))")
                note { $0.mode = "down" }
                if let t = liveSince {
                    // Another Mac that drops has most likely gone to sleep, and finding that
                    // out takes seconds: its agents leave the list now, not then.
                    if listed != nil { publish(Snapshot(error: why), force: false) }
                    // It held for a while: Rex may be right back (it closes a client that
                    // falls behind). One that keeps dropping is in trouble, so wait longer each time.
                    if RexLive.now - t > 10 { delay = 0.5; continue }
                } else {
                    publish(Snapshot(error: why), force: false)
                }
            }
            rest(delay)
            delay = min(delay * 2, 30)
        }
        note { $0.mode = "stopped" }
        log("stopped")
    }

    private func connect() throws -> RexConnection {
        guard let listed else { return try RexConnection(timeout: 3) }
        let who = "Rex on \(name)"
        #if MUNJA_CONTROL
        cond.lock()
        let stall = stalled
        cond.unlock()
        if stall {
            // As a Mac that's asleep: no answer, for as long as Munja waits.
            Thread.sleep(forTimeInterval: 3)
            throw RexConnection.Failure("\(who) didn't answer")
        }
        #endif
        return try RexConnection(endpoint: listed.endpoint, who: who, timeout: 3)
    }

    // MARK: Following events

    // What Rex has, as last read or told. Only the thread touches these.
    private struct Tab {
        var label: String
        var blocks: [(id: String, label: String)]
    }
    private struct Session {
        var label: String
        var revision = -1
        /// Its tabs or panes changed since `revision`: read its view again.
        var stale = true
        var tabs: [Tab] = []
        /// The pane focused in its active tab.
        var focused: String?
    }
    private var order: [String] = []
    private var sessions: [String: Session] = [:]
    /// Terminal panes by block ID.
    private var panes: [String: Rex.Facts] = [:]
    /// Panes whose status, process and title have been asked for once (events keep them current after).
    private var asked = Set<String>()
    private var shown: Snapshot?

    private static let terminal = "com.superlogical.terminal"

    /// Connect, read everything, then follow events until the connection fails.
    private func follow(live: () -> Void) throws {
        let c = try connect()
        cond.lock(); connection = c; cond.unlock()
        defer {
            // (The sessions it had are still taken as its own while it's away: ⌘↵ into
            // one of them says the Mac isn't answering, rather than pasting into Rex.)
            cond.lock(); connection = nil; cond.unlock()
            c.close()
        }
        if isStopped { throw Stopped() }
        if let listed {
            // Who it is: the same server by another address (or this Mac's own) is followed once.
            let asked = try c.calls([("server.status", nil), ("client.list", nil)])
            let id = (try? asked[0].get() as? [String: Any])?["host_id"] as? String ?? listed.endpoint.absoluteString
            if id == Rex.thisMac.hostID { throw Own() }
            let clients = (try? asked[1].get() as? [String: Any])?["clients"] as? [[String: Any]] ?? []
            // What its own Rex app calls it; with that app closed, the name it had, or the host's.
            let name = Rex.macName(clients: clients) ?? (host?.id == id ? host?.name : nil) ?? Rex.macName(listed)
            cond.lock(); hostNow = Rex.Host(id: id, name: name); cond.unlock()
            c.who = "Rex on \(name)"
        }
        c.keepsEvents = true
        titlesSeen = [:]
        c.skipsEvent = { [unowned self] in self.unneeded($0) }
        let t0 = RexLive.now
        let all: [String: Any]?
        do {
            #if MUNJA_CONTROL
            if RexLive.testNoEvents { throw NoEvents() }
            #endif
            // "all": panes' own events too (status, title, process), which "session" leaves out.
            all = try c.call("session.attach_all", ["event_scope": "all"]) as? [String: Any]
        } catch let e as RexConnection.Failure where e.code != nil {
            throw NoEvents()
        }
        order = []
        sessions = [:]
        panes = [:]
        asked = []
        for s in all?["sessions"] as? [[String: Any]] ?? [] {
            guard let sid = s["session_id"] as? String else { continue }
            order.append(sid)
            sessions[sid] = Session(label: s["label"] as? String ?? sid)
        }
        try readStale(c)
        let ms = (RexLive.now - t0) * 1000
        live()
        indexSessions()
        note { $0.connects += 1; $0.mode = "live" }
        publish(Snapshot(panes: list(), live: true, ms: ms, focus: focus()), force: true)
        log(String(format: "connected%@, %d sessions, %d panes read in %.1f ms", self.host.map { " to \($0.name)" } ?? "",
                   self.order.count, self.panes.count, ms))

        // Events that came while reading are kept, and say the same or newer:
        // each carries the whole new value, so taking one in twice does no harm.
        var last = RexLive.now
        var pending = false
        while true {
            // Something to show but the last list was just sent: wait out the rest of the pace.
            // (Something asked of the connection ends the wait: see perform.)
            let events = try c.events(wait: hasJobs ? 0 : pending ? max(0, last + RexLive.pace - RexLive.now) : 600)
            if isStopped { throw Stopped() }
            var changed = false
            let had = order.count
            for e in events where apply(e) { changed = true }
            #if MUNJA_CONTROL
            cond.lock()
            if testDropped { testDropped = false; resync = true }
            cond.unlock()
            #endif
            if resync { resync = false; throw Resync() }
            if order.count != had { indexSessions() }
            if try readStale(c) { changed = true }
            // After the news, so what's asked is answered from what's known now.
            try runJobs(c)
            pending = pending || changed
            if pending, RexLive.now - last >= RexLive.pace {
                if publish(Snapshot(panes: list(), live: true, ms: ms, focus: focus()), force: false) { last = RexLive.now }
                pending = false
            }
            if seen > 0 { note { $0.events += events.count; $0.sent += seen }; seen = 0 }
            if RexLive.hiddenNap > 0, !isVisible { rest(RexLive.hiddenNap) { !self.visible && self.jobs.isEmpty } }
        }
    }

    private func indexSessions() {
        let ids = Set(order)
        cond.lock()
        sessionIDs = ids
        cond.unlock()
    }

    // MARK: Asking the connection from another thread

    private final class Job {
        let run: (RexConnection) -> Void
        // Under `cond`.
        var cancelled = false
        var started = false
        var finished = false
        init(_ run: @escaping (RexConnection) -> Void) { self.run = run }
    }

    /// Nothing came back in time. `started`: it had been asked (so it may have happened).
    struct Unanswered: Error {
        var started: Bool
    }

    private var hasJobs: Bool {
        cond.lock()
        defer { cond.unlock() }
        return !jobs.isEmpty
    }

    /// Run `work` on this server's connection, from another thread (never
    /// the main one): the thread that follows the server stops listening, does
    /// it, and goes on. Only for another Mac's server, whose one connection
    /// is worth sharing. `work` runs on that thread, so it may read what the
    /// thread knows (`sessions`, `panes`).
    ///
    /// Waits up to `seconds`, whatever the state of the connection: one that
    /// is down is tried at once. After that it throws `Unanswered`, and the
    /// work won't start later; if it had started, the connection is cut, so
    /// whatever of it hadn't been sent never is.
    func perform<T>(within seconds: Double, _ work: @escaping (RexConnection) throws -> T) throws -> T {
        var result: Result<T, Error>?
        let job = Job { [cond] c in
            let r = Result { try work(c) }
            cond.lock()
            result = r
            cond.unlock()
        }
        let until = Date().addingTimeInterval(seconds)
        cond.lock()
        guard listed != nil, !stopped, counts.mode != "polling", counts.mode != "own" else {
            cond.unlock()
            let why = "Munja isn't connected to \(name)"
            throw RexConnection.Failure(why, noAnswer: why)
        }
        jobs.append(job)
        kicked = true
        connection?.nudge()
        cond.broadcast()
        while !job.finished, cond.wait(until: until) {}
        guard job.finished, let result else {
            job.cancelled = true
            // Not left waiting for a connection that may be long in coming (a Mac that's down).
            jobs.removeAll { $0 === job }
            if job.started { connection?.interrupt() }
            let started = job.started
            cond.unlock()
            throw Unanswered(started: started)
        }
        cond.unlock()
        return try result.get()
    }

    /// On the thread: do what was asked. Throws if the connection broke under one.
    private func runJobs(_ c: RexConnection) throws {
        while true {
            cond.lock()
            guard !jobs.isEmpty else { cond.unlock(); return }
            let job = jobs.removeFirst()
            job.started = !job.cancelled
            cond.unlock()
            guard job.started else { continue }
            job.run(c)
            cond.lock()
            job.finished = true
            cond.broadcast()
            cond.unlock()
            if c.broken { throw RexConnection.Failure("the connection to \(c.who) broke") }
        }
    }

    /// The pane the Rex app shows, when its session is one of this server's:
    /// the session's active tab and the pane focused in it, asked now (or
    /// `block`, in a test). What's in the pane is known already, from events.
    func front(session sid: String, block: String?) -> Rex.Front {
        do {
            return try perform(within: 2) { [self] c in
                // (A session that closed just now, or a view with no pane focused: not said.)
                guard let s = sessions[sid] else { return .unreachable(Rex.unsaid) }
                // Tests: outside the fence is as good as not followed.
                if Rex.fenced(s.label) { return .elsewhere }
                let view = try c.call("session.view", ["session_id": sid]) as? [String: Any] ?? [:]
                guard let at = Rex.focused(in: view, block: block) else { return .unreachable(Rex.unsaid) }
                let f = try panes[at.block] ?? Rex.facts(c, session: sid, block: at.block)
                // (Named as alone in its tab; where it's listed, the list's name for it is the one shown.)
                let d = Rex.named(f, blockLabel: at.blockLabel, window: at.windowLabel)
                return .pane(Rex.Pane(session: sid, block: at.block, label: d.name, sessionLabel: s.label, host: host))
            }
        } catch let e as RexConnection.Failure where e.code != nil {
            // The session just closed.
            return .unreachable(Rex.unsaid)
        } catch {
            return .unreachable("\(name) isn't answering")
        }
    }

    /// Rex.send, for a pane on this server. Why Return wasn't pressed, if it wasn't.
    func send(_ text: String, to pane: Rex.Pane, submit: Bool, agentOnly: Bool) throws -> String? {
        let wrote = Flag()
        do {
            return try perform(within: 3) { [self] c in
                guard let s = sessions[pane.session] else { throw RexConnection.Failure("its session is gone") }
                do {
                    return try Rex.deliver(c, text, to: pane, sessionLabel: s.label, submit: submit, agentOnly: agentOnly) { wrote.set() }
                } catch let e as RexConnection.Failure where e.code == nil && c.broken {
                    throw Unanswered(started: true)
                }
            }
        } catch is Unanswered {
            let quiet = "\(name) isn't answering"
            throw RexConnection.Failure(wrote.isSet ? "\(name) didn't say it arrived: look there before sending it again" : quiet,
                                        noAnswer: quiet, mayHaveArrived: wrote.isSet)
        }
    }

    /// Rex.show, for a pane on this server: this Mac's Rex app, one of the
    /// server's clients, goes to the pane's session and tab. `appLabel`: what
    /// this Mac's Rex app is called on its own server. What a test would
    /// have asked, for the log.
    func show(_ pane: Rex.Pane, appLabel: String?) throws -> String? {
        do {
            return try perform(within: 4) { [self] c in
                guard let s = sessions[pane.session] else { throw RexConnection.Failure("its session is gone") }
                return try Rex.reveal(c, pane, sessionLabel: s.label) { c in
                    let asked = try c.calls([("server.whoami", nil), ("client.list", nil)])
                    // The Tailscale device this connection comes from: this Mac.
                    let node = ((try? asked[0].get() as? [String: Any])?["principal"] as? [String: Any])?["node"] as? String
                    let clients = (try asked[1].get() as? [String: Any])?["clients"] as? [[String: Any]] ?? []
                    guard let id = Rex.remoteApp(in: clients, label: appLabel, node: node, session: pane.session) else {
                        throw RexConnection.Failure("Rex on this Mac isn't connected to \(name)")
                    }
                    return id
                }
            }
        } catch is Unanswered {
            throw RexConnection.Failure("\(name) isn't answering")
        }
    }

    /// Set on one thread, read on another.
    private final class Flag {
        private let lock = NSLock()
        private var on = false
        func set() { lock.lock(); on = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return on }
    }

    private var resync = false

    // MARK: Events not worth parsing

    private static let clientEvent = Array(#""type":"client_"#.utf8)
    private static let titleEvent = Array(#""name":"title_changed""#.utf8)
    private static let payloadKey = Array(#""payload":"#.utf8)
    private static let titleKey = Array(#""title":""#.utf8)
    /// Per pane, a hash of its last title event without the spinner.
    private var titlesSeen: [Int: Int] = [:]
    /// Events since the last count.
    private var seen = 0

    /// Whether an event (its JSON text) can't change the list, so it needn't
    /// be parsed. Two kinds make up nearly everything a busy server sends:
    /// - a client coming or going (each `rex` command an agent runs is one);
    /// - a working agent's title with only its spinner turned: the same as the
    ///   pane's last title event but for the spinner and the sequence number.
    private func unneeded(_ json: UnsafeRawBufferPointer) -> Bool {
        func find(_ what: [UInt8], from: Int = 0) -> Int? {
            guard let base = json.baseAddress,
                  let at = memmem(base + from, json.count - from, what, what.count) else { return nil }
            return base.distance(to: UnsafeRawPointer(at))
        }
        seen += 1
        if find(RexLive.clientEvent) != nil { return true }
        // {"type":"event","seq":N,"payload":{… session, pane … "title":"⠙ words" …}}
        guard find(RexLive.titleEvent) != nil, let start = find(RexLive.payloadKey),
              let key = find(RexLive.titleKey, from: start) else { return false }
        var at = key + RexLive.titleKey.count
        // Past the spinner: spaces, braille (U+2800–28FF) and dingbats (U+2700–27BF,
        // Claude Code's ✳). Nothing a title's own words could start with.
        while at < json.count {
            if json[at] == 0x20 { at += 1 }
            else if at + 2 < json.count, json[at] == 0xE2, (0x9C...0x9E).contains(json[at + 1]) || (0xA0...0xA3).contains(json[at + 1]) { at += 3 }
            else { break }
        }
        var pane = Hasher()
        pane.combine(bytes: UnsafeRawBufferPointer(rebasing: json[start..<key]))
        var rest = Hasher()
        rest.combine(bytes: UnsafeRawBufferPointer(rebasing: json[at...]))
        let (p, r) = (pane.finalize(), rest.finalize())
        if titlesSeen[p] == r { return true }
        titlesSeen[p] = r
        return false
    }

    /// Take in one event; whether it could change the list.
    private func apply(_ message: [String: Any]) -> Bool {
        guard let event = message["payload"] as? [String: Any], let type = event["type"] as? String else { return false }
        let p = event["payload"] as? [String: Any] ?? [:]
        switch type {
        case "session_event":
            guard let sid = p["session_id"] as? String, let e = p["event"] as? [String: Any],
                  let t = e["type"] as? String else { return false }
            return apply(t, e["payload"] as? [String: Any] ?? [:], session: sid)
        case "session_created":
            guard let s = p["session"] as? [String: Any], let sid = s["session_id"] as? String, sessions[sid] == nil else { return false }
            order.append(sid)
            sessions[sid] = Session(label: s["label"] as? String ?? sid)
            return true
        case "session_destroyed":
            guard let sid = p["session_id"] as? String, let s = sessions.removeValue(forKey: sid) else { return false }
            order.removeAll { $0 == sid }
            for b in s.tabs.flatMap(\.blocks) { forget(b.id) }
            return true
        case "session_moved":
            guard let sid = p["session_id"] as? String, sessions[sid] != nil else { return false }
            order.removeAll { $0 == sid }
            // Before that one, or last.
            let at = (p["before_session_id"] as? String).flatMap { order.firstIndex(of: $0) } ?? order.count
            order.insert(sid, at: at)
            return true
        case "event_dropped":
            resync = true
            return false
        default:
            // Clients coming and going, and whatever newer servers add.
            return false
        }
    }

    private func apply(_ type: String, _ p: [String: Any], session sid: String) -> Bool {
        guard sessions[sid] != nil else { return false }
        switch type {
        case "session_view_changed":
            // A tab or pane opened, closed, moved or was renamed, or the focus moved
            // (another tab, another pane): the view read again says which.
            guard let r = p["revision"] as? Int, r > sessions[sid]!.revision else { return false }
            sessions[sid]!.stale = true
            return false
        case "session_label_changed":
            guard let l = p["label"] as? String, l != sessions[sid]!.label else { return false }
            sessions[sid]!.label = l
            return true
        case "block_closed":
            guard let bid = p["block_id"] as? String, panes[bid] != nil else { return false }
            forget(bid)
            return true
        case "block_event":
            guard p["creator_name"] as? String == RexLive.terminal, let bid = p["block_id"] as? String,
                  let name = p["name"] as? String else { return false }
            let e = p["payload"] as? [String: Any] ?? [:]
            switch name {
            case "program_status_changed":
                // The root record is the agent's own (the one with no ID).
                guard e["id"] as? String == "", let r = e["record"] as? [String: Any] else { return false }
                panes[bid, default: Rex.Facts()].root = r
            case "program_status_removed":
                guard (e["ids"] as? [String])?.contains("") == true else { return false }
                panes[bid, default: Rex.Facts()].root = [:]
            case "process_changed":
                // An agent started or quit.
                panes[bid, default: Rex.Facts()].foreground = e["foreground"] as? [String: Any]
            case "child_exited":
                panes[bid, default: Rex.Facts()].foreground = nil
            case "title_changed":
                // An agent's spinner turns in its title ten times a second: only the words count.
                let t = e["title"] as? String ?? ""
                let old = panes[bid]?.title ?? ""
                panes[bid, default: Rex.Facts()].title = t
                return Rex.bareTitle(t) != Rex.bareTitle(old)
            default:
                return false
            }
            return true
        default:
            return false
        }
    }

    private func forget(_ block: String) {
        panes[block] = nil
        asked.remove(block)
    }

    /// Read again the view of each session whose tabs or panes changed, and
    /// what's in any pane not seen before. Whether anything was read.
    @discardableResult
    private func readStale(_ c: RexConnection) throws -> Bool {
        var read = false
        for sid in order where sessions[sid]?.stale == true {
            sessions[sid]!.stale = false
            read = true
            let view: [String: Any]
            do {
                view = try c.call("session.view", ["session_id": sid]) as? [String: Any] ?? [:]
            } catch let e as RexConnection.Failure where e.code != nil {
                // Gone already: its session_destroyed is on the way.
                continue
            }
            var s = sessions[sid]!
            s.revision = view["revision"] as? Int ?? s.revision
            if let l = view["label"] as? String { s.label = l }
            let windows = view["windows"] as? [[String: Any]] ?? []
            s.focused = windows.first { $0["window_id"] as? String == view["active_window_id"] as? String }?["focused_block_id"] as? String
            s.tabs = windows.map { w in
                var blocks: [(id: String, label: String)] = []
                for layer in w["layers"] as? [[String: Any]] ?? [] {
                    for b in layer["blocks"] as? [[String: Any]] ?? [] {
                        guard b["creator_name"] as? String == RexLive.terminal, let bid = b["block_id"] as? String else { continue }
                        blocks.append((bid, b["label"] as? String ?? ""))
                    }
                }
                return Tab(label: w["label"] as? String ?? "", blocks: blocks)
            }
            sessions[sid] = s
            for b in s.tabs.flatMap(\.blocks) where asked.insert(b.id).inserted {
                panes[b.id] = try Rex.facts(c, session: sid, block: b.id)
            }
        }
        return read
    }

    /// ⌘J's list from what's known now, in the order Rex.agentPanes gives.
    private func list() -> [Rex.AgentPane] {
        var out: [Rex.AgentPane] = []
        for sid in order {
            guard let s = sessions[sid] else { continue }
            for (i, tab) in s.tabs.enumerated() {
                // Several agents in one tab: a tab you named can't name them all.
                let shared = tab.blocks.filter { panes[$0.id].flatMap(Rex.app) != nil }.count > 1
                for b in tab.blocks {
                    guard let f = panes[b.id],
                          let a = Rex.agentPane(f, session: sid, sessionLabel: s.label, block: b.id, blockLabel: b.label,
                                                window: i + 1, windowLabel: tab.label, shared: shared, host: host) else { continue }
                    out.append(a)
                }
            }
        }
        return out
    }

    /// Each session's focused pane, from the views as last read.
    private func focus() -> [String: String] {
        var out: [String: String] = [:]
        for (sid, s) in sessions { if let b = s.focused { out[sid] = b } }
        return out
    }

    /// Hand the list to the main thread, unless it's the one it has. Whether it went.
    @discardableResult
    private func publish(_ s: Snapshot, force: Bool) -> Bool {
        var s = s
        s.host = host
        if !force, let old = shown, old.panes == s.panes, old.error == s.error, old.live == s.live, old.host == s.host,
           old.focus == s.focus { return false }
        shown = s
        note { $0.lists += 1 }
        DispatchQueue.main.async { [weak self] in self?.onChange?(s) }
        return true
    }

    // MARK: Without events

    /// Ask for the whole list: now, every 2 s while ⌘J is open, and whenever
    /// the panel comes on screen. After a minute, back to try for events.
    private func poll() {
        let until = RexLive.now + 60
        repeat {
            let t0 = RexLive.now
            let r = Result { try Rex.agentPanes({ try self.connect() }, host: self.host) }
            let ms = (RexLive.now - t0) * 1000
            switch r {
            case .success(let p): publish(Snapshot(panes: p, ms: ms), force: false)
            case .failure(let e): publish(Snapshot(error: e.localizedDescription, ms: ms), force: false)
            }
            cond.lock()
            let open = watching
            cond.unlock()
            rest(open ? 2 : max(0, until - RexLive.now))
        } while RexLive.now < until && !isStopped
    }

    // MARK: Tests

    #if MUNJA_CONTROL
    /// Cut the connection, as if Rex had dropped it.
    func drop() {
        cond.lock()
        connection?.interrupt()
        cond.unlock()
    }

    /// As if the server had just said it dropped an event.
    func dropEvent() {
        cond.lock()
        testDropped = true
        kicked = true
        connection?.nudge()
        cond.broadcast()
        cond.unlock()
    }

    /// The other Mac goes quiet, as one that fell asleep (or wakes again):
    /// nothing asked of it is answered, and it can't be connected to.
    func stall(_ on: Bool) {
        cond.lock()
        stalled = on
        connection?.stall(on)
        cond.unlock()
        if !on { retry() }
    }

    var debugState: [String: Any] {
        cond.lock()
        defer { cond.unlock() }
        var d: [String: Any] = ["mode": counts.mode, "connects": counts.connects, "sent": counts.sent, "events": counts.events,
                                "lists": counts.lists, "visible": visible, "watching": watching, "hiddenNap": RexLive.hiddenNap]
        if let listed {
            d["label"] = listed.label
            d["endpoint"] = listed.endpoint.absoluteString
            d["host"] = hostNow?.id ?? ""
            d["name"] = hostNow?.name ?? ""
            d["sessions"] = sessionIDs.count
            d["stalled"] = stalled
        }
        return d
    }
    #endif
}
