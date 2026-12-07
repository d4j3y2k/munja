import Carbon.HIToolbox
import Foundation

/// A system-wide hotkey via RegisterEventHotKey. Fires on key-down with the
/// event's own timestamp, so summon latency counts from the actual keypress.
final class HotKey {
    private static var handlers: [UInt32: (CFTimeInterval) -> Void] = [:]
    private static var handlerInstalled = false
    private static var nextID: UInt32 = 1

    private var ref: EventHotKeyRef?
    private let id: UInt32
    let status: OSStatus

    init(keyCode: Int, carbonModifiers: Int, onPress: @escaping (CFTimeInterval) -> Void) {
        HotKey.installHandlerOnce()
        id = HotKey.nextID
        HotKey.nextID += 1
        HotKey.handlers[id] = onPress
        let hkID = EventHotKeyID(signature: OSType(0x4D4E_4A41) /* 'MNJA' */, id: id)
        var r: EventHotKeyRef?
        status = RegisterEventHotKey(UInt32(keyCode), UInt32(carbonModifiers), hkID,
                                     GetApplicationEventTarget(), 0, &r)
        ref = r
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        HotKey.handlers[id] = nil
    }

    private static func installHandlerOnce() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hk = EventHotKeyID()
            let err = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            guard err == noErr, let h = HotKey.handlers[hk.id] else { return OSStatus(eventNotHandledErr) }
            h(GetEventTime(event))
            return noErr
        }, 1, &spec, nil, nil)
    }
}

/// The summon shortcut. Default ⇧⌘Space: ⌥Space, ⌃Space and ⌃⌥Space are
/// often taken already (by the ChatGPT app and by launchers).
/// Override without rebuilding: `defaults write com.davidkim.munja Hotkey "shift+cmd+space"`.
struct HotkeySpec {
    let keyCode: Int
    let carbonModifiers: Int
    let display: String

    static let `default` = HotkeySpec(keyCode: kVK_Space, carbonModifiers: shiftKey | cmdKey, display: "⇧⌘Space")

    static func load() -> HotkeySpec {
        guard let s = UserDefaults.standard.string(forKey: "Hotkey"), let spec = parse(s) else { return .default }
        return spec
    }

    /// ⌘J from anywhere: Munja opens straight into its list of the agents in
    /// Rex. While Munja runs this takes ⌘J from every other app (Finder's
    /// View Options, "Jump to Selection"), so it can be another key, or none:
    /// `defaults write com.davidkim.munja SessionsHotkey "ctrl+opt+j"`, or `off`.
    static let sessionsDefault = HotkeySpec(keyCode: kVK_ANSI_J, carbonModifiers: cmdKey, display: "⌘J")

    /// nil: turned off. (Something that isn't a key is taken as not set.)
    static func loadSessions(_ defaults: UserDefaults = .standard) -> HotkeySpec? {
        guard let s = defaults.string(forKey: "SessionsHotkey")?.trimmingCharacters(in: .whitespaces).lowercased() else { return sessionsDefault }
        if ["off", "none", "no", "false", "0", ""].contains(s) { return nil }
        return parse(s) ?? sessionsDefault
    }

    static func parse(_ s: String) -> HotkeySpec? {
        let parts = s.lowercased().split(separator: "+").map(String.init)
        guard let key = parts.last else { return nil }
        var mods = 0
        var display = ""
        for m in parts.dropLast() {
            switch m {
            case "ctrl", "control": mods |= controlKey; display += "⌃"
            case "opt", "alt", "option": mods |= optionKey; display += "⌥"
            case "shift": mods |= shiftKey; display += "⇧"
            case "cmd", "command": mods |= cmdKey; display += "⌘"
            default: return nil
            }
        }
        let keys: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
            "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
            "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z, "space": kVK_Space, "`": kVK_ANSI_Grave, "return": kVK_Return,
        ]
        guard let code = keys[key], mods != 0 else { return nil }
        display += key == "space" ? "Space" : key.uppercased()
        return HotkeySpec(keyCode: code, carbonModifiers: mods, display: display)
    }
}
