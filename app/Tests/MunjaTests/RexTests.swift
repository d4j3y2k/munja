import XCTest
import Darwin
@testable import Munja

/// A stand-in Rex server on a unix socket of its own: the WebSocket upgrade,
/// hello and welcome, then whatever the test's `answer` says to each request.
/// Nothing here talks to a real Rex.
final class FakeRex {
    /// What a request gets back.
    enum Reply {
        case result(Any)
        case error(String)
        /// Nothing: the answer never comes.
        case silence
        /// Bytes as they are (a frame the test made up).
        case raw([UInt8])
    }

    let path: String
    private let listener: Int32
    private let lock = NSLock()
    private var asked: [(method: String, payload: [String: Any])] = []
    private var clients: [Int32] = []
    private var accepted = 0
    private var open = true
    /// Called on a connection's own thread.
    var answer: (_ method: String, _ payload: [String: Any]) -> Reply = { _, _ in .result([String: Any]()) }

    init() throws {
        path = NSTemporaryDirectory() + "fr-\(getpid())-\(UInt32.random(in: 0...999_999)).sock"
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw NSError(domain: "FakeRex", code: 1) }
        withUnsafeMutableBytes(of: &addr.sun_path) { p in
            p.copyBytes(from: bytes)
            p[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(listener, 8) == 0 else { throw NSError(domain: "FakeRex", code: 2) }
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(listener, nil, nil)
                lock.lock()
                let go = open && c >= 0
                if go {
                    clients.append(c)
                    accepted += 1
                }
                lock.unlock()
                guard go else { break }
                var one: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread { self.serve(c) }
            }
            ended.signal()
        }
    }

    private let ended = DispatchSemaphore(value: 0)

    /// Stops for good, and only returns once nothing is accepted any more: a
    /// thread still waiting in accept would otherwise take the next test's
    /// connections (the next listener gets the same descriptor number).
    func stop() {
        lock.lock()
        open = false
        let all = clients
        clients = []
        lock.unlock()
        for c in all { shutdown(c, SHUT_RDWR) }
        // One last connection, to end the wait in accept.
        let wake = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { p in
            p.copyBytes(from: bytes)
            p[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(wake, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        _ = ended.wait(timeout: .now() + 2)
        close(wake)
        close(listener)
        unlink(path)
    }

    /// Every request so far, in the order asked.
    var requests: [(method: String, payload: [String: Any])] {
        lock.lock(); defer { lock.unlock() }
        return asked
    }

    /// What was typed into terminals (`write`'s data), in order.
    var written: [String] {
        requests.filter { $0.method.hasSuffix(".write") }.compactMap { ($0.payload["args"] as? [String: Any])?["data"] as? String }
    }

    var connections: Int {
        lock.lock(); defer { lock.unlock() }
        return accepted
    }

    /// An event, to every client connected now.
    func push(_ event: [String: Any]) {
        let frame = FakeRex.frame(try! JSONSerialization.data(withJSONObject: ["type": "event", "payload": event]))
        lock.lock()
        let all = clients
        lock.unlock()
        for c in all { FakeRex.send(c, frame) }
    }

    static func frame(_ data: Data, opcode: UInt8 = 1, final: Bool = true) -> [UInt8] {
        var h: [UInt8] = [(final ? 0x80 : 0) | opcode]
        let n = data.count
        if n < 126 { h.append(UInt8(n)) }
        else if n < 65536 { h += [126, UInt8(n >> 8), UInt8(n & 0xff)] }
        else { h.append(127); for i in (0..<8).reversed() { h.append(UInt8((n >> (i * 8)) & 0xff)) } }
        return h + Array(data)
    }

    static func send(_ c: Int32, _ bytes: [UInt8]) {
        var off = 0
        while off < bytes.count {
            let w = bytes[off...].withUnsafeBytes { Darwin.send(c, $0.baseAddress, $0.count, 0) }
            guard w > 0 else { return }
            off += w
        }
    }

    private func serve(_ c: Int32) {
        var buf: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 65536)
        func fill() -> Bool {
            let r = read(c, &chunk, chunk.count)
            guard r > 0 else { return false }
            buf += chunk[0..<r]
            return true
        }
        func take(_ n: Int) -> [UInt8]? {
            while buf.count < n { if !fill() { return nil } }
            let out = Array(buf[0..<n])
            buf.removeFirst(n)
            return out
        }
        // The upgrade request.
        let end = Array("\r\n\r\n".utf8)
        while true {
            if let at = buf.indices.dropLast(3).first(where: { Array(buf[$0..<$0 + 4]) == end }) { buf.removeFirst(at + 4); break }
            if !fill() { return }
        }
        FakeRex.send(c, Array("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n".utf8))
        while true {
            guard let h = take(2) else { return }
            var n = Int(h[1] & 0x7f)
            if n == 126 { guard let x = take(2) else { return }; n = x.reduce(0) { $0 << 8 | Int($1) } }
            else if n == 127 { guard let x = take(8) else { return }; n = x.reduce(0) { $0 << 8 | Int($1) } }
            guard let mask = take(4), var p = take(n) else { return }
            for i in p.indices { p[i] ^= mask[i & 3] }
            if h[0] & 0x0f == 8 { return }    // (left open: stop() shuts it down)
            guard h[0] & 0x0f == 1, let m = try? JSONSerialization.jsonObject(with: Data(p)) as? [String: Any] else { continue }
            if m["type"] as? String == "hello" {
                FakeRex.send(c, FakeRex.frame(try! JSONSerialization.data(withJSONObject: ["type": "welcome"])))
                continue
            }
            guard m["type"] as? String == "request", let id = m["id"] as? String, let method = m["method"] as? String else { continue }
            let payload = m["payload"] as? [String: Any] ?? [:]
            lock.lock()
            asked.append((method, payload))
            lock.unlock()
            switch answer(method, payload) {
            case .result(let r):
                FakeRex.send(c, FakeRex.frame(try! JSONSerialization.data(withJSONObject: ["type": "response", "id": id, "payload": r])))
            case .error(let code):
                FakeRex.send(c, FakeRex.frame(try! JSONSerialization.data(withJSONObject: [
                    "type": "response", "id": id, "error": ["code": code, "message": code]])))
            case .silence: break
            case .raw(let bytes): FakeRex.send(c, bytes)
            }
        }
    }
}

/// On until turned off, from any thread.
private final class Switch: @unchecked Sendable {
    private let lock = NSLock()
    private var on = true
    var isOn: Bool { lock.lock(); defer { lock.unlock() }; return on }
    func turnOff() { lock.lock(); on = false; lock.unlock() }
}

/// The fixes to ⌘J's sends and to the connection under them, against a
/// stand-in server. Every name and ID here is invented.
final class RexTests: XCTestCase {
    private var rex: FakeRex!

    override func setUpWithError() throws {
        rex = try FakeRex()
        // Rex.send and RexLive connect to "this Mac's server": here, the stand-in.
        setenv("REX_SERVER", "unix://" + rex.path, 1)
    }

    override func tearDown() {
        unsetenv("REX_SERVER")
        rex.stop()
        RexConnection.maxRead = 64 << 20
    }

    private let pane = Rex.Pane(session: "s1", block: "b1", label: "Audit", sessionLabel: "work")
    private let pasteOn: [String: Any] = ["modes": [["number": 2004, "set": true]]]
    private let codex: [String: Any] = ["pid": 41, "name": "codex", "argv0": "codex"]
    private let shell: [String: Any] = ["pid": 77, "name": "zsh", "argv0": "-zsh"]

    /// A pane as the stand-in describes it: its status records and what runs in front.
    private func serve(records: FakeRex.Reply, process: FakeRex.Reply, write: @escaping (String) -> FakeRex.Reply = { _ in .result([String: Any]()) }) {
        rex.answer = { [pasteOn] method, payload in
            switch method {
            case "session.attach_all": return .result(["sessions": [["session_id": "s1", "label": "work"]]])
            case "com.superlogical.terminal.modes": return .result(pasteOn)
            case "com.superlogical.terminal.program_status": return records
            case "com.superlogical.terminal.process": return process
            case "com.superlogical.terminal.write": return write((payload["args"] as? [String: Any])?["data"] as? String ?? "")
            default: return .result([String: Any]())
            }
        }
    }

    private func records(_ r: [String: Any]...) -> FakeRex.Reply { .result(["records": r]) }
    private func running(_ fg: [String: Any]) -> FakeRex.Reply { .result(["foreground": fg]) }

    private func deliver(submit: Bool, agentOnly: Bool) throws -> String? {
        let c = try RexConnection(path: rex.path, timeout: 1)
        defer { c.close() }
        return try Rex.deliver(c, "hello", to: pane, sessionLabel: "work", submit: submit, agentOnly: agentOnly)
    }

    private func failure(_ work: () throws -> Void) -> String? {
        do { try work(); return nil } catch { return (error as? RexConnection.Failure)?.message ?? "\(error)" }
    }

    // MARK: The connection (7, 8)

    func testACallIsAnswered() throws {
        rex.answer = { method, _ in .result(["method": method]) }
        let c = try RexConnection(path: rex.path, timeout: 1)
        defer { c.close() }
        XCTAssertEqual((try c.call("server.status") as? [String: Any])?["method"] as? String, "server.status")
    }

    func testACallRunsOutOfTimeThoughEventsKeepComing() throws {
        // The answer never comes, and an event arrives every 50 ms: each read succeeds in time.
        rex.answer = { _, _ in .silence }
        let c = try RexConnection(path: rex.path, timeout: 0.6)
        defer { c.close() }
        let flooding = Switch()
        Thread.detachNewThread { [rex] in
            while flooding.isOn {
                rex?.push(["type": "client_changed"])
                usleep(50_000)
            }
        }
        defer { flooding.turnOff() }
        let t0 = Date()
        let why = failure { try c.call("server.status") }
        let took = Date().timeIntervalSince(t0)
        XCTAssertEqual(why, "Rex didn't answer in time")
        XCTAssertGreaterThan(took, 0.5)
        XCTAssertLessThan(took, 1.5, "the limit is on the whole call, not on each read")
        XCTAssertTrue(c.broken)
    }

    func testSeveralCallsRunOutOfTimeTogether() throws {
        rex.answer = { method, _ in method == "b" ? .silence : .result([String: Any]()) }
        let c = try RexConnection(path: rex.path, timeout: 0.5)
        defer { c.close() }
        let t0 = Date()
        XCTAssertNotNil(failure { _ = try c.calls([("a", nil), ("b", nil)]) })
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.5)
    }

    func testAFrameLengthWithTheTopBitSetIsRefusedNotRead() throws {
        // 127: a 64-bit length follows. This one is 2^63, which as an Int is negative.
        rex.answer = { _, _ in .raw([0x81, 127, 0x80, 0, 0, 0, 0, 0, 0, 0]) }
        let c = try RexConnection(path: rex.path, timeout: 1)
        defer { c.close() }
        XCTAssertEqual(failure { try c.call("server.status") }, "Rex sent a message too large to read")
        XCTAssertTrue(c.broken, "a protocol error: the connection isn't read from again")
    }

    func testAFrameLongerThanAnyMessageIsRefused() throws {
        rex.answer = { _, _ in .raw([0x81, 127, 0, 0, 0, 0, 0x10, 0, 0, 0]) }    // 256 MB
        let c = try RexConnection(path: rex.path, timeout: 1)
        defer { c.close() }
        XCTAssertEqual(failure { try c.call("server.status") }, "Rex sent a message too large to read")
        XCTAssertTrue(c.broken)
    }

    func testFragmentsDontAddUpWithoutEnd() throws {
        RexConnection.maxRead = 4096
        // A message in fragments that never ends: 1 KB at a time.
        let piece = FakeRex.frame(Data(repeating: 0x20, count: 1024), opcode: 0, final: false)
        rex.answer = { _, _ in .raw(FakeRex.frame(Data(repeating: 0x20, count: 1024), opcode: 1, final: false) + (0..<8).flatMap { _ in piece }) }
        let c = try RexConnection(path: rex.path, timeout: 1)
        defer { c.close() }
        XCTAssertEqual(failure { try c.call("server.status") }, "Rex sent a message too large to read")
        XCTAssertTrue(c.broken)
    }

    func testAMessageInFragmentsStillArrives() throws {
        let whole = try JSONSerialization.data(withJSONObject: ["type": "response", "id": "1", "payload": ["ok": true]])
        let cut = whole.count / 2
        rex.answer = { _, _ in
            .raw(FakeRex.frame(whole.prefix(cut), opcode: 1, final: false) + FakeRex.frame(whole.suffix(from: cut), opcode: 0, final: true))
        }
        let c = try RexConnection(path: rex.path, timeout: 1)
        defer { c.close() }
        XCTAssertEqual((try c.call("server.status") as? [String: Any])?["ok"] as? Bool, true)
    }

    // MARK: The checks before a send (3, 4)

    func testNoWordOnWhatItIsDoingRefusesTheSend() throws {
        serve(records: .error("internal"), process: running(codex))
        XCTAssertEqual(failure { _ = try deliver(submit: true, agentOnly: false) }, "Rex didn't say what it's doing")
        XCTAssertEqual(rex.written, [], "nothing was typed")
    }

    func testNoWordOnWhatRunsThereLeavesReturnUnpressed() throws {
        serve(records: records(["state": "idle", "app": "codex"]), process: .error("internal"))
        let why = try deliver(submit: true, agentOnly: false)
        XCTAssertEqual(why, "Rex didn't say what's running there, so press Return there")
        XCTAssertEqual(rex.written, [Rex.pasteText("hello")], "the paste, and no Return")
    }

    func testAChildRecordThatIsAskingRefusesTheSend() throws {
        // The agent is idle at its prompt; something it started waits for permission.
        serve(records: records(["state": "idle", "app": "claude-code"], ["id": "worker", "state": "blocked", "kind": "permission"]),
              process: running(codex))
        XCTAssertEqual(failure { _ = try deliver(submit: false, agentOnly: false) }, "it's asking your permission: answer it in Rex first")
        XCTAssertEqual(rex.written, [])
    }

    func testAnIdleAgentTakesThePasteAndReturn() throws {
        serve(records: records(["state": "idle", "app": "codex", "owner": ["pid": 41, "name": "codex"]]), process: running(codex))
        XCTAssertNil(try deliver(submit: true, agentOnly: true))
        XCTAssertEqual(rex.written, [Rex.pasteText("hello"), "\r"])
    }

    func testFromTheSwitcherNothingGoesIntoAShellItsAgentLeft() throws {
        // "done" outlived the agent (pid 41) that reported it: a shell (pid 77) is in front now.
        serve(records: records(["state": "done", "app": "codex", "owner": ["pid": 41, "name": "codex"]]), process: running(shell))
        XCTAssertEqual(failure { _ = try deliver(submit: true, agentOnly: true) }, "its agent isn't running there any more")
        XCTAssertEqual(rex.written, [])
    }

    func testFromTheSwitcherNoWordOnWhatRunsThereRefusesTheSend() throws {
        serve(records: records(["state": "done", "app": "codex"]), process: .error("internal"))
        XCTAssertEqual(failure { _ = try deliver(submit: false, agentOnly: true) }, "Rex didn't say what's running there")
        XCTAssertEqual(rex.written, [])
    }

    func testTheThreadRexShowsMayBeAShell() throws {
        // Plain ⌘↵ into the pane you are looking at: a shell takes the draft, and Return.
        serve(records: records(), process: running(shell))
        XCTAssertNil(try deliver(submit: true, agentOnly: false))
        XCTAssertEqual(rex.written, [Rex.pasteText("hello"), "\r"])
    }

    func testAnAgentIsTheOneThatReportedOrOneKnownByName() {
        let node: [String: Any] = ["pid": 9, "name": "node", "argv0": "node"]
        XCTAssertTrue(Rex.agentIsRunning(root: nil, foreground: codex), "known by name, before its first report")
        XCTAssertTrue(Rex.agentIsRunning(root: ["owner": ["pid": 9, "name": "node"]], foreground: node), "an agent run under node, by its report")
        XCTAssertFalse(Rex.agentIsRunning(root: ["owner": ["pid": 8, "name": "node"]], foreground: node), "another process")
        XCTAssertFalse(Rex.agentIsRunning(root: ["owner": ["pid": 9, "name": "claude"]], foreground: node), "the pid was reused")
        XCTAssertFalse(Rex.agentIsRunning(root: ["state": "done"], foreground: shell))
        XCTAssertFalse(Rex.agentIsRunning(root: nil, foreground: nil))
    }

    // MARK: A send whose answer is late (1)

    private func send(submit: Bool, agentOnly: Bool = true) -> Rex.Sent {
        let done = expectation(description: "sent")
        var out = Rex.Sent.failed("")
        Rex.send("hello", to: pane, submit: submit, agentOnly: agentOnly) { out = $0; done.fulfill() }
        wait(for: [done], timeout: 10)
        return out
    }

    func testASendThatWentInButWasntAnsweredIsUnsureNotFailed() throws {
        serve(records: records(["state": "idle", "app": "codex"]), process: running(codex), write: { _ in .silence })
        guard case .unsure(let why) = send(submit: false) else { return XCTFail("not unsure") }
        XCTAssertEqual(why, "Rex didn't say it arrived: look there before sending it again")
        XCTAssertEqual(rex.written, [Rex.pasteText("hello")], "it did go in")
    }

    func testAReturnThatWasntAnsweredIsUnsureToo() throws {
        serve(records: records(["state": "idle", "app": "codex"]), process: running(codex), write: { $0 == "\r" ? .silence : .result([String: Any]()) })
        guard case .unsure = send(submit: true) else { return XCTFail("not unsure") }
        XCTAssertEqual(rex.written, [Rex.pasteText("hello"), "\r"])
    }

    func testASendRefusedBeforeThePasteIsFailed() throws {
        serve(records: records(["state": "blocked", "kind": "question"]), process: running(codex))
        guard case .failed(let why) = send(submit: false) else { return XCTFail("not failed") }
        XCTAssertEqual(why, "it's asking you a question: answer it in Rex first")
    }

    func testSendingToSeveralSaysWhichMayHaveIt() throws {
        // Two threads: the first one's paste is never answered, the second one's agent has quit.
        let other = Rex.Pane(session: "s1", block: "b2", label: "Build", sessionLabel: "work")
        rex.answer = { [pasteOn, codex, shell] method, payload in
            let first = payload["block_id"] as? String == "b1"
            switch method {
            case "session.attach_all": return .result(["sessions": [["session_id": "s1", "label": "work"]]])
            case "com.superlogical.terminal.modes": return .result(pasteOn)
            case "com.superlogical.terminal.program_status": return .result(["records": [["state": "done", "app": "codex"]]])
            case "com.superlogical.terminal.process": return .result(["foreground": first ? codex : shell])
            case "com.superlogical.terminal.write": return .silence
            default: return .result([String: Any]())
            }
        }
        let done = expectation(description: "sent")
        var all: [Rex.Delivery] = []
        Rex.sendAll("hello", to: [pane, other], submit: false) { all = $0; done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(all.map(\.pane.label), ["Audit", "Build"])
        XCTAssertNotNil(all[0].unsure)
        XCTAssertFalse(all[0].arrived)
        XCTAssertNil(all[1].unsure)
        XCTAssertEqual(all[1].whyNot, "its agent isn't running there any more")
        XCTAssertEqual(MunjaController.multiSendMessage(all, submit: false),
                       "Sent to 0 of 2 · Audit may have it: Rex didn't say it arrived: look there before sending it again"
                        + " · Build’s agent isn't running there any more")
    }

    func testMessagesAfterSendingToSeveral() {
        func d(_ label: String, _ sent: Rex.Sent) -> Rex.Delivery {
            Rex.Delivery(pane: Rex.Pane(session: "s", block: label, label: label, sessionLabel: "work"), sent: sent, ms: 1)
        }
        let late = "Rex didn't say it arrived: look there before sending it again"
        let ok = Rex.Sent.pasted(submitted: false, notSubmitted: nil)
        XCTAssertEqual(MunjaController.multiSendMessage([d("A", .unsure(late))], submit: false), "“A” may have it: " + late)
        XCTAssertEqual(MunjaController.multiSendMessage([d("A", ok), d("B", .unsure(late))], submit: false),
                       "Sent to 1 of 2 · B may have it: " + late)
        XCTAssertEqual(MunjaController.multiSendMessage([d("A", .failed("its pane is closed")), d("B", .failed("its pane is closed"))], submit: false),
                       "Couldn't send to any of the 2 · A’s pane is closed · B’s pane is closed · Your text is still here")
        XCTAssertEqual(MunjaController.multiSendMessage([d("A", ok), d("B", ok)], submit: false), "Sent to 2: A, B · ⌘Z brings it back")
    }

    // MARK: ⌘J's typed list (2)

    func testEqualMatchesKeepTheSidebarOrderWhateverTheirNews() {
        func agent(_ block: String, updated: Double) -> Rex.AgentPane {
            Rex.AgentPane(pane: Rex.Pane(session: "s", block: block, label: "worker", sessionLabel: "work"), window: 1, app: "codex",
                          state: "idle", blockedKind: nil, updated: Date(timeIntervalSinceReferenceDate: updated), project: "munja")
        }
        let words = [Fuzzy.key("worker")]
        let before = RexSessions.matches([agent("b1", updated: 10), agent("b2", updated: 20), agent("b3", updated: 30)], words)
        // The first one reports: it has the latest news now.
        let after = RexSessions.matches([agent("b1", updated: 99), agent("b2", updated: 20), agent("b3", updated: 30)], words)
        XCTAssertEqual(before.map(\.pane.block), ["b1", "b2", "b3"])
        XCTAssertEqual(after.map(\.pane.block), ["b1", "b2", "b3"])
    }

    // MARK: ⌘J's Recent: the threads you went to

    private func agent(_ block: String, _ label: String = "worker", host: Rex.Host? = nil, state: String = "idle",
                       updated: Double = 0, aka: String = "") -> Rex.AgentPane {
        Rex.AgentPane(pane: Rex.Pane(session: "s", block: block, label: label, sessionLabel: "work", host: host), window: 1, app: "codex",
                      state: state, blockedKind: state == "blocked" ? "question" : nil,
                      updated: Date(timeIntervalSinceReferenceDate: updated), project: "munja", aka: aka)
    }

    func testRecentIsTheThreadsVisitedTheLatestFirstWhateverTheirAgentsReport() {
        let imac = Rex.Host(id: "imac-id", name: "iMac")
        // b1 is asking a question and b2 has just finished: neither was ever gone to.
        let panes = [agent("b1", state: "blocked", updated: 999), agent("b2", state: "done", updated: 998), agent("b3"), agent("b4"),
                     agent("b5", host: imac)]
        let visits = [RexVisit(host: "imac-id", block: "b5", at: 30), RexVisit(host: nil, block: "b4", at: 20),
                      RexVisit(host: nil, block: "gone", at: 15), RexVisit(host: nil, block: "b3", at: 10)]
        XCTAssertEqual(RexSessions.visited(panes, visits: visits.map(\.key)).map(\.pane.block), ["b5", "b4", "b3"])
        // A thread on another Mac is its own: the same block ID here isn't it.
        XCTAssertEqual(RexSessions.visited(panes, visits: [RexVisit(host: nil, block: "b5", at: 1).key]).map(\.pane.block), [])
        XCTAssertEqual(RexSessions.visited(panes, visits: []).map(\.pane.block), [], "no visits: nothing in Recent")
    }

    func testAVisitGoesFirstOnceAndTheOldestAreLetGo() {
        var visits: [RexVisit] = []
        for i in 0..<60 { visits = RexVisit.adding(Rex.Pane(session: "s", block: "b\(i)", label: "", sessionLabel: ""), at: Double(i), to: visits) }
        XCTAssertEqual(visits.count, RexVisit.kept)
        XCTAssertEqual(visits.first?.block, "b59")
        visits = RexVisit.adding(Rex.Pane(session: "s", block: "b30", label: "", sessionLabel: ""), at: 100, to: visits)
        XCTAssertEqual(visits.count, RexVisit.kept)
        XCTAssertEqual(visits.prefix(2).map(\.block), ["b30", "b59"])
        XCTAssertEqual(visits.filter { $0.block == "b30" }.count, 1)
        // What older versions kept (picks and sends by block) reads as visits, the latest first.
        XCTAssertEqual(RexVisit.from(touched: ["a": 5, "b": 9, "c": 7]).map(\.block), ["b", "c", "a"])
    }

    func testGoingBackOftenWeighsMoreAndFades() {
        let p = Rex.Pane(session: "s", block: "b", label: "", sessionLabel: "")
        var visits = RexVisit.adding(p, at: 0, to: [])
        XCTAssertEqual(visits[0].weight ?? 0, 1, accuracy: 1e-9)
        // Back within a minute is the same visit.
        visits = RexVisit.adding(p, at: 30, to: visits)
        XCTAssertEqual(visits[0].weight ?? 0, 1, accuracy: 1e-3)
        // Back a day later: half of the first, plus this one.
        visits = RexVisit.adding(p, at: 30 + RexVisit.halfLife, to: visits)
        XCTAssertEqual(visits[0].weight ?? 0, 1.5, accuracy: 1e-3)
        XCTAssertEqual(visits[0].strength(at: 30 + 2 * RexVisit.halfLife), 0.75, accuracy: 1e-3)
        // Older files have no weight: one visit.
        XCTAssertEqual(RexVisit(host: nil, block: "b", at: 0).strength(at: 0), 1)
    }

    func testTypingLeansTowardTheThreadsYouGoTo() {
        // "work" starts b1's name (80); in b2's and b3's it only starts their session's (70).
        let panes = [agent("b1", "workbench"), agent("b2", "notes"), agent("b3", "notes")]
        let words = [Fuzzy.key("work")]
        XCTAssertEqual(RexSessions.matches(panes, words).map(\.pane.block), ["b1", "b2", "b3"])
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let t = now.timeIntervalSinceReferenceDate
        // b3, gone to five minutes ago, goes first, ahead of a slightly better match.
        let lately = [RexVisit(host: nil, block: "b3", at: t - 300)]
        XCTAssertEqual(RexSessions.matches(panes, words, lean: RexSessions.bias(lately, current: nil, now: now)).map(\.pane.block),
                       ["b3", "b1", "b2"])
        // Not when it's the thread Rex shows: typing is for finding another.
        XCTAssertEqual(RexSessions.matches(panes, words, lean: RexSessions.bias(lately, current: panes[2].pane, now: now))
                        .map(\.pane.block), ["b1", "b2", "b3"])
        // A week-old visit still puts it ahead of an equal match, not of a better one.
        let weekAgo = [RexVisit(host: nil, block: "b3", at: t - 7 * 86400)]
        XCTAssertEqual(RexSessions.matches(panes, words, lean: RexSessions.bias(weekAgo, current: nil, now: now)).map(\.pane.block),
                       ["b1", "b3", "b2"])
        // Two words: a match is their average, so the lean weighs the same.
        let two = [Fuzzy.key("work"), Fuzzy.key("codex")]
        XCTAssertEqual(RexSessions.matches(panes, two, lean: RexSessions.bias(lately, current: nil, now: now)).map(\.pane.block),
                       ["b3", "b1", "b2"])
    }

    // MARK: Names: the one Rex's sidebar shows

    func testATabYouRenamedIsCalledThat() {
        func name(title: String = "✳ Checkout page orchestrator", block: String = "shell", window: String, shared: Bool = false) -> String {
            Rex.paneName(title: title, app: "claude-code", block: block, window: window, project: "site", shared: shared)
        }
        XCTAssertEqual(name(window: "storefront orches"), "storefront orches")
        // A tab nobody named has the label Rex makes from its ID: the agent's title, as before.
        XCTAssertEqual(name(window: "Window 1a2b3c4d"), "Checkout page orchestrator")
        XCTAssertEqual(name(window: ""), "Checkout page orchestrator")
        XCTAssertEqual(name(title: "", block: "docs-review", window: "Window 1a2b3c4d"), "docs-review")
        XCTAssertEqual(name(title: "", window: "Window 1a2b3c4d"), "site")
        // "Window" and eight more letters that aren't an ID is a name someone typed.
        XCTAssertEqual(name(window: "Window cleaning"), "Window cleaning")
        // Several agents in the renamed tab: told apart.
        XCTAssertEqual(name(window: "storefront orches", shared: true), "storefront orches › Checkout page orchestrator")
        XCTAssertEqual(name(title: "", window: "storefront orches", shared: true), "storefront orches › site")
        XCTAssertEqual(Rex.paneName(title: "Fix the build | munja", app: "codex", block: "shell", window: "Window 1a2b3c4d", project: "munja"),
                       "Fix the build")
    }

    func testTypingFindsARenamedTabByItsAgentsTitleToo() {
        let f = Rex.Facts(root: ["state": "idle", "app": "claude-code"], foreground: ["cwd": "/tmp/site"], title: "✳ Checkout page orchestrator")
        let renamed = Rex.agentPane(f, session: "s", sessionLabel: "work", block: "b1", blockLabel: "shell", window: 1, windowLabel: "storefront orches")!
        let other = agent("b2", "Audit")
        XCTAssertEqual(renamed.pane.label, "storefront orches")
        XCTAssertEqual(RexSessions.matches([other, renamed], [Fuzzy.key("storefront")]).map(\.pane.block), ["b1"])
        XCTAssertEqual(RexSessions.matches([other, renamed], [Fuzzy.key("checkout")]).map(\.pane.block), ["b1"], "the old name still finds it")
        XCTAssertEqual(RexSessions.matches([other, renamed], [Fuzzy.key("audit")]).map(\.pane.block), ["b2"])
    }

    func testARenameInRexAndAMoveOfItsFocusReachTheListLive() throws {
        let lock = NSLock()
        var label = "Window 1a2b3c4d", focused = "b1", revision = 1
        rex.answer = { [pasteOn] method, payload in
            let block = payload["block_id"] as? String ?? ""
            switch method {
            case "session.attach_all": return .result(["sessions": [["session_id": "s1", "label": "work"]]])
            case "session.view":
                lock.lock(); defer { lock.unlock() }
                func tab(_ id: String, _ label: String, _ block: String) -> [String: Any] {
                    ["window_id": id, "label": label, "focused_block_id": block,
                     "layers": [["blocks": [["creator_name": "com.superlogical.terminal", "block_id": block, "label": "shell"]]]]]
                }
                return .result(["revision": revision, "label": "work", "active_window_id": focused == "b1" ? "w1" : "w2",
                                "windows": [tab("w1", label, "b1"), tab("w2", "Window 0badc0de", "b2")]])
            case "com.superlogical.terminal.program_status": return .result(["records": [["state": "idle", "app": "claude-code"]]])
            case "com.superlogical.terminal.process": return .result(["foreground": ["pid": 41, "name": "claude", "cwd": "/tmp/site"]])
            case "com.superlogical.terminal.title": return .result(["title": block == "b1" ? "✳ Checkout page orchestrator" : "✳ Audit"])
            case "com.superlogical.terminal.modes": return .result(pasteOn)
            default: return .result([String: Any]())
            }
        }
        let live = RexLive()
        var seen: [RexLive.Snapshot] = []
        var waiting: XCTestExpectation? = expectation(description: "the first list")
        live.onChange = { s in
            seen.append(s)
            waiting?.fulfill()
            waiting = nil
        }
        live.setVisible(true)
        live.start()
        defer { live.stop() }
        waitForExpectations(timeout: 10)
        XCTAssertEqual(seen.last?.panes.map(\.pane.label), ["Checkout page orchestrator", "Audit"])
        XCTAssertEqual(seen.last?.focus, ["s1": "b1"])

        func changed(_ what: String, _ change: () -> Void) {
            waiting = expectation(description: what)
            lock.lock()
            change()
            revision += 1
            let r = revision
            lock.unlock()
            rex.push(["type": "session_event", "payload": ["session_id": "s1", "event": ["type": "session_view_changed", "payload": ["revision": r]]]])
            waitForExpectations(timeout: 10)
        }
        // You rename the tab in Rex: the row has that name, and typing its old one still finds it.
        changed("renamed") { label = "storefront orches" }
        XCTAssertEqual(seen.last?.panes.map(\.pane.label), ["storefront orches", "Audit"])
        XCTAssertEqual(seen.last?.panes.first?.aka, "Checkout page orchestrator")
        // You go to the other tab: the session's focused pane is the other one, with nothing else changed.
        changed("another tab") { focused = "b2" }
        XCTAssertEqual(seen.last?.focus, ["s1": "b2"])
        XCTAssertEqual(seen.last?.panes.map(\.pane.label), ["storefront orches", "Audit"])
    }

    // MARK: ⌘J from anywhere

    func testTheSystemWideKeyIsASettingThatCanBeAnotherKeyOrNone() {
        let d = UserDefaults(suiteName: "munja-tests-\(getpid())")!
        defer { d.removePersistentDomain(forName: "munja-tests-\(getpid())") }
        XCTAssertEqual(HotkeySpec.loadSessions(d)?.display, "⌘J")
        d.set("ctrl+opt+j", forKey: "SessionsHotkey")
        XCTAssertEqual(HotkeySpec.loadSessions(d)?.display, "⌃⌥J")
        for off in ["off", "none", "OFF", ""] {
            d.set(off, forKey: "SessionsHotkey")
            XCTAssertNil(HotkeySpec.loadSessions(d), off)
        }
        d.set("not a key", forKey: "SessionsHotkey")
        XCTAssertEqual(HotkeySpec.loadSessions(d)?.display, "⌘J")
    }

    // MARK: A dropped event (6)

    func testADroppedEventReadsEverythingAgainWithoutLosingTheList() throws {
        rex.answer = { [pasteOn] method, _ in
            switch method {
            case "session.attach_all": return .result(["sessions": [["session_id": "s1", "label": "work"]]])
            case "session.view":
                return .result(["revision": 1, "label": "work", "windows": [[
                    "label": "", "layers": [["blocks": [["creator_name": "com.superlogical.terminal", "block_id": "b1", "label": ""]]]]]]])
            case "com.superlogical.terminal.program_status": return .result(["records": [["state": "idle", "app": "codex"]]])
            case "com.superlogical.terminal.process": return .result(["foreground": ["pid": 41, "name": "codex", "cwd": "/tmp/munja"]])
            case "com.superlogical.terminal.title": return .result(["title": "Audit"])
            case "com.superlogical.terminal.modes": return .result(pasteOn)
            default: return .result([String: Any]())
            }
        }
        let live = RexLive()
        var seen: [RexLive.Snapshot] = []
        let first = expectation(description: "the first list")
        let again = expectation(description: "read again")
        live.onChange = { s in
            seen.append(s)
            if seen.count == 1 { first.fulfill() }
            if seen.count == 2 { again.fulfill() }
        }
        live.setVisible(true)
        live.start()
        defer { live.stop() }
        wait(for: [first], timeout: 10)
        XCTAssertEqual(seen[0].panes.map(\.pane.label), ["Audit"])
        XCTAssertEqual(rex.connections, 1)

        let t0 = Date()
        rex.push(["type": "event_dropped", "payload": ["event_type": "block_event", "session_id": "s1", "size": 2_000_000]])
        wait(for: [again], timeout: 10)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.45, "at once: not after the wait a lost connection gets")
        XCTAssertEqual(rex.connections, 2, "connected again")
        XCTAssertEqual(seen.count, 2, "nothing between the two lists: no empty one, no error")
        XCTAssertNil(seen[1].error)
        XCTAssertTrue(seen[1].live)
        XCTAssertEqual(seen[1].panes.map(\.pane.label), ["Audit"])
    }
}
