import Foundation
import Network

/// One connection to a Rex server's control API: `rex.control.v1`, JSON
/// messages over a WebSocket (the server documents it at GET /llms.txt). To
/// the server on this Mac it's the server's unix socket; to another Mac's
/// it's TLS to that server's https endpoint (RexWire), where being on your
/// tailnet is the whole identity. Blocking either way, with a time limit on
/// every read and write, and the same limit on each call as a whole (however
/// many events arrive while its answer doesn't): use it off the main thread,
/// and close it when done. One thread at a time (`interrupt` and `nudge` are
/// for another thread).
final class RexConnection {
    struct Failure: LocalizedError {
        let message: String
        /// The API's error code (not_found, session_not_found, …), when it sent one.
        var code: String?
        /// The server itself didn't answer, or isn't connected: whatever else
        /// is asked of it now won't be answered either, and this is why.
        var noAnswer: String?
        /// A send's paste had gone out when this happened: it may have arrived.
        var mayHaveArrived = false
        init(_ m: String, code: String? = nil, noAnswer: String? = nil, mayHaveArrived: Bool = false) {
            message = m; self.code = code; self.noAnswer = noAnswer; self.mayHaveArrived = mayHaveArrived
        }
        var errorDescription: String? { message }
    }

    #if MUNJA_CONTROL
    /// Tests: another socket to connect to (one that isn't there stands in for Rex not running).
    static var testSocketPath: String?
    /// Tests: the answer to a call of this method (the end of its name, such
    /// as "write") is passed over as if it never came, so the call runs out of
    /// time though the server did what was asked.
    static var testDeafTo: String? {
        get { testLock.lock(); defer { testLock.unlock() }; return deafTo }
        set { testLock.lock(); deafTo = newValue; testLock.unlock() }
    }
    private static let testLock = NSLock()
    private static var deafTo: String?
    #endif

    static var socketPath: String {
        #if MUNJA_CONTROL
        if let p = testSocketPath { return p }
        #endif
        if let u = ProcessInfo.processInfo.environment["REX_SERVER"], u.hasPrefix("unix://"),
           let p = String(u.dropFirst("unix://".count)).removingPercentEncoding {
            return p
        }
        return FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Application Support/rex/server.sock"
    }

