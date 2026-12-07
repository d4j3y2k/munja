import AppKit
import Carbon.HIToolbox

/// The one window. Created at launch, never destroyed. Non-activating, so the
/// app you were in stays frontmost (which is what makes paste-back work).
///
/// It is a titled, resizable panel with a hidden transparent title bar and a
/// full-size content view: the window server does the moving and resizing, so
/// live resize, edge cursors, shadow and rounded corners are all native.
final class MunjaPanel: NSPanel {
    /// Key equivalents the panel handles itself. An inactive accessory app has no
    /// working menu bar, so standard editing keys are routed here explicitly.
    var keyCommands: [KeyCommand] = []
    /// Consulted first (while the save sheet is open): true means handled.
    var keyInterceptor: ((NSEvent) -> Bool)?

    init(contentRect: NSRect) {
        super.init(contentRect: contentRect,
                   styleMask: [.titled, .resizable, .fullSizeContentView, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        worksWhenModal = true
        isReleasedWhenClosed = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = false
        animationBehavior = .none          // no zoom/fade: show and hide are instant
        tabbingMode = .disallowed
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(b)?.isHidden = true
        }
        minSize = NSSize(width: 260, height: 160)
        contentMinSize = NSSize(width: 260, height: 160)
        backgroundColor = Palette.background
        hasShadow = true
        isOpaque = false
    }

    func apply(_ look: Look) {
        appearance = look.forced.map { NSAppearance(named: $0)! }
        backgroundColor = look.glass ? .clear : Palette.background
        invalidateShadow()
        contentView?.needsDisplay = true
        displayIfNeeded()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// A double-click on the hidden title bar would zoom a floating panel to
    /// fill the screen. Nobody wants that.
    override func zoom(_ sender: Any?) {}

    /// The last key pressed in the panel (⌘P's field asks whether ↵ had ⇧).
    private(set) var lastKeyDown: NSEvent?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown { lastKeyDown = event }
        // ⌘-drag from anywhere moves the window (window-server drag, full frame
        // rate), except on a list whose rows take ⌘-click (⌘J's marks).
        if event.type == .leftMouseDown, event.modifierFlags.contains(.command),
           (contentView?.superview?.hitTest(event.locationInWindow) as? SuggestionList)?.takesCommandClick != true {
            performDrag(with: event)
            return
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown {
            if let keyInterceptor, keyInterceptor(event) { return true }
            for c in keyCommands where c.matches(event) {
                c.action()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// A shortcut matched by its character, falling back to the physical key when
/// a non-Latin input source (Korean) is active.
struct KeyCommand {
    let key: String               // lowercase character, e.g. "z"
    let keyCode: Int              // ANSI key code for the same key
    let modifiers: NSEvent.ModifierFlags
    let action: () -> Void

    static let relevant: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    func matches(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection(KeyCommand.relevant)
        guard mods == modifiers else { return false }
        if let ch = e.charactersIgnoringModifiers?.lowercased(), ch == key { return true }
        // With Option held, charactersIgnoringModifiers can still be a special
        // character; with Hangul input it is a Hangul letter. Fall back to the key.
        return Int(e.keyCode) == keyCode
    }

    static func cmd(_ key: String, _ code: Int, _ extra: NSEvent.ModifierFlags = [], _ action: @escaping () -> Void) -> KeyCommand {
        KeyCommand(key: key, keyCode: code, modifiers: extra.union(.command), action: action)
    }
}

enum Keys {
    static let a = kVK_ANSI_A, b = kVK_ANSI_B, c = kVK_ANSI_C, e = kVK_ANSI_E, i = kVK_ANSI_I
    static let l = kVK_ANSI_L, m = kVK_ANSI_M, n = kVK_ANSI_N, p = kVK_ANSI_P, s = kVK_ANSI_S
    static let v = kVK_ANSI_V, x = kVK_ANSI_X, z = kVK_ANSI_Z
    static let space = kVK_Space, escape = kVK_Escape, returnKey = kVK_Return, tab = kVK_Tab
    static let delete = kVK_Delete
}
