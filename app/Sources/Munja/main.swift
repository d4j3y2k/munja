import AppKit

// Munja is an accessory app (LSUIElement): no Dock icon, never the active app.
// The panel is non-activating, so whatever you were typing in stays frontmost.
let app = NSApplication.shared
let appDelegate = AppDelegate()
app.delegate = appDelegate
app.setActivationPolicy(.accessory)
app.run()
