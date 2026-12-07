#if MUNJA_CONTROL
import AppKit

/// A second editor in its own borderless window, below the desktop picture
/// (on screen, so the window server keeps its pixels, but never visible), for
/// tests that must not touch your draft or take your focus. Captured with
/// `screencapture -l<window>` like the real panel.
final class Sandbox {
    static var current: Sandbox?

    let window: NSWindow
    let editor: TextKit2Editor
    let root: PanelRootView
    let look: Look

    init(size: NSSize, look: Look, typography: Typography) {
        self.look = look
        let t = Typography(mono: typography.mono, lookID: look.id)
        editor = TextKit2Editor(typography: t)
        root = PanelRootView(editor: editor, typography: t)
        window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: size.width, height: size.height),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = look.forced.map { NSAppearance(named: $0)! }
        window.contentView = root
        window.hasShadow = false
        window.undoManager?.groupsByEvent = false
        withLook {
            window.backgroundColor = Palette.background
            root.apply(look)
            editor.refreshLook(restyle: true)
        }
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.collectionBehavior = [.stationary, .ignoresCycle, .transient]
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        window.makeFirstResponder(editor.textView)
    }

    /// Palette colors resolve against Look.current; switch to the sandbox's
    /// look while it draws, then put yours back.
    func withLook<T>(_ f: () -> T) -> T {
        let saved = Look.current
        Look.current = look
        defer { Look.current = saved }
        return f()
    }

    func render() {
        withLook {
            editor.refreshLook(restyle: true)
            root.needsDisplay = true
            editor.textView.needsDisplay = true
            editor.formatOverlay.bar.needsDisplay = true
            window.displayIfNeeded()
            window.display()
        }
    }

    func undoable(_ f: () -> Void) {
        guard let um = editor.textView.undoManager else { f(); return }
        um.beginUndoGrouping()
        withLook(f)
        um.endUndoGrouping()
    }

    func close() {
        window.orderOut(nil)
        window.close()
    }

    /// sb new <w> <h> <look> | set <text> | sel <loc> <len> | fmt <action> | undo | redo | get | bar | render | close
    static func handle(_ arg: String, controller ctl: MunjaController) -> String {
        let parts = arg.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        let cmd = parts.first.map(String.init) ?? ""
        let rest = parts.count > 1 ? parts[1] : ""
        if cmd == "new" {
            let a = rest.split(separator: " ")
            guard a.count >= 2, let w = Double(a[0]), let h = Double(a[1]) else { return "error: new w h [look]" }
            current?.close()
            let sb = Sandbox(size: NSSize(width: w, height: h), look: Look.named(a.count > 2 ? String(a[2]) : nil),
                             typography: ctl.typography)
            current = sb
            return "\(sb.window.windowNumber)"
        }
        guard let sb = current else { return "error: no sandbox" }
        let ed = sb.editor
        switch cmd {
        case "set":
            sb.withLook { ed.load(text: ControlServer.unescape(rest), selection: NSRange(location: 0, length: 0), attachments: []) }
            return "ok"
        case "sel":
            let n = rest.split(separator: " ").compactMap { Int($0) }
            guard n.count == 2 else { return "error: sel loc len" }
            sb.withLook { ed.select(NSRange(location: n[0], length: n[1])) }
            return "ok"
        case "fmt":
            guard let a = FormatAction.allCases.first(where: { "\($0)" == rest }) else { return "error: unknown action" }
            sb.undoable { ed.perform(a) }
            return "ok"
        case "keys":
            // keys <text>: each character as a real key-down through the text
            // view (keyDown → interpretKeyEvents), as typing would.
            for ch in ControlServer.unescape(rest) {
                guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: sb.window.windowNumber, context: nil,
                                               characters: String(ch), charactersIgnoringModifiers: String(ch),
                                               isARepeat: false, keyCode: 0) else { continue }
                sb.undoable { ed.textView.keyDown(with: e) }
            }
            return "ok"
        case "trace":
            // trace: log every selection change in the sandbox with who made it.
            NotificationCenter.default.addObserver(forName: NSTextView.didChangeSelectionNotification,
                                                   object: ed.textView, queue: nil) { _ in
                let frames = Thread.callStackSymbols.dropFirst(6).prefix(18).map {
                    $0.split(separator: " ", omittingEmptySubsequences: true).dropFirst(3).dropLast(2).joined(separator: " ")
                }
                DebugLog.add("sbsel \(ed.textView.selectedRange()) \(frames.joined(separator: " < "))")
            }
            return "ok"
        case "do":
            // do <selector:>: a text view command (deleteBackward:, insertNewline:, ...), as a key would send it.
            sb.undoable { ed.textView.doCommand(by: NSSelectorFromString(String(rest))) }
            return "ok"
        case "undo": sb.withLook { ed.textView.undoManager?.undo() }; return "ok"
        case "redo": sb.withLook { ed.textView.undoManager?.redo() }; return "ok"
        case "get":
            let sel = ed.selectedRange
            let active = sb.withLook { ed.activeFormats() }
            let obj: [String: Any] = ["text": ed.text, "sel": [sel.location, sel.length],
                                      "active": FormatAction.allCases.filter { active.contains($0) }.map { "\($0)" }]
            let d = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
            return String(decoding: d, as: UTF8.self)
        case "bar":
            sb.withLook { ed.placeBar() }
            let d = try! JSONSerialization.data(withJSONObject: ed.formatOverlay.bar.debugState, options: [.sortedKeys])
            return String(decoding: d, as: UTF8.self)
        case "hover":
            // hover <action>: draw that button as hovered (for a capture).
            ed.formatOverlay.bar.debugHover(rest == "none" ? nil : FormatAction.allCases.first { "\($0)" == rest })
            return "ok"
        case "render":
            sb.render()
            return "ok"
        case "hold":
            // hold: keep the sandbox's look current (for a capture of a look
            // other than yours); release: put yours back. Only while your panel is hidden.
            guard !ctl.panel.isVisible else { return "error: panel is visible" }
            Look.current = sb.look
            sb.render()
            return "ok"
        case "release":
            Look.current = Look.named(ctl.state.look)
            return "ok"
        case "close":
            sb.close()
            current = nil
            return "ok"
        default:
            return "error: unknown sandbox command"
        }
    }
}
#endif
