import AppKit

/// The boundary around the text editor. The panel, send, storage and notes code
/// talk only to this protocol, so the TextKit 2 view behind it can be replaced
/// (for example by a custom Metal renderer) without touching anything else.
protocol EditorSurface: AnyObject {
    /// The view to embed in the panel.
    var view: NSView { get }
    /// The view that should be first responder while the panel is key.
    var focusView: NSView { get }

    var delegate: EditorSurfaceDelegate? { get set }

    /// The exact text, byte for byte what you typed, with each attachment
    /// chip written out as its file's (escaped) path.
    var text: String { get }
    /// The files of the chips in the draft, so they can be restored on launch.
    var attachmentPaths: [String] { get }
    /// A chip whose file hasn't arrived yet (a promised file still being written).
    var hasPendingAttachments: Bool { get }
    /// No text at all (constant time, unlike `text`).
    var isEmpty: Bool { get }
    var selectedRange: NSRange { get }

    /// Replace everything (not undoable). Used at launch and when opening a note.
    /// Occurrences of `attachments` (file paths, as sent) become chips again.
    func load(text: String, selection: NSRange, attachments: [String])
    func select(_ range: NSRange)
    /// Replace everything through the text view's change path, as one undo
    /// step (⌘Z after a send brings the draft back).
    func replaceAll(with text: String, actionName: String)
    /// The same, with `attachments` (file paths, as sent) shown as chips again.
    func replaceAll(with text: String, attachments: [String], actionName: String)
    /// Put `text` at the caret (over the selection) through the change path,
    /// as one undo step, with `attachments` shown as chips.
    func insert(_ text: String, attachments: [String], actionName: String)
    func scrollToSelection()
    /// The draft's undo stack (shared with whatever registers alongside an edit).
    var undoManager: UndoManager? { get }

    /// Scroll position as a document anchor, so it survives relaunch and resize.
    func scrollAnchor() -> (location: Int, delta: Double)?
    func restoreScroll(location: Int, delta: Double)

    func setTypography(_ t: Typography)
    /// Re-resolve colors after the look changed (caret, selection, styling).
    func refreshLook(restyle: Bool)
    /// ⌘B / ⌘I / ⌘E: wrap the selection in `marker`, or unwrap it.
    func toggleWrap(_ marker: String)
    /// A formatting command (shortcut or format bar): inline styles, links,
    /// headings, lists, quotes, code blocks. Each is one undo step.
    func perform(_ action: FormatAction)
    /// Drawn above everything in the panel: the format bar over a selection.
    var overlay: NSView { get }
    func hideBar(animated: Bool)
    /// Horizontal padding, recomputed by the panel as the width changes.
    func setHorizontalInset(_ x: CGFloat)
}

protocol EditorSurfaceDelegate: AnyObject {
    func editorTextDidChange()
    /// The whole draft is about to be replaced or cleared by typing, a paste,
    /// a delete or a programmatic replaceAll (not by formatting or indenting).
    func editorWillReplaceEverything()
    /// Esc (outside IME composition). `eventTime` is the key event's timestamp.
    func editorRequestsHide(eventTime: CFTimeInterval)
    /// Files or an image are being dragged over the editor (or no longer are).
    func editorDropTargeted(_ targeted: Bool)
    /// Files or an image were dropped and attached.
    func editorDidAcceptDrop()
}
