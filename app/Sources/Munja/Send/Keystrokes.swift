import AppKit
import Carbon.HIToolbox

/// Posts ⌘V. The key code is looked up in the current keyboard layout, so it is
/// "the key that types v" on Dvorak or Colemak too, not the QWERTY position.
enum Keystrokes {
    private static var cachedV: CGKeyCode?
    private static var observing = false

    static func pasteKeyCode() -> CGKeyCode {
        if let c = cachedV { return c }
        if !observing {
            observing = true
            DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
                object: nil, queue: .main) { _ in cachedV = nil }
        }
        let code = keyCode(for: "v") ?? CGKeyCode(kVK_ANSI_V)
        cachedV = code
        return code
    }

    private static func keyCode(for char: Character) -> CGKeyCode? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { buf -> CGKeyCode? in
            guard let layout = buf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            for code in 0..<128 {
                var dead: UInt32 = 0
                var len = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let err = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                         OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
                if err == noErr, len == 1, Character(UnicodeScalar(chars[0])!) == char { return CGKeyCode(code) }
            }
            return nil
        }
    }

    enum Route: String { case pid, hid }

    /// Post Return down and up with no modifiers (⇧⌘↵, send and submit).
    static func postReturn(to pid: pid_t, route: Route) {
        let code = CGKeyCode(kVK_Return)
        let src = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) else { return }
        down.flags = []
        up.flags = []
        switch route {
        case .pid:
            down.postToPid(pid)
            up.postToPid(pid)
        case .hid:
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    static let modifierMask: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]

    /// Calls `then` once none of `mask`'s modifier keys is held, or after
    /// `timeout`. Keys still down from the shortcut that triggered a send must
    /// not leak into the keystrokes Munja posts (⇧ would turn Return into
    /// ⇧Return, a newline in Claude Code). Polls every 8 ms on the main queue.
    ///
    /// Caution, measured: the system's modifier state (flagsState and keyState
    /// alike) takes the flags of the last event posted at the HID tap. After
    /// Munja posts ⌘V it reports ⌘ as held until the next real keyboard event,
    /// even if ⌘ was already up. Only trust this before posting anything.
    static func whenKeysUp(_ mask: CGEventFlags, timeout: Double,
                           then: @escaping (_ waited: Double, _ released: Bool) -> Void) {
        let t0 = CACurrentMediaTime()
        func check() {
            let held = CGEventSource.flagsState(.hidSystemState).intersection(mask)
            let waited = CACurrentMediaTime() - t0
            if held.isEmpty {
                then(waited, true)
            } else if waited >= timeout {
                then(waited, false)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.008) { check() }
            }
        }
        check()
    }

    /// Post ⌘V down and up. `.pid` delivers straight into the target's event
    /// queue (independent of when the window server hands focus back);
    /// `.hid` goes through the window server like a real keypress.
    static func postPaste(to pid: pid_t, route: Route) {
        let code = pasteKeyCode()
        let src = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        switch route {
        case .pid:
            down.postToPid(pid)
            up.postToPid(pid)
        case .hid:
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }
}