    private var fd: Int32 = -1
    /// Another Mac's server: the bytes go over this instead of `fd`.
    private var wire: RexWire?
    /// Who didn't answer, in what a failure says: "Rex", or "Rex on iMac".
    /// (Under a lock: `interrupt` reads it from another thread.)
    var who: String {
        get { whoLock.lock(); defer { whoLock.unlock() }; return whoNow }
        set { whoLock.lock(); whoNow = newValue; whoLock.unlock() }
    }
    private let whoLock = NSLock()
    private var whoNow = "Rex"
    /// The time limit, in seconds: on each read and write, and on each call as a whole.
    private let limit: Double
    /// While a call waits for its answer: when it runs out of time (systemUptime).
    private var deadline: Double?
    /// A read or write failed or ran out of time: the connection is no use any more.
    private(set) var broken = false
    private var buf: [UInt8] = []
    private var pos = 0
    private var nextID = 0
    /// Reused by every read.
    private var chunk = [UInt8](repeating: 0, count: 65536)
    /// A message's fragments so far.
    private var partial: [UInt8] = []
    /// Keep the events that arrive while a call waits for its response, for
    /// `events` to hand over. (Off: they're dropped, as a one-off call wants.)
    var keepsEvents = false
    private var held: [[String: Any]] = []
    /// Asked of each event before it's parsed, with its JSON text: true to
    /// pass over it unread. (Most of what a busy server sends is of no use to
    /// a listener, and parsing is most of the cost of listening.)
    var skipsEvent: ((UnsafeRawBufferPointer) -> Bool)?
    private static let eventHead = Array(#"{"type":"event""#.utf8)
    /// The largest message the server accepts (from its welcome).
    private(set) var maxMessage = 1 << 20

    init(path: String = RexConnection.socketPath, timeout: Double = 2) throws {
        limit = timeout
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure("couldn't open a socket") }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - timeout.rounded(.down)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(); throw Failure("Rex's socket path is too long") }
        withUnsafeMutableBytes(of: &addr.sun_path) { p in
            p.copyBytes(from: bytes)
            p[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard r == 0 else { close(); throw Failure("Rex isn't running") }
        do { try handshake(host: "localhost") } catch { close(); throw error }
    }

    /// To another Mac's server, at its https endpoint (http: no TLS). Fails
    /// within `timeout` if that Mac doesn't answer (asleep, or off the tailnet).
    init(endpoint: URL, who: String, timeout: Double = 3) throws {
        limit = timeout
        whoNow = who
        guard let host = endpoint.host, endpoint.scheme == "https" || endpoint.scheme == "http" else {
            throw Failure("\(endpoint.absoluteString) isn't an address Munja can reach")
        }
        let tls = endpoint.scheme == "https"
        wire = try RexWire(host: host, port: UInt16(endpoint.port ?? (tls ? 443 : 80)), tls: tls, timeout: timeout, who: who)
        do { try handshake(host: host) } catch { close(); throw error }
    }

    /// Upgrade to a WebSocket (no Origin header: the server refuses a foreign
    /// one), then hello and welcome.
    private func handshake(host: String) throws {
        let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        try write(Array(("GET /api/control HTTP/1.1\r\nHost: \(host)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: rex.control.v1\r\n\r\n").utf8))
        let end: [UInt8] = Array("\r\n\r\n".utf8)
        var headEnd: Int?
        while headEnd == nil {
            try fill()
            headEnd = buf.indices.dropLast(3).first { buf[$0] == end[0] && Array(buf[$0..<$0 + 4]) == end }
        }
        let head = String(decoding: buf[0..<headEnd!], as: UTF8.self)
        pos = headEnd! + 4
        guard head.hasPrefix("HTTP/1.1 101") else {
            throw Failure("\(who) refused the connection: \(head.components(separatedBy: "\r\n").first ?? "")")
        }
        // Text frames only, and the hello within 5 s of the upgrade.
        try sendJSON(["type": "hello", "api_revision": 18,
                      "client": ["kind": "other", "name": "munja", "version": "1"]])
        let w = try readMessage()
        guard w["type"] as? String == "welcome" else {
            throw Failure((w["error"] as? [String: Any])?["message"] as? String ?? "\(who) didn't welcome Munja")
        }
        if let m = (w["limits"] as? [String: Any])?["max_message_bytes"] as? Int { maxMessage = m }
    }

    deinit { close() }

    /// With a close frame: the server lets go of the client at once (one that
    /// just vanishes is kept for a minute).
    func close() {
        if let w = wire {
            wire = nil
            w.hangUp(sending: RexConnection.goodbye, why: "not connected to \(who)")
            return
        }
        guard fd >= 0 else { return }
        try? sendFrame([0x03, 0xE8], opcode: 8)    // 1000, normal closure
        Darwin.close(fd)
        fd = -1
    }

    /// Call a method; its result, or the API's error as a Failure.
    @discardableResult
    func call(_ method: String, _ payload: [String: Any]? = nil) throws -> Any? {
        nextID += 1
        let id = String(nextID)
        var m: [String: Any] = ["type": "request", "id": id, "method": method]
        if let payload { m["payload"] = payload }
        try sendJSON(m)
        // The answer is due within the limit, whatever else arrives meanwhile.
        deadline = ProcessInfo.processInfo.systemUptime + limit
        defer { deadline = nil }
        while true {
            let r = try readMessage()
            guard r["type"] as? String == "response", r["id"] as? String == id else {
                if keepsEvents, r["type"] as? String == "event" { held.append(r) }
                continue
            }
            #if MUNJA_CONTROL
            if let deaf = RexConnection.testDeafTo, method.hasSuffix(deaf) { continue }
            #endif
            if let e = r["error"] as? [String: Any] {
                throw Failure(e["message"] as? String ?? "\(method) failed", code: e["code"] as? String)
            }
            return r["payload"]
        }
    }

    /// Several calls in one go: all asked at once, then all answered (the
    /// server runs them side by side), so they cost one round trip, not one
    /// each. For calls that don't depend on each other. Each one's result,
    /// in the order asked; only a failed connection throws.
    func calls(_ requests: [(method: String, payload: [String: Any]?)]) throws -> [Result<Any?, Failure>] {
        var bytes: [UInt8] = []
        var slot: [String: Int] = [:]
        for (i, r) in requests.enumerated() {
            nextID += 1
            let id = String(nextID)
            slot[id] = i
            var m: [String: Any] = ["type": "request", "id": id, "method": r.method]
            if let p = r.payload { m["payload"] = p }
            let data = try JSONSerialization.data(withJSONObject: m)
            guard data.count <= maxMessage else { throw Failure("too long to send through Rex (\(data.count / 1024) KB)") }
            bytes += RexConnection.frame(Array(data), opcode: 1)
        }
        try write(bytes)
        deadline = ProcessInfo.processInfo.systemUptime + limit
        defer { deadline = nil }
        var out = [Result<Any?, Failure>](repeating: .success(nil), count: requests.count)
        var left = requests.count
        while left > 0 {
            let r = try readMessage()
            guard r["type"] as? String == "response", let id = r["id"] as? String, let i = slot.removeValue(forKey: id) else {
                if keepsEvents, r["type"] as? String == "event" { held.append(r) }
                continue
            }
            if let e = r["error"] as? [String: Any] {
                out[i] = .failure(Failure(e["message"] as? String ?? "\(requests[i].method) failed", code: e["code"] as? String))
            } else {
                out[i] = .success(r["payload"])
            }
            left -= 1
        }
        return out
    }

    /// A terminal pane's method, such as `program_status` or `write`.
    @discardableResult
    func terminal(_ method: String, session: String, block: String, args: [String: Any]? = nil) throws -> Any? {
        var p: [String: Any] = ["session_id": session, "block_id": block]
        if let args { p["args"] = args }
        return try call("com.superlogical.terminal." + method, p)
    }

    /// The events that have arrived, oldest first. If nothing has, waits up to
    /// `wait` seconds for something to, and returns what came with it: [] if
    /// nothing did, or only events passed over (`skipsEvent`). Throws once the
    /// connection is gone.
    func events(wait: Double) throws -> [[String: Any]] {
        var out = held
        held = []
        var waited = !out.isEmpty
        while true {
            // Nothing read ahead: read only what the socket has now, after one wait for it
            // (no wait if an event was read ahead, behind a call's response: it's news already).
            if buf.count == pos {
                guard try readable(within: waited || !out.isEmpty ? 0 : wait) else { return out }
                waited = true
            }
            if let m = try readFrame(), m["type"] as? String == "event" { out.append(m) }
        }
    }

    /// Cut the connection from another thread: the thread reading it gets an error.
    func interrupt() {
        if let w = wire { w.hangUp(sending: RexConnection.goodbye, why: "the connection to \(who) was cut") }
        else if fd >= 0 { shutdown(fd, SHUT_RDWR) }
    }

    /// A close frame: 1000, normal closure.
    private static var goodbye: [UInt8] { frame([0x03, 0xE8], opcode: 8) }

    /// From another thread: `events(wait:)` returns now, or as soon as it's
    /// next called. Only for another Mac's server (nothing asks it of this Mac's).
    func nudge() { wire?.nudge() }

    #if MUNJA_CONTROL
    /// Tests: the other Mac goes quiet, as one that fell asleep: nothing sent
    /// from now on arrives, and nothing comes back.
    func stall(_ on: Bool) { wire?.stalled = on }
    #endif

    private func readable(within seconds: Double) throws -> Bool {
        if let w = wire {
            do { return try w.readable(within: seconds) } catch { broken = true; throw error }
        }
        guard fd >= 0 else { throw Failure("not connected to Rex") }
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let r = poll(&p, 1, Int32(max(0, min(seconds, 3600)) * 1000))
        if r < 0, errno != EINTR { throw Failure("couldn't read from Rex") }
        return r > 0
    }

    // MARK: WebSocket frames

    private func sendJSON(_ obj: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: obj)
        guard data.count <= maxMessage else { throw Failure("too long to send through Rex (\(data.count / 1024) KB)") }
        try sendFrame(Array(data), opcode: 1)
    }

