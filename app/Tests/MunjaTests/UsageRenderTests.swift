import XCTest
import AppKit
@testable import Munja

/// ⌘U drawn offscreen, with made-up readings, in every look: the whole panel
/// (draft, footer, the usage view over them) as a PNG, without the app running.
///
///     MUNJA_USAGE_RENDERS=/some/folder swift test --filter UsageRenderTests
///
/// Without the variable they go to a temporary folder (the test still checks
/// that each scene draws). What a render can't show: the panel's rounded
/// corners and shadow, the card's shadow, and Glass's blur (it is drawn over
/// black, as the control socket's `snapshot` does).
final class UsageRenderTests: XCTestCase {
    private static let zone = TimeZone(identifier: "America/Los_Angeles")!
    private let format = UsageTimeFormat(locale: Locale(identifier: "en_US"), timeZone: UsageRenderTests.zone)
    private let now = Date(timeIntervalSince1970: 1_796_608_920)     // Sun, Dec 6, 2026 at 6:02 PM in Los Angeles

    private func window(_ label: String, left: Double, minutes: Int, inMinutes: Double?) -> UsageWindow {
        UsageWindow(id: label, label: label, usedPercent: 100 - left, resetsAt: inMinutes.map { now.addingTimeInterval($0 * 60) },
                    durationMinutes: minutes)
    }

    private func reading(_ windows: [UsageWindow], minutesAgo: Double = 0) -> UsageReading {
        UsageReading(windows: windows, checkedAt: now.addingTimeInterval(-minutesAgo * 60), owner: UsageOwner(user: .unknown))
    }

    private func claude(session: Double = 84, weekly: Double = 61, sonnet: Double = 92) -> [UsageWindow] {
        [window("5-hour limit", left: session, minutes: 300, inMinutes: 178),
         window("Weekly limit", left: weekly, minutes: 10_080, inMinutes: 2 * 1440 + 238),
         window("Weekly limit · Sonnet", left: sonnet, minutes: 10_080, inMinutes: 2 * 1440 + 238)]
    }

    private func codex(session: Double = 97, weekly: Double = 43) -> [UsageWindow] {
        [window("5-hour limit", left: session, minutes: 300, inMinutes: 262),
         window("Weekly limit", left: weekly, minutes: 10_080, inMinutes: 4 * 1440 + 900)]
    }

    private func antigravity(gemini: Double = 72, others: Double = 100) -> [UsageWindow] {
        [window("Weekly limit · Gemini Models", left: 88, minutes: 10_080, inMinutes: 5 * 1440 + 60),
         window("5-hour limit · Gemini Models", left: gemini, minutes: 300, inMinutes: 95),
         window("Weekly limit · Claude and GPT models", left: 54, minutes: 10_080, inMinutes: 5 * 1440 + 60),
         window("5-hour limit · Claude and GPT models", left: others, minutes: 300, inMinutes: nil)]
    }

    private typealias State = UsageModel.ProviderState
    private typealias Scene = (name: String, states: [UsageProvider: State])

    private var scenes: [Scene] {
        [("fine", [.claude: State(reading: reading(claude())),
                   .codex: State(reading: reading(codex())),
                   .antigravity: State(reading: reading(antigravity()))]),
         // Claude's week is nearly gone, Antigravity's Gemini session is used up, and Codex's
         // five hours ran out a few minutes ago with nothing newer read.
         ("low", [.claude: State(reading: reading(claude(session: 38, weekly: 7, sonnet: 64))),
                  .codex: State(reading: reading([window("5-hour limit", left: 12, minutes: 300, inMinutes: -4),
                                                  window("Weekly limit", left: 43, minutes: 10_080, inMinutes: 4 * 1440 + 900)], minutesAgo: 9),
                                lastAttemptAt: now, lastFailure: .offlineOrEmpty),
                  .antigravity: State(reading: reading(antigravity(gemini: 0)))]),
         // Just opened: Claude shows its last reading while it's asked again, Codex has never
         // been read, Antigravity has answered.
         ("checking", [.claude: State(reading: reading(claude(), minutesAgo: 47), inFlight: true),
                       .codex: State(inFlight: true),
                       .antigravity: State(reading: reading(antigravity()))]),
         ("problems", [.claude: State(reading: reading(claude())),
                       .codex: State(identity: .signedOut, lastAttemptAt: now, lastFailure: .signedOut),
                       .antigravity: State(lastAttemptAt: now, lastFailure: .missingClient)]),
         ("more-problems", [.claude: State(lastAttemptAt: now, lastFailure: .incompatible),
                            .codex: State(lastAttemptAt: now, lastFailure: .noSubscriptionLimits),
                            .antigravity: State(lastAttemptAt: now, lastFailure: .timeout)])]
    }

    private static let draft = """
    The picker's Recent rows should keep their order while Rex's news comes in: right now a row that \
    changes status jumps to the top, and ⌘2 isn't the agent it was a second ago.

    - keep the order from when ⌘J opened
    - only the words on the row change in place
    - a new agent goes to the end of Recent until ⌘J opens again

    Check it with three agents working at once, then send me the diff before you commit.
    """

