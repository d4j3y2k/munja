import AppKit

/// ⌘J's list: the agents running in Rex's panes, on the main thread. RexLive
/// keeps it current from the Rex server's events on a thread of its own, so
/// ⌘J opens on what's there now and a working agent turns to "done" in place.
///
/// Your other Macs are in it too: each server in this Mac's host list
/// (`hosts.list`, read again when ⌘J opens, at most once a minute) gets a
/// RexLive of its own, and its agents come after this Mac's. A Mac that
/// can't be reached adds nothing, and never holds up the rest.
final class RexSessions {
    /// This Mac's server.
    let live = RexLive()
    /// The other Macs' servers, in the host list's order.
    private(set) var remotes: [Remote] = []

    final class Remote {
        let live: RexLive
        var panes: [Rex.AgentPane] = []
        /// Each of its sessions' focused pane (`RexLive.Snapshot.focus`).
        var focus: [String: String] = [:]
        /// The same server as one listed before it, by another address: not followed.
        var double = false
        init(_ listed: Rex.Listed) { live = RexLive(listed) }
    }

    /// This Mac's agents, in Rex's sidebar order: session by session, tab by tab.
    private var local: [Rex.AgentPane] = []
    /// Each of this Mac's sessions' focused pane (`RexLive.Snapshot.focus`).
    private var localFocus: [String: String] = [:]
    /// Everything: this Mac's, then each other Mac's.
    private var all: [Rex.AgentPane] = []
    private(set) var ready = false
    /// Why there's no list (Rex isn't running, say).
    private(set) var error: String?
    /// Kept current by Rex's events (false: asked again while ⌘J is open).
    private(set) var isLive = false
    private(set) var lastMs = 0.0
    /// The list changed (main thread).
    var onChange: (() -> Void)?
    /// This visit's Recent order (panes' keys), fixed when ⌘J opens (or by
    /// Rex's first answer, if the list isn't live) so the rows and their ⌘
    /// numbers hold still while it's open.
    private var recentOrder: [String]?
    /// The thread Rex showed when `recentOrder` was taken: first in Recent for the rest of the visit.
    private var recentTop: String?
    private var listedThisVisit = false

    static let recentCount = 5

    var panes: [Rex.AgentPane] {
        #if MUNJA_CONTROL
        // Tests: only their own sessions.
        if Rex.testFence != nil { return all.filter { !Rex.fenced($0.pane.sessionLabel) } }
        #endif
        return all
    }