    private func sendFrame(_ payload: [UInt8], opcode: UInt8) throws {
        try write(RexConnection.frame(payload, opcode: opcode))
    }

    private static func frame(_ payload: [UInt8], opcode: UInt8) -> [UInt8] {
        var h: [UInt8] = [0x80 | opcode]
        let n = payload.count
        if n < 126 {
            h.append(0x80 | UInt8(n))
        } else if n < 65536 {
            h += [0x80 | 126, UInt8(n >> 8), UInt8(n & 0xff)]
        } else {
            h.append(0x80 | 127)
            for i in (0..<8).reversed() { h.append(UInt8((n >> (i * 8)) & 0xff)) }
        }
        let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
        h += mask
        var body = payload
        for i in body.indices { body[i] ^= mask[i & 3] }
        return h + body
    }

    /// The most a message from the server may be, whole or in fragments (a test lowers it).
    static var maxRead = 64 << 20

    private func readMessage() throws -> [String: Any] {
        while true { if let m = try readFrame() { return m } }
    }

    /// Read one frame: the message it completes, or nil (a ping, answered
    /// here, or a fragment with more to come).
    private func readFrame() throws -> [String: Any]? {
        let b = try take(2)
        var size = UInt64(b[1] & 0x7f)
        if size == 126 { size = try take(2).reduce(0) { $0 << 8 | UInt64($1) } }
        else if size == 127 { size = try take(8).reduce(0) { $0 << 8 | UInt64($1) } }
        // A length no message has (or one with the top bit set, which would read as
        // negative), in one frame or over a message's fragments: not something to
        // read on from. The connection is done; whoever keeps one connects again.
        guard size <= UInt64(RexConnection.maxRead), partial.count + Int(size) <= RexConnection.maxRead else {
            broken = true
            throw Failure("\(who) sent a message too large to read")
        }
        let n = Int(size)
        let mask = b[1] & 0x80 != 0 ? try take(4) : []
        var p = try take(n)
        if !mask.isEmpty { for i in p.indices { p[i] ^= mask[i & 3] } }
        switch b[0] & 0x0f {
        case 9: try sendFrame(p, opcode: 10); return nil    // ping: pong
        case 8: broken = true; throw Failure("\(who) closed the connection")
        case 0, 1, 2: break
        default: return nil
        }
        guard b[0] & 0x80 != 0 else { partial += p; return nil }    // more fragments to come
        if !partial.isEmpty { p = partial + p; partial = [] }
        if let skip = skipsEvent, p.starts(with: RexConnection.eventHead), p.withUnsafeBytes(skip) { return nil }
        guard let o = try JSONSerialization.jsonObject(with: Data(p)) as? [String: Any] else {
            throw Failure("Rex sent something that isn't a message")
        }
        return o
    }

