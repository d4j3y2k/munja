import XCTest
@testable import Munja

/// One real read of each installed client, as ⌘U does it: no model call, nothing
/// saved by the client, no transcript scan. Skipped unless asked for:
///
///     MUNJA_USAGE_LIVE=1 swift test --filter UsageLiveTests
///
/// It prints how long each provider took, how it ended and the windows it
/// reported (labels, percent left, reset times). Never who is signed in.
final class UsageLiveTests: XCTestCase {
    func testReadEachClientOnce() throws {
        guard ProcessInfo.processInfo.environment["MUNJA_USAGE_LIVE"] == "1" else {
            throw XCTSkip("set MUNJA_USAGE_LIVE=1 to read the real clients")
        }
        let model = UsageModel.live()
        let format = UsageTimeFormat()
        var done = Set<UsageProvider>()
        let all = expectation(description: "every provider answered")
        model.onChange = {
            for provider in model.providers where !done.contains(provider) && !model.state(provider).inFlight
                && model.state(provider).lastAttemptAt != nil {
                done.insert(provider)
                if done.count == model.providers.count { all.fulfill() }
            }
        }
        model.open()
        wait(for: [all], timeout: 25)
        for provider in model.providers {
            let state = model.state(provider)
            let ms = model.lastReadMs[provider].map { String(format: "%.0f ms", $0) } ?? "?"
            let status = UsageText.status(model.status(provider), retryAfter: state.retryAfter, now: model.now, format: format)
            let problem = state.lastFailure.map { " · " + UsageText.reason($0) } ?? ""
            print("usage live: \(provider.rawValue): \(ms) · \(status)\(problem)")
            for window in state.reading?.windows ?? [] {
                let countdown = UsageText.countdown(window, now: model.now, format: format).map { " · " + $0 } ?? ""
                print("usage live:   \(window.label): \(window.percentLeft)% left · \(UsageText.reset(window, now: model.now, format: format))\(countdown)")
            }
        }
        model.terminate()
    }
}
