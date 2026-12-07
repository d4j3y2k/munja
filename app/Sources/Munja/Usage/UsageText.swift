import Foundation

/// What ⌘U says, in Munja's words. Times are formatted as Spleen formats them
/// (UsageTimeFormat: "Tue, Nov 24 at 2:59 PM", "in 2 d 4 h"); the status words
/// are shorter than Spleen's (after its UsageText, commit b324f0c).
enum UsageText {
    /// A window with this much left, or less, is nearly used up: the one place the accent goes.
    static let lowPercent = 20

    /// A problem in a couple of words.
    static func reason(_ failure: UsageFailure) -> String {
        switch failure {
        case .missingClient: return "not installed"
        case .signedOut: return "signed out"
        case .noSubscriptionLimits: return "no subscription limits"
        case .offlineOrEmpty: return "couldn’t reach"
        case .timeout: return "too slow"
        case .incompatible: return "needs an update"
        case .accountChanged: return "account changed"
        case .cancelled: return "stopped"
        }
    }

    /// One more line under a problem that has no reading to show: what it means, or what to do.
    static func hint(_ failure: UsageFailure, provider: UsageProvider) -> String {
        let client = provider.clientName
        switch failure {
        case .missingClient:
            return provider == .antigravity ? "The agy command isn’t on this Mac" : "\(client) isn’t on this Mac"
        case .signedOut: return "Sign in to \(client), then ⌘R"
        case .noSubscriptionLimits: return "This sign-in isn’t on a subscription"
        case .offlineOrEmpty: return "No limits came back · ⌘R tries again"
        case .timeout: return "\(client) didn’t answer in time · ⌘R tries again"
        case .incompatible: return "This version of \(client) can’t report its limits here"
        case .accountChanged: return "⌘R checks the account signed in now"
        case .cancelled: return "⌘R checks again"
        }
    }

    /// Under the provider's name: when it was checked, and whether it's checking now.
    static func status(_ status: UsageModel.Status, retryAfter: Date?, now: Date, format: UsageTimeFormat) -> String {
        var text: String
        switch status {
        case .loading: text = "checking…"
        case .unavailable(_, let tried): text = "tried \(format.time(tried))"
        case .checking(let checked): text = "checked \(format.time(checked)) · checking…"
        case .checked(let checked): text = "checked \(format.time(checked))"
        case .lastKnown(let checked, let failure): text = "checked \(format.time(checked)) · \(reason(failure))"
        }
        if let retryAfter, retryAfter > now { text += " · try again after \(format.time(retryAfter))" }
        return text
    }

    /// "resets Tue, Nov 24 at 2:59 PM"; an expired row says when the reset passed.
    static func reset(_ window: UsageWindow, now: Date, format: UsageTimeFormat) -> String {
        guard let date = window.resetsAt else { return "no reset time" }
        if window.isExpired(at: now) { return "reset passed \(format.reset(date, now: now))" }
        return "resets \(format.reset(date, now: now))"
    }

    /// "in 2 d 4 h" beside a future reset; nothing for an expired or unknown one.
    static func countdown(_ window: UsageWindow, now: Date, format: UsageTimeFormat) -> String? {
        guard let date = window.resetsAt, !window.isExpired(at: now) else { return nil }
        return format.relative(to: date, now: now)
    }

    /// A window's label in two parts: its length ("Weekly limit") and what it's for
    /// ("Sonnet", "Gemini Models"), which the providers put before or after it.
    static func parts(_ window: UsageWindow) -> (title: String, scope: String?) {
        let title = UsageLabels.duration(minutes: window.durationMinutes)
        let label = window.label, dot = " · "
        if label.hasPrefix(title + dot) { return (title, String(label.dropFirst(title.count + dot.count))) }
        if label.hasSuffix(dot + title) { return (title, String(label.dropLast(title.count + dot.count))) }
        return (label, nil)
    }

    /// "Codex, weekly limit, 84 percent left, resets Tuesday, November 24 at 2:59 PM, in 2 days 4 hours"
    static func spoken(_ window: UsageWindow, provider: UsageProvider, now: Date, format: UsageTimeFormat) -> String {
        let label = window.label.replacingOccurrences(of: " · ", with: ", ")
        let name = label.prefix(1).lowercased() + label.dropFirst()
        if window.isExpired(at: now) {
            let passed = window.resetsAt.map { ", reset passed \(format.reset($0, now: now, spoken: true))" } ?? ", reset passed"
            return "\(provider.displayName), \(name)\(passed), waiting for a new reading, was \(window.percentLeft) percent left"
        }
        let reset = window.resetsAt.map { "resets \(format.reset($0, now: now, spoken: true)), \(format.relative(to: $0, now: now, spoken: true))" }
            ?? "reset time unavailable"
        return "\(provider.displayName), \(name), \(window.percentLeft) percent left, \(reset)"
    }
}
