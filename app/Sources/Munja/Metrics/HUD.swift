import AppKit

/// The latency HUD (⌘⌥L). A separate click-through window, so refreshing it
/// never dirties the editor's frame. It redraws 4× a second only while shown.
final class HUDController {
    private let panel: NSPanel
    private let label: NSTextField
    private var timer: Timer?
    private(set) var isVisible = false
    var contentView: NSView? { panel.contentView }

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 470, height: 200),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let bg = NSView()
        bg.wantsLayer = true
        bg.layer?.backgroundColor = NSColor(srgbRed: 0.035, green: 0.04, blue: 0.047, alpha: 0.92).cgColor
        bg.layer?.cornerRadius = 10
        bg.layer?.borderWidth = 1
        bg.layer?.borderColor = NSColor(white: 1, alpha: 0.08).cgColor
        panel.contentView = bg

        label = NSTextField(labelWithString: "")
        label.maximumNumberOfLines = 0
        label.isSelectable = false
        bg.addSubview(label)
    }

    func setVisible(_ visible: Bool, on screen: NSScreen?) {
        isVisible = visible
        if visible {
            refresh()
            place(on: screen)
            panel.orderFrontRegardless()
            timer?.invalidate()
            let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.refresh() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else {
            timer?.invalidate()
            timer = nil
            panel.orderOut(nil)
        }
    }

    func place(on screen: NSScreen?) {
        guard let vf = (screen ?? NSScreen.main)?.visibleFrame else { return }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: vf.minX + 14, y: vf.minY + 14))
        _ = size
    }

    private func refresh() {
        let m = Metrics.shared
        let period = m.refreshPeriod * 1000
        let hz = 1000 / period

        let text = NSMutableAttributedString()
        let ps = NSMutableParagraphStyle()
        ps.tabStops = [128, 186, 244, 302, 350].map { NSTextTab(textAlignment: .right, location: $0 + 40) }
            + [NSTextTab(textAlignment: .left, location: 402)]
        ps.lineSpacing = 2
        func add(_ s: String, _ color: NSColor, bold: Bool = false) {
            text.append(NSAttributedString(string: s, attributes: [
                .font: bold ? ChromeFont.hudBold : ChromeFont.hud,
                .foregroundColor: color, .paragraphStyle: ps]))
        }
        let fg = NSColor(srgbRed: 0.84, green: 0.85, blue: 0.88, alpha: 1)
        let muted = NSColor(srgbRed: 0.5, green: 0.52, blue: 0.56, alpha: 1)
        let good = NSColor(srgbRed: 0.37, green: 0.76, blue: 0.49, alpha: 1)
        let warn = NSColor(srgbRed: 0.89, green: 0.65, blue: 0.29, alpha: 1)
        let bad = NSColor(srgbRed: 0.97, green: 0.44, blue: 0.44, alpha: 1)

        add("MUNJA LATENCY  ms", muted, bold: true)
        add("\tlast\tp50\tp95\tmax\tn\n", muted)
        for metric in Metric.allCases {
            let s = m.summary(metric)
            // Work that must fit in one 120 Hz frame vs. end-to-end intervals
            // that include waiting for the display.
            let goodLimit: Double, warnLimit: Double
            switch metric {
            case .keyHandler, .keyToCommit, .dragFrame, .resizeFrame, .pickSearch:
                goodLimit = m.designBudgetMs; warnLimit = period
            default:
                goodLimit = period; warnLimit = 2 * period
            }
            let dotColor: NSColor
            if let s { dotColor = s.p95 <= goodLimit ? good : (s.p95 <= warnLimit ? warn : bad) } else { dotColor = muted }
            add("● ", dotColor)
            add(metric.label.padding(toLength: 15, withPad: " ", startingAt: 0), s == nil ? muted : fg)
            if let s {
                add(String(format: "\t%.2f\t%.2f\t%.2f\t%.2f\t%d", s.last, s.p50, s.p95, s.max, s.n), fg)
                if [.dragFrame, .resizeFrame, .keyHandler, .pickSearch].contains(metric), s.overBudget > 0 {
                    add("\t\(s.overBudget) over", warn)
                }
                add("\n", fg)
            } else {
                add("\t–\t–\t–\t–\t0\n", muted)
            }
        }
        add(String(format: "%.0f Hz display · frame %.1f ms · budget %.1f ms (120 Hz)", hz, period, m.designBudgetMs), muted)
        if m.textKit1Fallback { add("\nTEXTKIT 1 FALLBACK", bad, bold: true) }

        label.attributedStringValue = text
        let size = label.sizeThatFits(NSSize(width: 600, height: 1000))
        label.frame = NSRect(x: 12, y: 9, width: ceil(size.width), height: ceil(size.height))
        let frameSize = NSSize(width: ceil(size.width) + 24, height: ceil(size.height) + 18)
        if panel.frame.size != frameSize {
            panel.setContentSize(frameSize)
        }
    }
}
