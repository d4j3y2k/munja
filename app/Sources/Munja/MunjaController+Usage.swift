import AppKit
import Carbon.HIToolbox

/// ⌘U: where the Claude, Codex and Antigravity subscriptions stand, over the
/// draft. Esc or ⌘U goes back to the draft as it was; ⌘R asks the clients
/// again. The keyboard stays in Munja, and nothing is read while it's closed.
extension MunjaController {
    static let usageFooter = "⌘R refresh   esc back"

    /// After the save sheet and the picker are installed: ⌘ keys come here first.
    func installUsage() {
        let usage = root.usage
        usage.onCancel = { [weak self] in self?.usageClosed() }
        usage.onWantsHeight = { [weak self] h in self?.growMore(h) }
        let earlier = panel.keyInterceptor
        panel.keyInterceptor = { [weak self] e in
            guard let self else { return false }
            return self.usageKey(e) || (earlier?(e) ?? false)
        }
    }

    func toggleUsage() {
        if root.usage.isOpen { closeUsage() } else { openUsage() }
    }

    func openUsage() {
        guard !root.usage.isOpen, !root.sheet.isOpen else { return }
        // From ⌘J or ⌘P: the panel stays grown, and goes back when this closes.
        if root.picker.isOpen { closePicker(restoreFrame: false) }
        editor.hideBar(animated: false)
        root.usage.open()       // asks for the height it needs (growMore), now and as rows arrive
        root.footer.set(left: nil, right: MunjaController.usageFooter)
    }

    func closeUsage(restoreFrame: Bool = true) {
        guard root.usage.isOpen else { return }
        root.usage.close()
        usageClosed(restoreFrame: restoreFrame)
    }

    func usageClosed(restoreFrame: Bool = true) {
        if restoreFrame { restoreAfterSheet() }
        updateFooter()
        panel.makeFirstResponder(editor.focusView)
    }

    /// Like growForOverlay, and again when more rows arrive than the panel
    /// shows: taller, keeping its top edge. Closing puts back the size from
    /// before the first growth (or the one you dragged it to since).
    func growMore(_ want: CGFloat) {
        guard root.usage.isOpen || root.picker.isOpen else { return }
        let before = frameBeforeSheet
        frameBeforeSheet = nil
        growForOverlay(want)
        if let before { frameBeforeSheet = before }
    }

    /// ⌘U from ⌘J or ⌘P opens it. While it's open: ⌘U closes it, ⌘R refreshes,
    /// ⌘P and ⌘J go over to their lists, ⌘W hides, ⌘⌥T tries the next look
    /// and ⌘⌥L the HUD; no other ⌘ key reaches the draft behind it.
    func usageKey(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection(KeyCommand.relevant)
        guard mods.contains(.command) else { return false }
        let ch = e.charactersIgnoringModifiers?.lowercased() ?? ""
        let code = Int(e.keyCode)
        let plain = mods == .command
        guard root.usage.isOpen else {
            // With nothing open, the key table has ⌘U.
            if plain, ch == "u" || code == kVK_ANSI_U, root.picker.isOpen { openUsage(); return true }
            return false
        }
        if plain, ch == "u" || code == kVK_ANSI_U { closeUsage(); return true }
        if plain, ch == "r" || code == kVK_ANSI_R {
            if !root.usage.refresh() { root.footer.toast("Checking already", seconds: 1.5) }
            return true
        }
        if plain, ch == "p" || code == Keys.p { usageToPicker(.notes); return true }
        if plain, ch == "j" || code == kVK_ANSI_J { sessionsKey(); return true }
        if plain, ch == "w" || code == kVK_ANSI_W { return false }
        if mods == [.command, .option], [kVK_ANSI_T, kVK_ANSI_L].contains(code) { return false }
        return true
    }

    func usageToPicker(_ mode: PickerSheet.Mode) {
        closeUsage(restoreFrame: false)
        openPicker(mode)
        growMore(400)       // openPicker doesn't grow a panel that already grew
    }
}
