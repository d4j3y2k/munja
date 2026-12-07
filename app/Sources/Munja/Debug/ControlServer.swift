#if MUNJA_CONTROL
import AppKit
import ApplicationServices
import QuartzCore

/// Debug-only control hook: a Unix socket (mode 0600) in Munja's data folder.
/// Lets the build scripts summon, type, send and read HUD numbers from the shell
/// without real keypresses. Compiled in only when run.sh passes -DMUNJA_CONTROL.
///
/// Protocol: one command line in, one response out, then the socket closes.
/// In text arguments, \n, \t and \\ are unescaped.
final class ControlServer {
    static let shared = ControlServer()
    private weak var controller: MunjaController?
    private var fd: Int32 = -1

    func start(controller: MunjaController, socketPath: String) {
        self.controller = controller
        unlink(socketPath)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.prefix(buf.count - 1).enumerated() { buf[i] = b }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { NSLog("Munja control: bind failed"); return }
        chmod(socketPath, 0o600)
        listen(fd, 8)
        let listenFD = fd
        let t = Thread { [weak self] in
            while true {
                let c = accept(listenFD, nil, nil)
                if c < 0 { continue }
                self?.serve(c)
            }
        }
        t.name = "munja.control"
        t.start()
        NSLog("Munja control socket at \(socketPath)")
    }

    private func serve(_ c: Int32) {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(c, &buf, buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
            if buf[..<n].contains(10) { break }
        }
        var line = String(decoding: data, as: UTF8.self)
        if line.hasSuffix("\n") { line.removeLast() }
        let reply = handle(line) + "\n"
        _ = reply.withCString { write(c, $0, strlen($0)) }
        close(c)
    }

    private func main<T>(_ f: @escaping () -> T) -> T {
        DispatchQueue.main.sync(execute: f)
    }

    static func unescape(_ s: Substring) -> String {
        var out = ""
        var it = s.makeIterator()
        while let ch = it.next() {
            if ch == "\\", let n = it.next() {
                switch n {
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "\\": out.append("\\")
                default: out.append("\\"); out.append(n)
                }
            } else { out.append(ch) }
        }
        return out
    }

    static func jsonString(_ s: String) -> String {
        let d = try! JSONSerialization.data(withJSONObject: [s], options: [.fragmentsAllowed])
        let arr = String(decoding: d, as: UTF8.self)
        return String(arr.dropFirst().dropLast())
    }

