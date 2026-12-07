// A stand-in paste target for testing ⇧⌘↵ without touching any real app.
// Runs as a background accessory process (no windows, never activates) and logs
// every key event it is sent, reading the clipboard when ⌘V arrives the way an
// app's paste does. Munja's `submitprobe <pid> <text>` delivers straight to its
// pid, so nothing reaches whatever app is in front.
//
//   swiftc -O Tests/submit-target.swift -o /tmp/submit-target
//   /tmp/submit-target /path/to/log &   then: ./munjactl 'submitprobe <pid> hi\nthere'
import AppKit

let logURL = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/dev/stdout")
FileManager.default.createFile(atPath: logURL.path, contents: nil)

func log(_ s: String) {
    guard let h = try? FileHandle(forWritingTo: logURL) else { return }
    h.seekToEndOfFile()
    h.write((s + "\n").data(using: .utf8)!)
    try? h.close()
}

func flagNames(_ f: NSEvent.ModifierFlags) -> String {
    var n: [String] = []
    if f.contains(.control) { n.append("ctrl") }
    if f.contains(.option) { n.append("opt") }
    if f.contains(.shift) { n.append("shift") }
    if f.contains(.command) { n.append("cmd") }
    return n.isEmpty ? "none" : n.joined(separator: "+")
}

final class TargetApp: NSApplication {
    override func sendEvent(_ e: NSEvent) {
        if e.type == .keyDown || e.type == .keyUp {
            var line = String(format: "%.4f %@ key=%d flags=%@", CACurrentMediaTime(), e.type == .keyDown ? "down" : "up",
                              e.keyCode, flagNames(e.modifierFlags))
            if e.type == .keyDown, e.modifierFlags.contains(.command), e.charactersIgnoringModifiers == "v" {
                let text = NSPasteboard.general.string(forType: .string) ?? "<nil>"
                let json = (try? JSONSerialization.data(withJSONObject: [text], options: [.fragmentsAllowed])).flatMap { String(data: $0, encoding: .utf8) } ?? "?"
                line += " paste=" + json
            }
            log(line)
        }
        super.sendEvent(e)
    }
}

let app = TargetApp.shared
app.setActivationPolicy(.accessory)
log(String(format: "%.4f ready pid=%d", CACurrentMediaTime(), ProcessInfo.processInfo.processIdentifier))
app.run()