    /// Connect to Rex and keep the list current from now on.
    func start() {
        live.onChange = { [weak self] s in
            guard let self else { return }
            self.error = s.error
            self.isLive = s.live
            self.lastMs = s.ms
            self.ready = true
            self.listedThisVisit = true
            self.took(s, from: "") { self.local = s.panes; self.localFocus = s.focus }
        }
        live.start()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                          queue: .main) { [weak self] _ in self?.woke() }
        readHosts()
    }

    /// A server's new list (`keep` puts it where it belongs): into the whole
    /// one, and on to ⌘J and the footer.
    private func took(_ s: RexLive.Snapshot, from mac: String, keep: () -> Void) {
        #if MUNJA_CONTROL
        let news = self.news(s.panes)
        #endif
        keep()
        all = local + remotes.flatMap(\.panes)
        onChange?()
        #if MUNJA_CONTROL
        let late = news.map { String(format: " %@ %.1f ms after its report", $0.0, (CFAbsoluteTimeGetCurrent() - $0.1) * 1000) }
        DebugLog.add("rex sessions\(mac): \(self.panes.count) agents\(s.live ? "" : " (asked)")\(s.error.map { " (\($0))" } ?? "")\(late.joined(separator: ";"))")
        #endif
    }

    // MARK: The other Macs

    private var hostsRead = -Double.infinity
    private var readingHosts = false
    private static let hostsQueue = DispatchQueue(label: "com.davidkim.munja.rex.hosts", qos: .utility)

    /// Read this Mac's host list again, and follow what's in it now: a new
    /// host is connected to, one that left is let go. Off the main thread.
    /// If Rex isn't running here, the hosts stay as they were.
    func readHosts() {
        guard !readingHosts else { return }
        readingHosts = true
        hostsRead = ProcessInfo.processInfo.systemUptime
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: Rex.appBundleID).map(\.processIdentifier))
        RexSessions.hostsQueue.async {
            let r = Result { try Rex.listedHosts(appPIDs: pids) }
            DispatchQueue.main.async {
                self.readingHosts = false
                switch r {
                case .success(let hosts): self.follow(hosts)
                case .failure(let e):
                    // Rex isn't running here yet: the next ⌘J asks again.
                    self.hostsRead = -.infinity
                    DebugLog.add("rex hosts: not read (\(e.localizedDescription))")
                }
            }
        }
    }

    private func follow(_ hosts: [Rex.Listed]) {
        guard hosts != remotes.compactMap(\.live.listed) else { return }
        var next: [Remote] = []
        for h in hosts {
            if let r = remotes.first(where: { $0.live.listed == h }) { next.append(r); continue }
            let r = Remote(h)
            r.live.onChange = { [weak self, weak r] s in
                guard let self, let r, self.remotes.contains(where: { $0 === r }) else { return }
                self.took(s, from: r)
            }
            r.live.setVisible(visible)
            r.live.setWatching(watching)
            r.live.start()
            next.append(r)
        }
        for r in remotes where !next.contains(where: { $0 === r }) { r.live.stop() }
        remotes = next
        Rex.remotes.all = next.map(\.live)
        DebugLog.add("rex hosts: \(hosts.map { "\($0.label) \($0.endpoint.absoluteString)" }.joined(separator: ", "))")
        all = local + remotes.flatMap(\.panes)
        onChange?()
    }

    private func took(_ s: RexLive.Snapshot, from r: Remote) {
        // The same server as one listed before it (two addresses for one Mac): once is enough.
        if let id = s.host?.id, !r.double,
           remotes.prefix(while: { $0 !== r }).contains(where: { !$0.double && $0.live.host?.id == id }) {
            r.double = true
            r.live.stop()
            DebugLog.add("rex hosts: \(r.live.listed?.label ?? "") is \(s.host?.name ?? id) again, not followed twice")
        }
        let s = r.double ? RexLive.Snapshot() : s
        took(s, from: " [\(r.live.name)]") { r.panes = s.panes; r.focus = s.focus }
    }

    private var visible = false
    private var watching = false

    /// The panel came on screen or left it. On screen, news shows as it happens.
    func setVisible(_ on: Bool) {
        visible = on
        live.setVisible(on)
        for r in remotes { r.live.setVisible(on) }
    }

    /// This Mac woke: every connection is in doubt (the other Macs' most of all).
    private func woke() {
        DebugLog.add("rex hosts: awake, checking connections")
        live.check()
        for r in remotes where !r.double { r.live.check() }
    }

    #if MUNJA_CONTROL
    /// Tests: the agents whose status is new in this list, and when each reported it.
    private func news(_ new: [Rex.AgentPane]) -> [(String, Double)] {
        let old = Dictionary(all.map { ($0.pane.block, $0) }, uniquingKeysWith: { a, _ in a })
        return new.compactMap { a in
            guard let u = a.updated, !Rex.fenced(a.pane.sessionLabel), let o = old[a.pane.block],
                  o.updated != u else { return nil }
            return ("\(a.pane.label): \(RexSessions.status(a, now: nil).1)", u.timeIntervalSinceReferenceDate)
        }
    }
    #endif

    /// ⌘J opens: Recent is worked out again, from the live list as it is now.
    /// The other Macs are checked on behind it (one that fell asleep stops
    /// being listed; one that's back is connected to now), and the host list
    /// is read again if that was a minute ago.
    func beginVisit() {
        recentOrder = nil
        leanThisVisit = nil
        listedThisVisit = isLive
        watching = true
        live.setWatching(true)
        for r in remotes where !r.double {
            r.live.setWatching(true)
            r.live.check()
        }
        if ProcessInfo.processInfo.systemUptime - hostsRead > 60 { readHosts() }
    }

    func endVisit() {
        watching = false
        live.setWatching(false)
        for r in remotes { r.live.setWatching(false) }
    }

    /// The agent in a pane, if one is listed there.
    func agent(in p: Rex.Pane) -> Rex.AgentPane? {
        panes.first { $0.pane.isSame(p) }
    }

    /// The pane as listed now (its name may have changed since it was picked).
    func current(_ p: Rex.Pane) -> Rex.Pane? { agent(in: p)?.pane }

    /// The pane Rex shows while its window is on `session`: the one focused
    /// in the session's active tab, as its server last said (nothing is
    /// asked), with the agent in it if one is listed there. nil for a
    /// session no server Munja follows has, or one not read yet.
    func shown(session sid: String) -> (block: String, agent: Rex.AgentPane?)? {
        var at: (block: String, host: String?)?
        if let b = localFocus[sid] { at = (b, nil) }
        else if let r = remotes.first(where: { !$0.double && $0.focus[sid] != nil }) { at = (r.focus[sid]!, r.live.host?.id) }
        guard let at else { return nil }
        return (at.block, all.first { $0.pane.session == sid && $0.pane.block == at.block && $0.pane.host?.id == at.host })
    }

    /// The rows for what's typed. Nothing typed: Recent (the thread Rex
    /// shows first, where ⌘↵ goes now, then the threads you went to, the
    /// latest first, ⌘1–⌘5), then every agent under its session in Rex's
    /// sidebar order. Typed: the best matches by name, session, agent and
    /// project, the first five numbered.
    /// `visits`: the threads you went to, the latest first.
    func entries(_ raw: String, current target: Rex.Pane?, visits: [RexVisit], now: Date) -> [PickEntry] {
        let words = raw.split(whereSeparator: \.isWhitespace).map { Fuzzy.key(String($0)) }
        func entry(_ a: Rex.AgentPane, id: String, flat: Bool, number: Int?) -> PickEntry {
            var e = PickEntry(kind: .session, id: id + a.pane.key, title: a.pane.label)
            e.pane = a.pane
            // Under its session, the header says which Mac; alone, the row does.
            var parts = flat ? [a.pane.sessionLabel] + (a.pane.host.map { [$0.name] } ?? []) + [a.agentName] : [a.agentName]
            if a.project != a.pane.label, !a.project.isEmpty { parts.append(a.project) }
            e.detail = parts.joined(separator: " · ")
            let (symbol, status, attention) = RexSessions.status(a, now: now)
            e.symbol = symbol
            e.accent = attention
            e.number = number
            let isTarget = target.map { $0.isSame(a.pane) } ?? false
            e.shortcut = status + (isTarget ? "  ✓" : "") + (number.map { "    ⌘\($0)" } ?? "")
            return e
        }
        if words.isEmpty {
            let top = recent(target: target, visits: visits.map(\.key))
            var out: [PickEntry] = top.isEmpty ? [] : [.header("Recent")]
            out += top.enumerated().map { i, a in entry(a, id: RexSessions.recentPrefix, flat: true, number: i + 1) }
            var order: [String] = []
            var bySession: [String: [Rex.AgentPane]] = [:]
            for a in panes {
                if bySession[a.pane.session] == nil { order.append(a.pane.session) }
                bySession[a.pane.session, default: []].append(a)
            }
            for sid in order {
                guard let group = bySession[sid] else { continue }
                // "atlas-quiet-fern · iMac": a session on another Mac says which.
                let p = group[0].pane
                out.append(.header(p.sessionLabel + (p.host.map { " · " + $0.name } ?? "")))
                out += group.sorted { $0.window < $1.window }.map { entry($0, id: "pane:", flat: false, number: nil) }
            }
            return out
        }
        // Worked out once a visit, so the rows and their numbers hold still while ⌘J is open.
        if leanThisVisit == nil { leanThisVisit = RexSessions.bias(visits, current: target, now: now) }
        return RexSessions.matches(panes, words, lean: leanThisVisit ?? [:]).enumerated().map { i, a in
            entry(a, id: "pane:", flat: true, number: i < RexSessions.recentCount ? i + 1 : nil)
        }
    }

    /// The agents the typed words find, best match first. Equal matches stay
    /// in the order given (Rex's sidebar order), which holds still while ⌘J
    /// is open: by the latest news, an agent reporting would swap two rows,
    /// and their ⌘ numbers, under the keys.
    /// `lean`: points a thread gets for you going there often and lately
    /// (`bias`), added to how well it matches (the average over the words).
    static func matches(_ panes: [Rex.AgentPane], _ words: [[UInt8]], lean: [String: Double] = [:]) -> [Rex.AgentPane] {
        var scored: [(Rex.AgentPane, Double, Int)] = []
        let n = Double(max(1, words.filter { !$0.isEmpty }.count))
        for (i, a) in panes.enumerated() {
            // The Mac's name finds its agents: "imac". So do a thread's other names: in a tab
            // you renamed, the agent's own title for the conversation still finds it.
            let key = Fuzzy.key([a.pane.label, a.pane.sessionLabel, a.agentName, a.project, a.pane.host?.name ?? "", a.aka].joined(separator: " "))
            if let s = Fuzzy.score(words, key, lastStart: 0) { scored.append((a, s / n + (lean[a.pane.key] ?? 0), i)) }
        }
        scored.sort { x, y in x.1 != y.1 ? x.1 > y.1 : x.2 < y.2 }
        return scored.map(\.0)
    }

    static let recentPrefix = "recent:"

    /// This visit's `bias`, fixed when ⌘J opens.
    private var leanThisVisit: [String: Double]?

    /// The most going there can add to a typed match (a match is 20–100).
    static let biasMost = 30.0

    /// What going to a thread often and lately adds to its typed match: up
    /// to `biasMost` points for one you keep going back to today, 15 for
    /// one visit just now, 10 for one yesterday, almost nothing after a week
    /// (see `RexVisit.strength`). Not the thread Rex shows now: you're in it
    /// already, and typing is for finding another.
    static func bias(_ visits: [RexVisit], current: Rex.Pane?, now: Date) -> [String: Double] {
        let t = now.timeIntervalSinceReferenceDate
        var out: [String: Double] = [:]
        for v in visits where v.key != current?.key {
            let w = v.strength(at: t)
            out[v.key] = biasMost * w / (1 + w)
        }
        return out
    }

    /// Recent's agents: the thread Rex shows first, then the threads you
    /// went to, in this visit's order. A thread you never went to isn't here
    /// (it's under its session), however much its agent has to report.
    private func recent(target: Rex.Pane?, visits: [String]) -> [Rex.AgentPane] {
        let visited = RexSessions.visited(panes, visits: visits).map(\.pane.key)
        if recentOrder == nil, listedThisVisit { recentOrder = visited; recentTop = target?.key }
        var order = recentOrder ?? visited
        // One you went to since (or that turned up since) goes after the ones already shown, and stays there.
        let known = Set(order)
        order += visited.filter { !known.contains($0) }
        if recentOrder != nil { recentOrder = order }
        // On top: the thread Rex showed as ⌘J opened. ⇥ moving Rex on (its ✓ goes with it) doesn't
        // move the rows, so ⇥ ⇥ ⇥ goes down the list as ⌘⇥ goes through apps.
        if let t = recentOrder != nil ? recentTop : target?.key { order.removeAll { $0 == t }; order.insert(t, at: 0) }
        let byKey = Dictionary(panes.map { ($0.pane.key, $0) }, uniquingKeysWith: { a, _ in a })
        return Array(order.compactMap { byKey[$0] }.prefix(RexSessions.recentCount))
    }

    /// The agents you went to, the latest visit first: `visits` has the
    /// threads (`Rex.Pane.key`) in that order. What an agent did since
    /// (finished, asked something) doesn't move it: a worker you never look
    /// at reports all day.
    static func visited(_ panes: [Rex.AgentPane], visits: [String]) -> [Rex.AgentPane] {
        let byKey = Dictionary(panes.map { ($0.pane.key, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<String>()
        return visits.compactMap { seen.insert($0).inserted ? byKey[$0] : nil }
    }

    /// The row's symbol, its status words, and whether it wants you. With
    /// `now`, "done" says how long ago (the footer leaves that out).
    static func status(_ a: Rex.AgentPane, now: Date?) -> (String, String, Bool) {
        let ago = now.flatMap { n in a.updated.map { " " + Snippet.when($0, now: n) } } ?? ""
        switch a.state {
        case "working": return ("ellipsis.circle", "working", false)
        case "done": return ("checkmark.circle", "done" + ago, true)
        case "blocked":
            switch a.blockedKind {
            case "permission": return ("hand.raised", "asks permission", true)
            case "question": return ("questionmark.bubble", "has a question", true)
            case "auth": return ("key", "needs login", true)
            default: return ("hand.raised", "needs you", true)
            }
        case "error": return ("exclamationmark.triangle", "error", true)
        case "unknown": return ("terminal", "no status yet", false)
        default: return ("terminal", "ready", false)
        }
    }
}