    private func take(_ n: Int) throws -> [UInt8] {
        while buf.count - pos < n { try fill() }
        let r = Array(buf[pos..<pos + n])
        pos += n
        return r
    }

    private func fill() throws {
        if pos > 0, pos >= buf.count / 2 { buf.removeFirst(pos); pos = 0 }
        // A call's answer is late: its time is up, however much else has been arriving.
        var left: Double?
        if let d = deadline {
            left = d - ProcessInfo.processInfo.systemUptime
            if left! <= 0 { broken = true; throw Failure("\(who) didn't answer in time") }
        }
        if let w = wire {
            do { try w.read(into: &buf, within: left) } catch { broken = true; throw error }
            return
        }
        if let left {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, Int32((left * 1000).rounded(.up))) == 0 { broken = true; throw Failure("\(who) didn't answer in time") }
        }
        let r = read(fd, &chunk, chunk.count)
        if r > 0 { buf += chunk[0..<r]; return }
        broken = true
        throw Failure(r == 0 ? "Rex closed the connection" : (errno == EAGAIN ? "Rex didn't answer in time" : "couldn't read from Rex"))
    }

    private func write(_ bytes: [UInt8]) throws {
        if let w = wire {
            do { try w.write(bytes) } catch { broken = true; throw error }
            return
        }
        guard fd >= 0 else { throw Failure("not connected to Rex") }
        var off = 0
        while off < bytes.count {
            let w = bytes[off...].withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            guard w > 0 else {
                broken = true
                throw Failure(errno == EAGAIN ? "Rex didn't take the text in time" : "couldn't write to Rex")
            }
            off += w
        }
    }
}

