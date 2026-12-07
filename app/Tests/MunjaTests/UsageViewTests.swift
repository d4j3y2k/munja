import XCTest
@testable import Munja

/// ⌘U's words, columns and model. Every value here is invented.
final class UsageViewTests: XCTestCase {
    private let format = UsageTimeFormat(locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "America/Los_Angeles")!)
    private let now = Date(timeIntervalSince1970: 1_796_608_920)     // Sun, Dec 6, 2026 at 6:02 PM in Los Angeles
    private func plain(_ text: String) -> String { text.replacingOccurrences(of: "\u{202F}", with: " ") }

    private func window(_ label: String, used: Double, minutes: Int?, inMinutes: Double?) -> UsageWindow {
        UsageWindow(id: label, label: label, usedPercent: used, resetsAt: inMinutes.map { now.addingTimeInterval($0 * 60) },
                    durationMinutes: minutes)
    }

    func testProblemsAreShortWords() {
        let words: [UsageFailure: String] = [.missingClient: "not installed", .signedOut: "signed out",
                                             .noSubscriptionLimits: "no subscription limits", .offlineOrEmpty: "couldn’t reach",
                                             .timeout: "too slow"]
        for (failure, text) in words { XCTAssertEqual(UsageText.reason(failure), text) }
        XCTAssertEqual(UsageText.hint(.signedOut, provider: .claude), "Sign in to Claude Code, then ⌘R")
        XCTAssertEqual(UsageText.hint(.missingClient, provider: .codex), "Codex isn’t on this Mac")
    }

    func testStatusSaysWhenItWasCheckedAndWhetherItIsCheckingNow() {
        let checked = now.addingTimeInterval(-120)
        func status(_ s: UsageModel.Status) -> String { plain(UsageText.status(s, retryAfter: nil, now: now, format: format)) }
        XCTAssertEqual(status(.loading), "checking…")
        XCTAssertEqual(status(.checked(checked)), "checked 6:00 PM")
        XCTAssertEqual(status(.checking(lastKnown: checked)), "checked 6:00 PM · checking…")
        XCTAssertEqual(status(.lastKnown(checked, .offlineOrEmpty)), "checked 6:00 PM · couldn’t reach")
        XCTAssertEqual(status(.unavailable(.signedOut, triedAt: now)), "tried 6:02 PM")
    }

    func testResetAndCountdownFollowSpleensFormat() {
        let weekly = window("Weekly limit", used: 16, minutes: 10_080, inMinutes: 2 * 1440 + 4 * 60 + 3)
        XCTAssertEqual(plain(UsageText.reset(weekly, now: now, format: format)), "resets Tue, Dec 8 at 10:05 PM")
        XCTAssertEqual(UsageText.countdown(weekly, now: now, format: format), "in 2 d 4 h")
        let session = window("5-hour limit", used: 16, minutes: 300, inMinutes: 130)
        XCTAssertEqual(UsageText.countdown(session, now: now, format: format), "in 2 h 10 min")
        let passed = window("5-hour limit", used: 16, minutes: 300, inMinutes: -5)
        XCTAssertNil(UsageText.countdown(passed, now: now, format: format))
        XCTAssertTrue(UsageText.reset(passed, now: now, format: format).hasPrefix("reset passed "))
        XCTAssertEqual(UsageText.reset(window("Weekly limit", used: 0, minutes: 10_080, inMinutes: nil), now: now, format: format), "no reset time")
    }

    func testLabelsSplitIntoLengthAndScope() {
        func parts(_ label: String, _ minutes: Int?) -> [String?] {
            let p = UsageText.parts(window(label, used: 1, minutes: minutes, inMinutes: 5))
            return [p.title, p.scope]
        }
        XCTAssertEqual(parts("Weekly limit", 10_080), ["Weekly limit", nil])
        XCTAssertEqual(parts("Weekly limit · Sonnet", 10_080), ["Weekly limit", "Sonnet"])                       // Claude
        XCTAssertEqual(parts("5-hour limit · Gemini Models", 300), ["5-hour limit", "Gemini Models"])            // Antigravity
        XCTAssertEqual(parts("Fixture Model · Weekly limit", 10_080), ["Weekly limit", "Fixture Model"])         // Codex
        XCTAssertEqual(parts("Something else", nil), ["Something else", nil])
    }

    private func column(_ windows: [UsageWindow], provider: UsageProvider = .claude) -> UsageBoard.Column {
        let reading = UsageReading(windows: windows, checkedAt: now, owner: UsageOwner(user: .unknown))
        return UsageBoard.Column(provider: provider, state: UsageModel.ProviderState(reading: reading), status: .checked(now),
                                 now: now, format: format)
    }

    func testAScopeWithOneWindowStaysOnItsRow() {
        let c = column([window("5-hour limit", used: 10, minutes: 300, inMinutes: 100),
                        window("Weekly limit", used: 30, minutes: 10_080, inMinutes: 3000),
                        window("Weekly limit · Sonnet", used: 85, minutes: 10_080, inMinutes: 3000)])
        XCTAssertEqual(c.sections.count, 1)
        XCTAssertNil(c.sections[0].header)
        XCTAssertEqual(c.sections[0].rows.map(\.title), ["5-hour limit", "Weekly limit", "Weekly limit"])
        XCTAssertEqual(c.sections[0].rows.map(\.scope), ["", "", "Sonnet"])
        XCTAssertEqual(c.sections[0].rows.map(\.low), [false, false, true], "15% left is nearly used up")
        XCTAssertEqual(c.sections[0].rows.map(\.soon), [true, false, false])
    }

    func testGroupsWithSeveralWindowsGetTheirNameOnceAndTheShorterWindowFirst() {
        let c = column([window("Weekly limit · Gemini Models", used: 2, minutes: 10_080, inMinutes: 3000),
                        window("5-hour limit · Gemini Models", used: 83, minutes: 300, inMinutes: 100),
                        window("Weekly limit · Claude and GPT models", used: 100, minutes: 10_080, inMinutes: 3000),
                        window("5-hour limit · Claude and GPT models", used: 0, minutes: 300, inMinutes: nil)], provider: .antigravity)
        XCTAssertEqual(c.sections.map(\.header), ["Gemini Models", "Claude and GPT models"])
        XCTAssertEqual(c.sections.map { $0.rows.map(\.title) }, [["5-hour limit", "Weekly limit"], ["5-hour limit", "Weekly limit"]])
        XCTAssertEqual(c.sections.map { $0.rows.map(\.percentLeft) }, [[17, 98], [100, 0]])
    }

    func testExpiredProblemAndFirstCheckColumns() {
        let expired = column([window("5-hour limit", used: 95, minutes: 300, inMinutes: -1)])
        XCTAssertEqual(expired.sections[0].rows[0].expired, true)
        XCTAssertEqual(expired.sections[0].rows[0].low, false, "an expired window isn't an alarm")
        let out = UsageBoard.Column(provider: .codex, state: UsageModel.ProviderState(), status: .unavailable(.signedOut, triedAt: now),
                                    now: now, format: format)
        XCTAssertEqual(out.note?.title, "Signed out")
        XCTAssertTrue(out.sections.isEmpty)
        XCTAssertFalse(out.pending)
        let first = UsageBoard.Column(provider: .codex, state: UsageModel.ProviderState(inFlight: true), status: .loading, now: now, format: format)
        XCTAssertTrue(first.pending)
        XCTAssertNil(first.note)
    }

    func testColumnsSitSideBySideWhenWideAndStackWhenNarrow() {
        let c = column([window("5-hour limit", used: 10, minutes: 300, inMinutes: 100), window("Weekly limit", used: 30, minutes: 10_080, inMinutes: 3000)])
        let wide = UsageBoard.height([c, c, c], width: 720, compact: false)
        let narrow = UsageBoard.height([c, c, c], width: 244, compact: false)
        XCTAssertTrue(UsageBoard.sideBySide(3, width: 720))
        XCTAssertFalse(UsageBoard.sideBySide(3, width: 244))
        XCTAssertEqual(narrow, wide * 3, accuracy: 1)
        XCTAssertLessThan(UsageBoard.height([c, c, c], width: 720, compact: true), wide)
    }

    // MARK: The model: nothing is read while it's closed

    private final class Fetches {
        var requests: [UsageProvider: [UsageFetchRequest]] = [:]
        var fetchers: [UsageProvider: UsageFetch] {
            Dictionary(uniqueKeysWithValues: UsageProvider.allCases.map { provider in
                (provider, { [unowned self] request in self.requests[provider, default: []].append(request) })
            })
        }
    }

    /// Answers reach the model on the main queue: wait for what's queued there now.
    private func spin() {
        let turned = expectation(description: "the main queue ran")
        DispatchQueue.main.async { turned.fulfill() }
        wait(for: [turned], timeout: 2)
    }

    func testOpeningReadsEachProviderOnceAndClosingStopsThem() {
        let fetches = Fetches()
        let model = UsageModel(clock: { self.now }, fetchers: fetches.fetchers, scheduleTimer: { _, _ in {} }, observeWake: { _ in {} })
        XCTAssertEqual(model.providers, [.claude, .codex, .antigravity])
        XCTAssertTrue(fetches.requests.isEmpty, "nothing is read before it opens")
        model.refreshAll()
        XCTAssertTrue(fetches.requests.isEmpty, "⌘R does nothing while it's closed")

        model.open()
        XCTAssertEqual(fetches.requests.mapValues(\.count), [.claude: 1, .codex: 1, .antigravity: 1])
        XCTAssertEqual(model.status(.claude), .loading)
        model.refreshAll()
        XCTAssertEqual(fetches.requests[.claude]?.count, 1, "a provider being asked isn't asked again")

        // Each provider's answer lands on its own.
        let reading = UsageReading(windows: [window("Weekly limit", used: 40, minutes: 10_080, inMinutes: 3000)],
                                   checkedAt: now, owner: UsageOwner(user: .unknown))
        fetches.requests[.claude]![0].emit(.finished(.success(reading)))
        fetches.requests[.codex]![0].emit(.finished(.failure(UsageProblem(.signedOut))))
        spin()
        XCTAssertEqual(model.status(.claude), .checked(now))
        XCTAssertEqual(model.status(.codex), .unavailable(.signedOut, triedAt: now))
        XCTAssertEqual(model.status(.antigravity), .loading)

        model.close()
        XCTAssertTrue(fetches.requests[.antigravity]![0].cancellation.isCancelled, "a read still out is stopped")
        XCTAssertFalse(model.hasOutstandingWork)
        XCTAssertFalse(model.hasTimer)

        // The next opening shows the last reading at once, and says it's checking.
        model.open()
        XCTAssertEqual(model.status(.claude), .checking(lastKnown: now))
        XCTAssertEqual(model.state(.claude).reading?.windows.first?.percentLeft, 60)
        fetches.requests[.claude]![1].emit(.finished(.failure(UsageProblem(.timeout))))
        spin()
        XCTAssertEqual(model.status(.claude), .lastKnown(now, .timeout), "a failed refresh keeps the last reading")
        model.close()
    }
}