    private func handle(_ line: String) -> String {
        let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        let cmd = parts.first.map(String.init) ?? ""
        let arg = parts.count > 1 ? parts[1] : ""
        guard let ctl = controller else { return "error: no controller" }

        switch cmd {
        case "ping": return "pong"
        case "toggle": main { ctl.hotkeyPressed(at: CACurrentMediaTime()) }; return "ok"
        case "show": main { ctl.show(eventTime: CACurrentMediaTime()) }; return "ok"
        case "hide": main { ctl.hide(eventTime: CACurrentMediaTime()) }; return "ok"
        case "focus": main { ctl.focus(eventTime: CACurrentMediaTime()) }; return "ok"
        case "showpassive":
            // Visible but not key: lets tests type via posted events without
            // taking keyboard focus from whatever you are using.
            main { ctl.panel.orderFrontRegardless(); ctl.updateEscCatcher() }; return "ok"
        case "stats": return main { Metrics.shared.json() }
        case "reset": main { Metrics.shared.reset() }; return "ok"
        case "text": return main { ControlServer.jsonString(ctl.editor.text) }
        case "settext": main { ctl.replaceDraft(text: ControlServer.unescape(arg)) }; return "ok"
        case "appearance":
            return main {
                var bg = ""
                ctl.panel.effectiveAppearance.performAsCurrentDrawingAppearance {
                    bg = "\(ctl.panel.backgroundColor.usingColorSpace(.sRGB).map { String(format: "%.3f %.3f %.3f %.2f", $0.redComponent, $0.greenComponent, $0.blueComponent, $0.alphaComponent) } ?? "?")"
                }
                return "appearance=\(ctl.panel.effectiveAppearance.name.rawValue) windowBg=\(bg)"
            }
        case "select":
            let n = arg.split(separator: " ").compactMap { Int($0) }
            main { ctl.editor.select(NSRange(location: n.first ?? 0, length: n.count > 1 ? n[1] : 0)) }
            return "ok"
        case "state": return main { self.stateJSON(ctl) }
        case "flush": main { ctl.flushSync() }; return "ok"
        case "hud": main { if (arg == "on") != ctl.hud.isVisible { ctl.toggleHUD() } }; return "ok"
        case "frame":
            let n = arg.split(separator: " ").compactMap { Double($0) }
            guard n.count == 4 else { return "error: frame x y w h" }
            main { ctl.panel.setFrame(NSRect(x: n[0], y: n[1], width: n[2], height: n[3]), display: true) }
            return "ok"
        case "type":
            return typeText(ControlServer.unescape(arg), intervalMs: 45, ctl: ctl)
        case "typefast":
            return typeText(ControlServer.unescape(arg), intervalMs: 8, ctl: ctl)
        case "key":
            for k in arg.split(separator: " ") {
                guard let ev = main({ ControlServer.keyEvent(String(k), window: ctl.panel) }) else { return "error: unknown key \(k)" }
                // Key window: queue it like a real keypress. Otherwise (passive
                // tests) hand it to the panel directly, key equivalents first.
                main {
                    if ctl.panel.isKeyWindow { NSApp.postEvent(ev, atStart: false) }
                    else if !(ev.modifierFlags.contains(.command) && ctl.panel.performKeyEquivalent(with: ev)) { ctl.panel.sendEvent(ev) }
                }
                usleep(45_000)
            }
            return "ok"
        case "hidtype":
            return hidType(ControlServer.unescape(arg))
        case "hidkey":
            return hidKey(String(arg))
        case "resize-sim":
            return resizeSim(steps: Int(arg) ?? 120, ctl: ctl)
        case "scroll":
            let y = Double(arg) ?? 0
            main {
                if let sv = ctl.editor.view as? NSScrollView {
                    sv.contentView.scroll(to: NSPoint(x: 0, y: y))
                    sv.reflectScrolledClipView(sv.contentView)
                }
            }
            return "ok"
        case "log": return main { DebugLog.lines.joined(separator: "\n") }
        case "default":
            // default <key> <value|-> : set or clear a UserDefaults key in-process.
            let kv = arg.split(separator: " ", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { return "error: default key value" }
            main { if kv[1] == "-" { UserDefaults.standard.removeObject(forKey: kv[0]) } else { UserDefaults.standard.set(kv[1], forKey: kv[0]) } }
            return "ok"
        case "send": main { ctl.sendDraft(eventTime: CACurrentMediaTime()) }; return "ok"
        case "notesroot":
            // notesroot <path|->: use another Munja notes folder for this run (tests).
            main {
                NoteLibrary.rootOverride = arg == "-" ? nil : URL(fileURLWithPath: String(arg), isDirectory: true).standardizedFileURL
                NoteLibrary.projectsOverride = NoteLibrary.rootOverride.map { $0.deletingLastPathComponent().appendingPathComponent("Projects", isDirectory: true) }
                // Other sources: what ⌘P knew is no longer theirs to show.
                ctl.root.picker.index.clear()
            }
            return main { NoteLibrary.root.path }
        case "notesprojects":
            // notesprojects <path>: scan this folder for projects in test mode (read only).
            main { NoteLibrary.projectsOverride = URL(fileURLWithPath: String(arg), isDirectory: true) }
            return "ok"
        case "notecheck": main { ctl.checkNote() }; usleep(100_000); return "ok"
        case "savesheet": main { ctl.openSaveSheet() }; return main { self.sheetJSON(ctl) }
        case "sheet": usleep(30_000); return main { self.sheetJSON(ctl) }
        case "note":
            return main {
                "{\"path\":\(ControlServer.jsonString(ctl.noteURL?.path ?? "")),\"dirty\":\(ctl.noteDirty),\"label\":\(ControlServer.jsonString(ctl.root.footer.right.stringValue)),\"toast\":\(ControlServer.jsonString(ctl.root.footer.left.stringValue))}"
            }
        case "picker":
            // picker: open ⌘P (as the shortcut would) and report its state.
            main { if !ctl.root.picker.isOpen { ctl.openPicker() } }
            usleep(30_000)
            return main { self.pickJSON(ctl) }
        case "rexfence":
            // rexfence <text|->: ⌘J lists, and ⌘↵ sends to, only Rex sessions whose
            // label contains text (tests); - lifts it.
            main {
                Rex.testFence = arg == "-" ? nil : String(arg)
                // A test's visits are its own, and start from none; without the fence, your Rex is asked again.
                ctl.testRexVisits = []
                ctl.rexWhereChanged()
                if Rex.testFence == nil { ctl.askRexWhatItShows() }
            }
            return "ok"
        case "sessionskey":
            // sessionskey: what the system-wide ⌘J does (hidden: Munja comes up straight into
            // ⌘J; shown: ⌘J opens or closes), without taking the keyboard. Only with rexfence
            // on. Prints the picker's state, with "visible" and "summoned".
            guard main({ Rex.testFence != nil }) else { return "error: rexfence first" }
            main { ctl.sessionsHotkeyPressed(at: CACurrentMediaTime(), passive: true) }
            usleep(30_000)
            return main {
                var d = ctl.root.picker.debugState
                d["visible"] = ctl.panel.isVisible
                d["summoned"] = ctl.sessionsSummoned
                let j = try! JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])
                return String(decoding: j, as: UTF8.self)
            }
        case "rexwatch":
            // rexwatch: where you are in Rex, as Munja follows it for ⌘J's Recent: the watch on
            // Rex's window title (Accessibility), the session Rex last said it shows, the
            // thread in front (its name only) and whether it has counted as a visit yet.
            return main {
                let here = ctl.rexShownPane
                var d: [String: Any] = ["watch": ctl.rexWatch.debugState, "shown": ctl.rexShown ?? "",
                                        "front": here?.agent.map { $0.pane.label + $0.pane.onMac } ?? (here == nil ? "" : "(no agent there)"),
                                        "dwelling": ctl.dwellWork != nil, "waitingForRex": ctl.dwellWaiting,
                                        "visits": ctl.rexVisits.count]
                d["counted"] = here?.agent.map { a in ctl.rexVisits.first?.key == a.pane.key } ?? false
                let j = try! JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])
                return String(decoding: j, as: UTF8.self)
            }
        case "rexvisits":
            // rexvisits: the threads you went to, the latest first: each one's name (if its
            // agent is listed now) and how long ago. Read-only.
            return main {
                let rex = ctl.root.picker.rex
                let now = Date().timeIntervalSinceReferenceDate
                let byKey = Dictionary(rex.panes.map { ($0.pane.key, $0) }, uniquingKeysWith: { a, _ in a })
                return ctl.rexVisits.map { v in
                    String(format: "%5.0f s ago  %@", now - v.at, byKey[v.key].map { $0.pane.label + $0.pane.onMac + " · " + $0.pane.sessionLabel } ?? "(not listed now)")
                }.joined(separator: "\n")
            }
        case "rexrecent":
            // rexrecent: the names ⌘J's Recent would list now, without opening it. Read-only.
            return main {
                let rex = ctl.root.picker.rex
                let target = ctl.targetIsRex ? ctl.frontPane : nil
                var rows = RexSessions.visited(rex.panes, visits: ctl.rexVisits.map(\.key))
                if let t = target, let a = rex.agent(in: t) { rows.removeAll { $0.pane.isSame(t) }; rows.insert(a, at: 0) }
                return rows.prefix(RexSessions.recentCount).map { a in
                    (target.map { $0.isSame(a.pane) } == true ? "✓ " : "  ") + a.pane.label + a.pane.onMac + " · " + a.pane.sessionLabel
                }.joined(separator: "\n")
            }
        case "sessions":
            // sessions: open ⌘J (as the shortcut would) and report the picker's state.
            main { if !ctl.root.picker.isOpen { ctl.openPicker(.sessions) } }
            usleep(30_000)
            return main { self.pickJSON(ctl) }
        case "rexfront":
            // rexfront [SESSION BLOCK|-]: with rexfence on, take that pane as the one Rex
            // shows (Rex's app is never asked in a test) and point ⌘↵ at Rex. The session
            // may be on another Mac. Prints the target app and the pane ⌘↵ goes to.
            if !arg.isEmpty {
                guard main({ Rex.testFence != nil }) else { return "error: rexfence first" }
                let p = arg.split(separator: " ").map(String.init)
                if arg == "-" { main { Rex.testFront = nil } }
                else if p.count == 2 { main { Rex.testFront = (p[0], p[1]) } }
                else { return "error: rexfront SESSION BLOCK" }
                main {
                    ctl.endPickHold()
                    ctl.setTarget(NSRunningApplication.runningApplications(withBundleIdentifier: Rex.appBundleID).first)
                    ctl.followRex()
                    ctl.rexWhereChanged()
                }
                usleep(300_000)
            }
            return main {
                let pane = ctl.frontPane.flatMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) } ?? "null"
                return "{\"target\":\(ControlServer.jsonString(ctl.target?.localizedName ?? "")),\"front\":\(pane)}"
            }
        case "rexlive":
            // rexlive [@MAC] [drop | retry | check | stall on|off | events on|off | nap SECONDS | sock PATH|-
            //                 | resync | deaf METHOD|- | showdelay SECONDS]:
            // the live list of a Rex server's agents (RexLive): this Mac's, or with @MAC
            // another Mac's (part of its name or of its label in the host list). drop cuts
            // its connection, as Rex might; check is what ⌘J opening and waking do; stall
            // makes another Mac go quiet, as one asleep; events off takes the server as one
            // that sends none (the list is asked for instead); nap is how often it reads
            // while the panel is hidden; sock connects elsewhere (a path that isn't there:
            // Rex not running); resync is the server saying it dropped an event; deaf makes
            // every connection miss the answers to calls of a method ("write": the paste
            // goes in, and its answer never comes), - undoes it; showdelay makes a test's
            // ⌘J jump take that long. Prints its state and the footer's thread; with no
            // @MAC, also every other Mac's state ("macs").
            let rex = ctl.root.picker.rex
            var p = arg.split(separator: " ").map(String.init)
            var live = rex.live
            var remote = false
            if let at = p.first, at.hasPrefix("@") {
                let want = at.dropFirst().lowercased()
                let found = main { rex.remotes.first { $0.live.name.lowercased().contains(want) || $0.live.listed?.label.lowercased().contains(want) == true } }
                guard let found else { return "error: no Mac like \(at.dropFirst()) in the host list" }
                live = found.live
                remote = true
                p.removeFirst()
            }
            switch p.first {
            case nil: break
            case "drop": live.drop()
            case "retry": live.retry()
            case "check": live.check()
            case "stall" where p.count == 2 && remote: live.stall(p[1] == "on")
            case "events" where p.count == 2: main { RexLive.testNoEvents = p[1] == "off" }; live.drop()
            case "nap" where p.count == 2: main { RexLive.hiddenNap = Double(p[1]) ?? 0.25 }
            case "sock" where p.count == 2 && !remote: main { RexConnection.testSocketPath = p[1] == "-" ? nil : p[1] }; live.drop(); live.retry()
            case "resync": live.dropEvent()
            case "deaf" where p.count == 2: RexConnection.testDeafTo = p[1] == "-" ? nil : p[1]
            case "showdelay" where p.count == 2: main { Rex.testShowDelay = Double(p[1]) ?? 0 }
            default: return "error: rexlive [@MAC] [drop | retry | check | stall on|off | events on|off | nap SECONDS | sock PATH|- | resync | deaf METHOD|- | showdelay SECONDS]"
            }
            if !p.isEmpty { usleep(300_000) }
            return main {
                var d = live.debugState
                if remote {
                    d["agents"] = rex.remotes.first { $0.live === live }?.panes.filter { !Rex.fenced($0.pane.sessionLabel) }.count ?? 0
                } else {
                    d["agents"] = rex.panes.count
                    d["error"] = rex.error ?? ""
                    d["macs"] = rex.remotes.map { r -> [String: Any] in
                        var m = r.live.debugState
                        m["agents"] = r.panes.filter { !Rex.fenced($0.pane.sessionLabel) }.count
                        m["double"] = r.double
                        return m
                    }
                }
                d["footer"] = ctl.root.footer.left.stringValue
                d["footerStatus"] = ctl.threadShown?.status ?? ""
                d["footerWantsYou"] = ctl.threadShown?.wantsYou ?? false
                let j = try! JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])
                return String(decoding: j, as: UTF8.self)
            }
        case "rexhosts":
            // rexhosts: read this Mac's host list again now (⌘J does, at most once a
            // minute) and print the other Macs followed.
            main { ctl.root.picker.rex.readHosts() }
            usleep(500_000)
            return main {
                let macs = ctl.root.picker.rex.remotes.map { r -> [String: Any] in
                    var m = r.live.debugState
                    m["agents"] = r.panes.filter { !Rex.fenced($0.pane.sessionLabel) }.count
                    m["double"] = r.double
                    return m
                }
                let j = try! JSONSerialization.data(withJSONObject: macs, options: [.sortedKeys])
                return String(decoding: j, as: UTF8.self)
            }
        case "pick":
            // pick: the picker's state (rows, query, scope, timings).
            usleep(30_000)
            return main { self.pickJSON(ctl) }
        case "knownnotes":
            return main {
                let d = try! JSONSerialization.data(withJSONObject: ctl.knownNotes.map(\.path), options: [])
                return String(decoding: d, as: UTF8.self)
            }
        case "forceappearance":
            // forceappearance aqua|darkAqua|-: draw the panel in light or dark
            // whatever the system is (for checking looks that follow it); - undoes it.
            return main { () -> String in
                if arg == "-" {
                    ctl.panel.apply(Look.current)
                } else {
                    let names: [String: NSAppearance.Name] = ["aqua": .aqua, "darkAqua": .darkAqua]
                    guard let n = names[String(arg)], let a = NSAppearance(named: n) else { return "error: aqua|darkAqua|-" }
                    ctl.panel.appearance = a
                }
                ctl.root.apply(Look.current)
                ctl.editor.refreshLook(restyle: true)
                ctl.panel.displayIfNeeded()
                return "ok \(ctl.panel.effectiveAppearance.name.rawValue)"
            }
        case "notesforget":
            // Drop recent folders and tags and let go of any note (after tests).
            main { ctl.unlinkNote(); ctl.forgetRecents() }
            return "ok"
        case "attachpb":
            // attachpb <png|tiff|files|text> <path>[|<path>...]: put an image's bytes,
            // file URLs or text on a private pasteboard and paste it into the editor
            // through the same path as ⌘V and drops. The user's clipboard is untouched.
            let a = arg.split(separator: " ", maxSplits: 1).map(String.init)
            guard a.count == 2 else { return "error: attachpb kind path" }
            return main { () -> String in
                guard let ed = ctl.editor as? TextKit2Editor else { return "error: editor" }
                let pb = NSPasteboard(name: NSPasteboard.Name("com.davidkim.munja.test-\(UUID().uuidString)"))
                defer { pb.releaseGlobally() }
                pb.clearContents()
                let paths = a[1].components(separatedBy: "|")
                switch a[0] {
                case "png", "tiff":
                    guard let d = try? Data(contentsOf: URL(fileURLWithPath: paths[0])) else { return "error: read" }
                    if a[0] == "png" { pb.setData(d, forType: .png) }
                    else { pb.setData(NSBitmapImageRep(data: d)?.tiffRepresentation, forType: .tiff) }
                case "files": pb.writeObjects(paths.map { URL(fileURLWithPath: $0) as NSURL })
                default: pb.setString(paths.joined(separator: "|"), forType: .string)
                }
                return ed.insertAttachments(from: pb) ? "attached" : "not attachments"
            }
        case "dropring":
            // dropring on|off: the drag-over highlight, for checking its look.
            main { ctl.root.setDropTargeted(arg == "on") }
            return "ok"
        case "tick":
            // An app-defined event through the event loop, as a real input event
            // would pass (AppKit closes automatic undo groups per event).
            main {
                if let e = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                              windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                    NSApp.postEvent(e, atStart: false)
                }
            }
            usleep(50_000)
            return "ok"
        case "action":
            // action <selector:>: send an editing action straight to the text view
            // (insertTab:, undo:, ...), whether or not the panel is key.
            return main { (ctl.editor.focusView.tryToPerform(Selector(String(arg)), with: nil)) ? "ok" : "not handled" }
        case "fmt":
            // fmt <action>: a formatting command, as its shortcut would (bold, h2, bullet, ...).
            return main { () -> String in
                guard let a = FormatAction.allCases.first(where: { "\($0)" == arg }) else { return "error: unknown action" }
                ctl.editor.perform(a)
                return "ok"
            }
        case "bar":
            // bar [place|hide]: the format bar's state; place shows it for the
            // current selection as a mouse selection would.
            return main { () -> String in
                guard let ed = ctl.editor as? TextKit2Editor else { return "error" }
                if arg == "place" { ed.placeBar() }
                if arg == "hide" { ed.hideBar(animated: false) }
                let d = try! JSONSerialization.data(withJSONObject: ed.formatOverlay.bar.debugState, options: [.sortedKeys])
                return String(decoding: d, as: UTF8.self)
            }
        case "sb":
            // A separate off-screen editor for tests (Sandbox.swift).
            return main { Sandbox.handle(String(arg), controller: ctl) }
        case "chippreview":
            // chippreview <n>: open the n-th chip's preview, as a click would.
            return main { () -> String in
                guard let ed = ctl.editor as? TextKit2Editor, let n = Int(arg) else { return "error" }
                return ed.debugPreviewChip(n) ? "shown" : "no such chip"
            }
        case "hittest":
            // hittest <x> <y>: which view a click at that point (points from the
            // window's top-left) would reach, hit-tested from the window frame
            // view so the title bar's views are included.
            let a = arg.split(separator: " ").compactMap { Double($0) }
            guard a.count == 2 else { return "error: hittest x y" }
            return main { () -> String in
                guard let frameView = ctl.panel.contentView?.superview else { return "error: no frame view" }
                let p = NSPoint(x: a[0], y: frameView.bounds.height - a[1])
                guard var v = frameView.hitTest(p) else { return "nothing" }
                var chain = [String(describing: type(of: v)) + (v.mouseDownCanMoveWindow ? "(drags)" : "")]
                while let s = v.superview, chain.count < 4 { v = s; chain.append(String(describing: type(of: v))) }
                return chain.joined(separator: " < ")
            }
        case "backdrop":
            // backdrop on|off: a stand-in terminal window behind the panel, so
            // glass can be judged (and captured) over known content only.
            return main { () -> String in
                ControlServer.backdrop?.orderOut(nil)
                ControlServer.backdrop = nil
                guard arg == "on" else { return "ok" }
                let f = ctl.panel.frame.insetBy(dx: -80, dy: -80)
                let w = NSWindow(contentRect: f, styleMask: [.borderless], backing: .buffered, defer: false)
                w.backgroundColor = Palette.rgb(0x0D1117)
                w.isReleasedWhenClosed = false
                let label = NSTextField(labelWithAttributedString: ControlServer.fakeTerminal())
                label.frame = NSRect(x: 16, y: 0, width: f.width - 32, height: f.height - 12)
                label.maximumNumberOfLines = 0
                w.contentView?.addSubview(label)
                w.orderFront(nil)
                ctl.panel.orderFrontRegardless()
                ControlServer.backdrop = w
                return "ok"
            }
        case "look":
            // look <id>: switch the look (signal, paper, glass, card, classic).
            let id = String(arg)
            guard Look.all.contains(where: { $0.id == id }) else { return "error: looks are " + Look.all.map(\.id).joined(separator: ", ") }
            main { ctl.setLook(Look.named(id)) }
            return "ok"
        case "stress":
            main { ctl.loadStressDocument() }
            return "ok"
        case "mono":
            main { ctl.toggleMono() }
            return "ok"
        case "axwindows":
            // axwindows [BUNDLE ID]: an app's windows read through Accessibility: title,
            // which one is focused (*) and which is main. The frontmost app's, or the app
            // with that bundle ID wherever it is (com.superlogical.rex). Read-only.
            return main { () -> String in
                let named = arg.isEmpty ? nil : NSRunningApplication.runningApplications(withBundleIdentifier: String(arg)).first
                if !arg.isEmpty, named == nil { return "not running: \(arg)" }
                guard let app = named ?? NSWorkspace.shared.frontmostApplication else { return "no frontmost" }
                let el = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetMessagingTimeout(el, 1)
                func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
                    var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
                }
                var lines = ["\(named == nil ? "frontmost" : "app"): \(app.localizedName ?? "?") pid \(app.processIdentifier)"]
                let focused = attr(el, kAXFocusedWindowAttribute).map { $0 as! AXUIElement }
                for w in (attr(el, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
                    let title = attr(w, kAXTitleAttribute) as? String ?? ""
                    let isFocused = focused.map { CFEqual($0, w) } ?? false
                    let isMain = (attr(w, kAXMainAttribute) as? Bool) ?? false
                    lines.append("\(isFocused ? "*" : " ") \(isMain ? "main" : "    ") \(title)")
                }
                return lines.joined(separator: "\n")
            }
        case "clipprobe":
            // clipprobe <idle|hidewrite|writehide> <waitMs>: put a lazy marker on the
            // clipboard (no keystrokes), report who-knows-who reads it and when,
            // then put the user's clipboard back if nobody replaced it.
            let a = arg.split(separator: " ").map(String.init)
            guard a.count == 2, let wait = Double(a[1]) else { return "error: clipprobe mode waitMs" }
            let sem = DispatchSemaphore(value: 0)
            var out: [String] = []
            main {
                let pb = NSPasteboard.general
                let saved = ClipboardSnapshot.capture(pb)
                var t0 = 0.0, cc = 0
                let provider = PasteProvider(text: "munja clipprobe")
                provider.onRead = { at in
                    out.append(String(format: "read +%.1f ms (frontmost %@)", (at - t0) * 1000, NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"))
                }
                func write() {
                    pb.clearContents()
                    let item = NSPasteboardItem()
                    item.setDataProvider(provider, forTypes: [.string])
                    item.setData(Data(), forType: .transient)
                    pb.writeObjects([item])
                    cc = pb.changeCount
                    t0 = CACurrentMediaTime()
                }
                func finish() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + wait / 1000) {
                        if pb.changeCount == cc { saved.restore(to: pb) } else { out.append("clipboard replaced meanwhile; left alone") }
                        out.append("reads: \(provider.reads)")
                        sem.signal()
                    }
                }
                switch a[0] {
                case "hidewrite", "writehide":
                    ctl.show(eventTime: CACurrentMediaTime())
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        if a[0] == "writehide" { write(); ctl.hide(eventTime: CACurrentMediaTime()) }
                        else { ctl.hide(eventTime: CACurrentMediaTime()); write() }
                        finish()
                    }
                default:
                    write(); finish()
                }
            }
            sem.wait()
            return out.joined(separator: "\n")
        case "submitprobe":
            // submitprobe <pid> <text>: send and submit <text> to that process,
            // delivered straight to its pid (never the HID tap, so nothing can
            // land in whatever app is in front). The editor is not touched.
            let a = arg.split(separator: " ", maxSplits: 1).map(String.init)
            guard a.count == 2, let pid = pid_t(a[0]) else { return "error: submitprobe pid text" }
            let text = ControlServer.unescape(Substring(a[1]))
            let sem = DispatchSemaphore(value: 0)
            var result = ""
            main {
                let t0 = CACurrentMediaTime()
                ctl.sender.send(text, to: pid, submit: true, route: .pid, hide: {}) { outcome in
                    switch outcome {
                    case .pasted(let at, let submit): result = String(format: "read %.1f ms after send, submit %@", (at - t0) * 1000, "\(submit)")
                    case .notRead: result = "not read"
                    }
                    sem.signal()
                }
            }
            sem.wait()
            return result
        case "pasteprobe":
            // pasteprobe <pid|hid> <delayMs> <show 0|1> <text>: paste <text> into the
            // frontmost app through the Sender, optionally summoning Munja first.
            let a = arg.split(separator: " ", maxSplits: 3).map(String.init)
            guard a.count == 4, let route = Keystrokes.Route(rawValue: a[0]), let delay = Double(a[1]) else { return "error: pasteprobe route delay show text" }
            let text = ControlServer.unescape(Substring(a[3]))
            let sem = DispatchSemaphore(value: 0)
            var result = ""
            main {
                guard let app = NSWorkspace.shared.frontmostApplication else { result = "error: no frontmost"; sem.signal(); return }
                if a[2] == "1" { ctl.show(eventTime: CACurrentMediaTime()) }
                UserDefaults.standard.set(route.rawValue, forKey: "PasteRoute")
                UserDefaults.standard.set(delay, forKey: "PasteDelayMs")
                let t0 = CACurrentMediaTime()
                ctl.sender.send(text, to: app.processIdentifier, hide: { if a[2] == "1" { ctl.panel.orderOut(nil) } }) { outcome in
                    switch outcome {
                    case .pasted(let at, _): result = String(format: "read %.1f ms after send by %@", (at - t0) * 1000, app.localizedName ?? "?")
                    case .notRead: result = "not read (\(app.localizedName ?? "?"))"
                    }
                    UserDefaults.standard.removeObject(forKey: "PasteDelayMs")
                    sem.signal()
                }
            }
            sem.wait()
            return result
        case "snapshot":
            // Renders the panel's content view (not the window frame or shadow) to a PNG.
            var path = String(arg)
            var useHUD = false
            if path.hasPrefix("hud ") { useHUD = true; path = String(path.dropFirst(4)) }
            return main {
                guard let v = useHUD ? ctl.hud.contentView : ctl.root else { return "error: no view" }
                guard let content = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return "error: no bitmap" }
                var bg: CGColor = NSColor.black.cgColor
                v.effectiveAppearance.performAsCurrentDrawingAppearance { bg = Palette.background.cgColor }
                let previous = v.layer?.backgroundColor
                if !useHUD { v.layer?.backgroundColor = bg }
                v.cacheDisplay(in: v.bounds, to: content)
                v.layer?.backgroundColor = previous
                // Composite over the window background so it looks like the panel.
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: content.pixelsWide, pixelsHigh: content.pixelsHigh,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                rep.size = v.bounds.size
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                content.draw(in: v.bounds)
                NSGraphicsContext.restoreGraphicsState()
                guard let png = rep.representation(using: .png, properties: [:]) else { return "error: png" }
                do { try png.write(to: URL(fileURLWithPath: path)); return "ok \(path)" } catch { return "error: \(error)" }
            }
        case "restore":
            let n = arg.split(separator: " ").compactMap { Double($0) }
            guard n.count == 2 else { return "error: restore loc delta" }
            main { ctl.editor.restoreScroll(location: Int(n[0]), delta: n[1]) }
            return main { self.stateJSON(ctl) }
        case "quit":
            main { ctl.flushSync() }
            DispatchQueue.main.async { exit(0) }
            return "bye"
        default:
            return "error: unknown command \(cmd)"
        }
    }

    private func pickJSON(_ ctl: MunjaController) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ctl.root.picker.debugState, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func sheetJSON(_ ctl: MunjaController) -> String {
        let d = ctl.root.sheet.debugState
        let data = try! JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func stateJSON(_ ctl: MunjaController) -> String {
        let sel = ctl.editor.selectedRange
        let f = ctl.panel.frame
        let anchor = ctl.editor.scrollAnchor()
        let scrollY = (ctl.editor.view as? NSScrollView)?.contentView.bounds.minY ?? 0
        let fr = ctl.panel.firstResponder === ctl.editor.focusView
        return """
        {"visible":\(ctl.panel.isVisible),"key":\(ctl.panel.isKeyWindow),"firstResponderIsEditor":\(fr),\
        "frame":[\(f.minX),\(f.minY),\(f.width),\(f.height)],"selection":[\(sel.location),\(sel.length)],\
        "scrollY":\(scrollY),"anchor":[\(anchor?.location ?? -1),\(anchor?.delta ?? 0)],\
        "target":\(ControlServer.jsonString(ctl.target?.localizedName ?? "")),\
        "frontmost":\(ControlServer.jsonString(NSWorkspace.shared.frontmostApplication?.localizedName ?? "")),\
        "hotkeyStatus":\(ctl.hotkeyStatus),"sessionsHotkey":\(ControlServer.jsonString(ctl.sessionsHotkeySpec?.display ?? "off")),\
        "sessionsHotkeyStatus":\(ctl.sessionsHotkeyStatus),"escCatcher":\(ctl.escCatcherActive),"axTrusted":\(AXIsProcessTrusted()),\
        "length":\((ctl.editor.text as NSString).length),"dataDir":\(ControlServer.jsonString(ctl.store.dir.path))}
        """
    }

    // MARK: synthetic typing through NSApp (exercises the whole AppKit key path)

    private func typeText(_ text: String, intervalMs: Int, ctl: MunjaController) -> String {
        var n = 0
        for ch in text {
            let s = String(ch)
            let ev: NSEvent? = main {
                if s == "\n" { return ControlServer.keyEvent("return", window: ctl.panel) }
                if s == "\t" { return ControlServer.keyEvent("tab", window: ctl.panel) }
                return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: CACurrentMediaTime(),
                                        windowNumber: ctl.panel.windowNumber, context: nil, characters: s,
                                        charactersIgnoringModifiers: s, isARepeat: false, keyCode: 0)
            }
            guard let ev else { continue }
            // Key window: queue it like a real keypress. Otherwise (passive tests)
            // hand it to the panel directly so your focus is untouched.
            main { if ctl.panel.isKeyWindow { NSApp.postEvent(ev, atStart: false) } else { ctl.panel.sendEvent(ev) } }
            n += 1
            usleep(useconds_t(intervalMs * 1000))
        }
        return "ok \(n)"
    }

    static var backdrop: NSWindow?

    /// Terminal-ish text: a prompt, a coloured diff, a progress line.
    static func fakeTerminal() -> NSAttributedString {
        let s = NSMutableAttributedString()
        let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        func add(_ t: String, _ c: UInt32, bg: UInt32? = nil) {
            var a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Palette.rgb(c)]
            if let bg { a[.backgroundColor] = Palette.rgb(bg) }
            s.append(NSAttributedString(string: t, attributes: a))
        }
        for i in 0..<5 {
            add("~/Developer/app ", 0x7EE787); add("main ", 0xD2A8FF); add("❯ ", 0x79C0FF); add("swift build -c release\n", 0xE6EDF3)
            add("[\(i * 23 + 4)/212] Compiling Munja EditorSurface.swift\n", 0x8B949E)
            add("@@ -41,7 +41,9 @@ final class Sender {\n", 0x79C0FF)
            add("-        let route = .pid                                    \n", 0xFFDCD7, bg: 0x67060C)
            add("+        let route = .hid   // measured: Rex ignores pid ⌘V  \n", 0xAFF5B4, bg: 0x033A16)
            add("  ⏺ Update(Sources/Munja/Send/Sender.swift)  ", 0xE6EDF3); add("✓ 3 tests passed\n", 0x3FB950)
            add("  ⎿  Build complete! (8.65 sec)   ", 0x8B949E); add("warning: unused variable 'x'\n", 0xD29922)
        }
        return s
    }

    static func keyEvent(_ spec: String, window: NSWindow) -> NSEvent? {
        var mods: NSEvent.ModifierFlags = []
        var name = spec
        let comps = spec.split(separator: "+").map(String.init)
        if comps.count > 1 {
            name = comps.last!
            for m in comps.dropLast() {
                switch m {
                case "cmd": mods.insert(.command)
                case "shift": mods.insert(.shift)
                case "opt", "alt": mods.insert(.option)
                case "ctrl": mods.insert(.control)
                default: return nil
                }
            }
        }
        let fn = { (u: Int) in String(UnicodeScalar(UInt16(u)).map(Character.init) ?? " ") }
        let table: [String: (UInt16, String)] = [
            "esc": (53, "\u{1b}"), "return": (36, "\r"), "tab": (48, "\t"), "backspace": (51, "\u{7f}"),
            "left": (123, fn(NSLeftArrowFunctionKey)), "right": (124, fn(NSRightArrowFunctionKey)),
            "down": (125, fn(NSDownArrowFunctionKey)), "up": (126, fn(NSUpArrowFunctionKey)),
            "space": (49, " "),
        ]
        let letters: [String: UInt16] = ["a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
                                         "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32,
                                         "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
                                         "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23]
        let code: UInt16, chars: String
        if let t = table[name] { code = t.0; chars = (name == "tab" && mods.contains(.shift)) ? "\u{19}" : t.1 }   // a real ⇧Tab types back-tab
        else if let c = letters[name] { code = c; chars = name }
        else { return nil }
        if ["left", "right", "up", "down"].contains(name) { mods.insert([.numericPad, .function]) }
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: CACurrentMediaTime(),
                                windowNumber: window.windowNumber, context: nil,
                                characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)
    }

    // MARK: real HID-level events (need Accessibility permission)

    private func hidType(_ text: String) -> String {
        guard AXIsProcessTrusted() else { return "error: Accessibility permission not granted" }
        let src = CGEventSource(stateID: .hidSystemState)
        for ch in text {
            var utf16 = Array(String(ch).utf16)
            let isReturn = ch == "\n"
            let down = CGEvent(keyboardEventSource: src, virtualKey: isReturn ? 36 : 0, keyDown: true)
            let up = CGEvent(keyboardEventSource: src, virtualKey: isReturn ? 36 : 0, keyDown: false)
            if !isReturn {
                down?.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                up?.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            }
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
            usleep(45_000)
        }
        return "ok"
    }

    /// hidkey <spec> [holdMs]: post a key through the HID tap, like a real
    /// keyboard. With holdMs the key-up follows that much later, as a finger would.
    private func hidKey(_ arg: String) -> String {
        guard AXIsProcessTrusted() else { return "error: Accessibility permission not granted" }
        let parts = arg.split(separator: " ").map(String.init)
        guard let spec = parts.first else { return "error: key" }
        let holdMs = parts.count > 1 ? (Double(parts[1]) ?? 0) : 0
        let comps = spec.split(separator: "+").map(String.init)
        var flags: CGEventFlags = []
        for m in comps.dropLast() {
            switch m {
            case "cmd": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt", "alt": flags.insert(.maskAlternate)
            case "ctrl": flags.insert(.maskControl)
            default: return "error: modifier \(m)"
            }
        }
        let codes: [String: CGKeyCode] = ["space": 49, "esc": 53, "return": 36, "v": 9, "l": 37, "z": 6, "a": 0]
        guard let name = comps.last, let code = codes[name] else { return "error: key" }
        let src = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        if holdMs > 0 { usleep(useconds_t(holdMs * 1000)) }
        up?.post(tap: .cghidEventTap)
        return "ok"
    }

    // MARK: resize simulation: one frame change per display refresh

    private func resizeSim(steps: Int, ctl: MunjaController) -> String {
        let start: NSRect = main { ctl.simulatingResize = true; return ctl.panel.frame }
        let period = Metrics.shared.refreshPeriod
        for i in 0..<steps {
            let phase = Double(i) / Double(max(1, steps - 1)) * 2 * Double.pi
            let dw = 160 * sin(phase), dh = 120 * sin(phase * 0.5)
            main {
                var f = start
                f.size.width = max(260, start.width + dw)
                f.size.height = max(160, start.height + dh)
                f.origin.y = start.maxY - f.height
                ctl.panel.setFrame(f.integral, display: true)
            }
            usleep(useconds_t(period * 1_000_000))
        }
        main { ctl.panel.setFrame(start, display: true); ctl.simulatingResize = false }
        return "ok \(steps)"
    }
}
#endif