/// The bytes of a connection to another Mac's Rex server: TLS over TCP
/// (Network.framework), made to block like a socket so RexConnection reads
/// its WebSocket frames from it exactly as from the unix socket.
///
/// It reads on demand: nothing is asked of the network until the thread
/// wants bytes, so a thread that naps (RexLive while Munja is hidden) isn't
/// woken for every packet a busy server sends.
final class RexWire {
    typealias Failure = RexConnection.Failure

    private let conn: NWConnection
    private let queue = DispatchQueue(label: "com.davidkim.munja.rex.wire", qos: .userInitiated)
    private let cond = NSCondition()
    private let timeout: Double
    private let who: String
    // Under `cond`.
    private var ready = false
    private var failure: String?
    /// The network's own word that the connection is gone (`failure` may be ours: hung up).
    private var lost = false
    private var hungUp = false
    private var inbox: [UInt8] = []
    private var receiving = false
    private var nudged = false
    #if MUNJA_CONTROL
    var stalled: Bool {
        get { cond.lock(); defer { cond.unlock() }; return stall }
        set { cond.lock(); stall = newValue; cond.unlock() }
    }
    private var stall = false
    #endif

    init(host: String, port: UInt16, tls: Bool, timeout: Double, who: String) throws {
        self.timeout = timeout
        self.who = who
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = max(1, Int(timeout.rounded(.up)))
        // A Mac that falls asleep says nothing: notice within about 35 s.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let params: NWParameters
        if tls {
            let o = NWProtocolTLS.Options()
            sec_protocol_options_add_tls_application_protocol(o.securityProtocolOptions, "http/1.1")
            params = NWParameters(tls: o, tcp: tcp)
        } else {
            params = NWParameters(tls: nil, tcp: tcp)
        }
        conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 443, using: params)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.cond.lock()
            switch state {
            case .ready: self.ready = true
            // Waiting: no route to it now (the tailnet is down, the name doesn't resolve). Not worth waiting for.
            case .failed(let e), .waiting(let e):
                self.lost = true
                self.failure = self.failure ?? "\(who) can't be reached (\(RexWire.words(e)))"
            case .cancelled:
                self.lost = true
                self.failure = self.failure ?? "not connected to \(who)"
            default: break
            }
            self.cond.broadcast()
            self.cond.unlock()
        }
        conn.start(queue: queue)
        let until = Date().addingTimeInterval(timeout)
        cond.lock()
        while !ready, failure == nil, cond.wait(until: until) {}
        let why = ready ? nil : failure ?? "\(who) didn't answer"
        cond.unlock()
        if let why {
            conn.cancel()
            throw Failure(why)
        }
    }

    private static func words(_ e: NWError) -> String {
        switch e {
        case .posix(let c): return String(cString: strerror(c.rawValue)).lowercased()
        case .dns: return "its name wasn't found"
        case .tls(let s): return "TLS error \(s)"
        default: return "\(e)"
        }
    }

    /// Ask the network for what has come, unless that's been asked already. Under `cond`.
    private func want() {
        guard !receiving, failure == nil else { return }
        receiving = true
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, complete, error in
            guard let self else { return }
            self.cond.lock()
            self.receiving = false
            #if MUNJA_CONTROL
            let deaf = self.stall
            #else
            let deaf = false
            #endif
            if !deaf {
                if let data, !data.isEmpty { self.inbox.append(contentsOf: data) }
                if let error {
                    self.lost = true
                    self.failure = self.failure ?? "the connection to \(self.who) was lost (\(RexWire.words(error)))"
                } else if complete {
                    self.lost = true
                    self.failure = self.failure ?? "\(self.who) closed the connection"
                }
            }
            self.cond.broadcast()
            self.cond.unlock()
        }
    }

    /// Whether there's something to read, waiting up to `seconds` for it. A
    /// nudge ends the wait (false). Throws once the connection is gone and
    /// everything it brought has been read.
    func readable(within seconds: Double) throws -> Bool {
        let until = Date().addingTimeInterval(max(0, min(seconds, 3600)))
        cond.lock()
        defer { cond.unlock() }
        while true {
            if !inbox.isEmpty { return true }
            if let f = failure { throw Failure(f) }
            if nudged { nudged = false; return false }
            want()
            if !cond.wait(until: until) { return !inbox.isEmpty }
        }
    }

    /// Append what has come to `buf`, waiting for it up to the time limit
    /// (or `within` seconds, if that's sooner).
    func read(into buf: inout [UInt8], within: Double? = nil) throws {
        let until = Date().addingTimeInterval(min(timeout, within ?? timeout))
        cond.lock()
        defer { cond.unlock() }
        while inbox.isEmpty {
            if let f = failure { throw Failure(f) }
            want()
            if !cond.wait(until: until), inbox.isEmpty { throw Failure(failure ?? "\(who) didn't answer in time") }
        }
        buf += inbox
        inbox.removeAll(keepingCapacity: true)
    }

    func write(_ bytes: [UInt8]) throws {
        cond.lock()
        if let f = failure { cond.unlock(); throw Failure(f) }
        #if MUNJA_CONTROL
        if stall { cond.unlock(); return }
        #endif
        cond.unlock()
        // Handed to the network, not waited for: a reply that doesn't come is what says it didn't arrive.
        conn.send(content: Data(bytes), completion: .contentProcessed { [weak self] error in
            guard let self, let error else { return }
            self.cond.lock()
            self.lost = true
            self.failure = self.failure ?? "the connection to \(self.who) was lost (\(RexWire.words(error)))"
            self.cond.broadcast()
            self.cond.unlock()
        })
    }

    func nudge() {
        cond.lock()
        nudged = true
        cond.broadcast()
        cond.unlock()
    }

    /// Hang up, from any thread: whoever is reading or waiting gets `why`
    /// as an error now. The server is told with a WebSocket close frame
    /// (`frame`) if it can still be told, so it lets go of the client at
    /// once instead of keeping it a minute; nothing here waits for that.
    func hangUp(sending frame: [UInt8], why: String) {
        cond.lock()
        failure = failure ?? why
        let first = !hungUp
        hungUp = true
        var tell = ready && !lost
        #if MUNJA_CONTROL
        if stall { tell = false }
        #endif
        cond.broadcast()
        cond.unlock()
        guard first else { return }
        let c = conn
        guard tell else { c.cancel(); return }
        c.send(content: Data(frame), completion: .contentProcessed { _ in c.cancel() })
        // If the frame can't go out (that Mac is gone), hang up anyway.
        queue.asyncAfter(deadline: .now() + 2) { c.cancel() }
    }
}