    /// The panel's whole content at `size` in a look, with ⌘U open on `states`.
    private func panel(_ look: Look, dark: Bool, size: NSSize?, states: [UsageProvider: State], width: CGFloat = 736)
        -> (root: PanelRootView, window: NSWindow) {
        Look.current = look
        let typography = Typography(mono: false, lookID: look.id)
        let editor = TextKit2Editor(typography: typography)
        let root = PanelRootView(editor: editor, typography: typography)
        let first = size ?? NSSize(width: width, height: 160)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: first), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: look.forced ?? (dark ? .darkAqua : .aqua))
        window.contentView = root
        root.setFrameSize(first)
        root.apply(look)
        editor.load(text: UsageRenderTests.draft, selection: NSRange(location: 0, length: 0), attachments: [])
        editor.refreshLook(restyle: true)

        // The footer as the controller sets it while ⌘U is open.
        let left = NSMutableAttributedString()
        for (text, color) in [("→ ", Palette.accent), ("fix picker order", Palette.text), (" · working", Palette.mute), (" · munja", Palette.mute)] {
            left.append(NSAttributedString(string: text, attributes: [.font: ChromeFont.label, .foregroundColor: color]))
        }
        root.footer.set(left: left, right: MunjaController.usageFooter)
        root.setActive(true)

        // Readers that never answer; the scene's states stand in for what they'd say.
        let quiet: [UsageProvider: UsageFetch] = Dictionary(uniqueKeysWithValues: UsageProvider.allCases.map { ($0, { _ in }) })
        let model = UsageModel(clock: { self.now }, fetchers: quiet, scheduleTimer: { _, _ in {} }, observeWake: { _ in {} })
        root.usage.model = model
        root.usage.format = format
        // As the controller does: the panel grows to what the view asks for, keeping its width.
        if size == nil {
            root.usage.onWantsHeight = { [weak root, weak window] h in
                guard let root, let window, h > root.frame.height else { return }
                window.setContentSize(NSSize(width: root.frame.width, height: h))
                root.setFrameSize(NSSize(width: root.frame.width, height: h))
            }
        }
        root.usage.open()
        for provider in model.providers { model.install(states[provider] ?? State(), for: provider) }
        root.layoutSubtreeIfNeeded()
        return (root, window)
    }

    /// The content view as a PNG, over the look's own background (as `munjactl snapshot` does).
    private func png(_ view: NSView) -> Data? {
        guard let content = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        var background: CGColor = NSColor.black.cgColor
        view.effectiveAppearance.performAsCurrentDrawingAppearance { background = Palette.background.cgColor }
        let previous = view.layer?.backgroundColor
        view.layer?.backgroundColor = background
        view.cacheDisplay(in: view.bounds, to: content)
        view.layer?.backgroundColor = previous
        return content.representation(using: .png, properties: [:])
    }

    func testEveryLookDrawsEveryScene() throws {
        _ = NSApplication.shared
        let saved = Look.current
        defer { Look.current = saved }
        let folder = ProcessInfo.processInfo.environment["MUNJA_USAGE_RENDERS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("munja-usage-renders-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        var written = 0
        func save(_ name: String, _ look: Look, dark: Bool, size: NSSize?, states: [UsageProvider: State], width: CGFloat = 736) throws {
            let (root, window) = panel(look, dark: dark, size: size, states: states, width: width)
            defer { root.usage.close(); window.close() }
            let data = try XCTUnwrap(png(root), name)
            XCTAssertGreaterThan(data.count, 2000, name)
            try data.write(to: folder.appendingPathComponent(name + ".png"))
            written += 1
        }

        for look in Look.all {
            for dark in [false, true] where look.forced == nil || (look.forced == .darkAqua) == dark {
                let tag = look.id + (look.forced == nil ? (dark ? "-dark" : "-light") : "")
                // The panel as it grows for ⌘U from its usual 736 × 160.
                for scene in scenes { try save("\(tag)-\(scene.name)", look, dark: dark, size: nil, states: scene.states) }
                let fine = scenes[0].states
                // Where it can't grow (a short screen): tighter rows that scroll.
                try save("\(tag)-fine-736x160", look, dark: dark, size: NSSize(width: 736, height: 160), states: fine)
                // The size Munja first opens at, and a narrow panel: the columns stack.
                try save("\(tag)-fine-560x380", look, dark: dark, size: NSSize(width: 560, height: 380), states: fine)
                try save("\(tag)-fine-narrow", look, dark: dark, size: nil, states: fine, width: 300)
            }
        }
        XCTAssertEqual(written, 4 * (scenes.count + 3))
        print("usage renders: \(written) PNGs in \(folder.path)")
    }

    func testThePanelIsAskedToGrowOnceForAFirstCheck() {
        _ = NSApplication.shared
        let saved = Look.current
        defer { Look.current = saved }
        let (root, window) = panel(.classic, dark: true, size: NSSize(width: 736, height: 160), states: [:])
        defer { root.usage.close(); window.close() }
        var asked: [CGFloat] = []
        root.usage.close()
        root.usage.onWantsHeight = { asked.append($0) }
        root.usage.open()
        XCTAssertEqual(asked.count, 1, "three providers on their first check ask for one height")
        // Two-row answers fit where the faint rows were; a taller one asks for more, once.
        root.usage.model.install(State(reading: reading(codex())), for: .codex)
        XCTAssertEqual(asked.count, 1)
        root.usage.model.install(State(reading: reading(antigravity())), for: .antigravity)
        XCTAssertEqual(asked.count, 2)
        XCTAssertGreaterThan(asked[1], asked[0])
        root.usage.model.install(State(reading: reading(antigravity(gemini: 3))), for: .antigravity)
        XCTAssertEqual(asked.count, 2, "the same rows with new numbers ask for nothing")
    }
}
