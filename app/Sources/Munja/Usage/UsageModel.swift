// Ported from Spleen (MIT, David Kim) at commit b324f0c: Sources/Spleen/UsageLimitsModel.swift.
// Changes: no trend history (Spleen's opt-in sampling and its file), no SwiftUI (one
// `onChange` callback instead of @Published), no VoiceOver announcements; Claude comes first;
// each read's duration is kept for the debug log.

import AppKit

typealias UsageFetch = (UsageFetchRequest) -> Void

enum UsageProvider: String, CaseIterable {
    case claude, codex, antigravity

    var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        }
    }

    /// The program that answers: what "not installed" and "signed out" are about.
    var clientName: String { self == .claude ? "Claude Code" : displayName }
}

/// Subscription limits for ⌘U. Main thread only.
///
/// Nothing runs while the view is closed: no timer, no wake observer, no helper. Each
/// opening shows what the last one read, at once, and refreshes every provider on its own
/// off the main thread. Readings stay in memory only: nothing is written.
final class UsageModel {
    struct ProviderState: Equatable {
        var reading: UsageReading?
        /// The latest identity the client reported; `unknown` never replaces a known one.
        var identity: UsageIdentity = .unknown
        var inFlight = false
        var requestID = 0
        var attemptStartedAt: Date?
        var lastAttemptAt: Date?
        var lastFailure: UsageFailure?
        var retryAfter: Date?
    }
    enum Status: Equatable {
        case loading
        case unavailable(UsageFailure, triedAt: Date)
        case checking(lastKnown: Date)
        case checked(Date)
        case lastKnown(Date, UsageFailure)
    }

    private var states: [UsageProvider: ProviderState] = [:]
    let providers: [UsageProvider]
    /// The instant expiry is judged against. It moves on open, arrival, the reset timer and wake.
    private(set) var now: Date
    private(set) var isOpen = false
    private(set) var openingID = 0
    private(set) var fetchCounts: [UsageProvider: Int] = [:]
    private(set) var timerTarget: Date?
    /// How long each provider's last finished read took, in milliseconds.
    private(set) var lastReadMs: [UsageProvider: Double] = [:]
    /// Something shown changed: a state, or `now`.
    var onChange: (() -> Void)?

    private let clock: () -> Date
    private let fetchers: [UsageProvider: UsageFetch]
    private let scheduleTimer: (Date, @escaping () -> Void) -> () -> Void
    private let observeWake: (@escaping () -> Void) -> () -> Void
    private let shutdown: () -> Void
    private var cancelTimer: (() -> Void)?
    private var cancelWake: (() -> Void)?
    private var cancellations: [UsageProvider: HelperCancellation] = [:]

    init(clock: @escaping () -> Date = Date.init,
         fetchers: [UsageProvider: UsageFetch],
         scheduleTimer: @escaping (Date, @escaping () -> Void) -> () -> Void = UsageModel.mainTimer,
         observeWake: @escaping (@escaping () -> Void) -> () -> Void = UsageModel.wakeObserver,
         shutdown: @escaping () -> Void = {}) {
        self.clock = clock; self.fetchers = fetchers; self.scheduleTimer = scheduleTimer
        self.observeWake = observeWake; self.shutdown = shutdown
        providers = UsageProvider.allCases.filter { fetchers[$0] != nil }
        now = clock()
    }

    func state(_ provider: UsageProvider) -> ProviderState { states[provider] ?? ProviderState() }
    private func update(_ provider: UsageProvider, _ change: (inout ProviderState) -> Void) {
        var value = state(provider)
        change(&value)
        guard value != state(provider) else { return }
        states[provider] = value
        onChange?()
    }

    var hasTimer: Bool { cancelTimer != nil }
    var hasWakeObserver: Bool { cancelWake != nil }
    var hasOutstandingWork: Bool { !cancellations.isEmpty }
    var canRefresh: Bool { isOpen && providers.contains { refreshable($0) } }

    func status(_ provider: UsageProvider) -> Status {
        let value = state(provider)
        if let reading = value.reading {
            if value.inFlight { return .checking(lastKnown: reading.checkedAt) }
            if let failure = value.lastFailure { return .lastKnown(reading.checkedAt, failure) }
            return .checked(reading.checkedAt)
        }
        if !value.inFlight, let failure = value.lastFailure, let tried = value.lastAttemptAt {
            return .unavailable(failure, triedAt: tried)
        }
        return .loading
    }

    /// Paints from memory at once; providers refresh independently off the main thread.
    func open() {
        guard !isOpen else { return }
        isOpen = true
        openingID += 1
        now = clock()
        cancelWake = observeWake { [weak self] in self?.reevaluate() }
        for provider in providers { refresh(provider) }
        armTimer()
        onChange?()
    }

    private func refreshable(_ provider: UsageProvider) -> Bool {
        let value = state(provider)
        return !value.inFlight && !(value.retryAfter.map { clock() < $0 } ?? false)
    }

    /// Coalesced: a no-op while that provider is in flight or backing off (manual refresh too).
    func refresh(_ provider: UsageProvider) {
        guard isOpen, refreshable(provider), let fetch = fetchers[provider] else { return }
        let started = clock()
        update(provider) { $0.requestID += 1; $0.inFlight = true; $0.attemptStartedAt = started }
        let value = state(provider), opening = openingID, request = value.requestID
        let token = HelperCancellation()
        cancellations[provider] = token
        fetchCounts[provider, default: 0] += 1
        let t0 = ProcessInfo.processInfo.systemUptime
        fetch(UsageFetchRequest(cancellation: token, cachedOwner: value.reading?.owner) { [weak self] event in
            let ms = (ProcessInfo.processInfo.systemUptime - t0) * 1000
            DispatchQueue.main.async { self?.receive(event, from: provider, opening: opening, request: request, ms: ms) }
        })
    }

    func refreshAll() { for provider in providers { refresh(provider) } }

    /// Previews and tests only: replace a provider's state with invented values.
    func install(_ value: ProviderState, for provider: UsageProvider) {
        states[provider] = value
        onChange?()
    }

    /// Only the current request of the current opening is applied; late answers are ignored.
    private func receive(_ event: UsageEvent, from provider: UsageProvider, opening: Int, request: Int, ms: Double) {
        guard isOpen, opening == openingID, state(provider).requestID == request, state(provider).inFlight else { return }
        switch event {
        case .identity(let observed):
            apply(observed, to: provider)
        case .finished(let result):
            cancellations[provider] = nil
            lastReadMs[provider] = ms
            let attempted = state(provider).attemptStartedAt ?? clock()
            now = clock()
            update(provider) { value in
                value.inFlight = false
                value.lastAttemptAt = attempted
                switch result {
                case .success(var reading):
                    reading.checkedAt = attempted
                    value.reading = reading
                    value.lastFailure = nil; value.retryAfter = nil
                    if case .known = reading.owner.user { value.identity = reading.owner.user }
                case .failure(let problem):
                    // A failed refresh keeps the previous reading and its original timestamp.
                    value.lastFailure = problem.failure == .cancelled ? value.lastFailure : problem.failure
                    value.retryAfter = problem.retryAfter
                    if problem.failure == .signedOut { value.reading = nil; value.identity = .signedOut }
                }
            }
            armTimer()
            // Nothing identifying: the provider, how long, and how it ended.
            let ended: String
            switch result {
            case .success(let reading): ended = "\(reading.windows.count) windows"
            case .failure(let problem): ended = "\(problem.failure)"
            }
            DebugLog.add(String(format: "usage %@: %.0f ms, %@", provider.rawValue, ms, ended))
        }
    }

    /// A confirmed change or sign-out drops that provider's cache at once, even if its usage
    /// read then fails. `unknown` changes nothing.
    private func apply(_ observed: UsageIdentity, to provider: UsageProvider) {
        guard observed != .unknown else { return }
        update(provider) { value in
            if let reading = value.reading, UsageIdentityRules.confirmsChange(cached: reading.owner.user, observed: observed) {
                value.reading = nil
            }
            value.identity = observed
        }
    }

    /// Cancels outstanding work and forgets the opening. Readings stay in memory; nothing is written.
    func close() {
        guard isOpen || cancelTimer != nil || cancelWake != nil || !cancellations.isEmpty else { return }
        isOpen = false
        openingID += 1
        for token in cancellations.values { token.cancel() }
        cancellations = [:]
        for provider in providers { update(provider) { $0.inFlight = false } }
        cancelTimer?(); cancelTimer = nil; timerTarget = nil
        cancelWake?(); cancelWake = nil
    }

    /// Quit: cancel and reap every helper within the helpers' own bound.
    func terminate() { close(); shutdown() }

    /// The countdown, expiry and wake update the display only; they never start a read.
    /// One one-shot timer, armed only while open, targets the next instant at which any
    /// shown "in …" text changes (whole minutes counted back from each reset, the reset
    /// itself included). With no future reset nothing is scheduled.
    private func armTimer() {
        cancelTimer?(); cancelTimer = nil; timerTarget = nil
        guard isOpen else { return }
        let instant = clock()
        let next = providers.compactMap { state($0).reading }.flatMap(\.windows).compactMap(\.resetsAt)
            .compactMap { UsageTimeFormat.nextChange(for: $0, after: instant) }.min()
        guard let next else { return }
        timerTarget = next
        cancelTimer = scheduleTimer(next) { [weak self] in self?.reevaluate() }
    }

    private func reevaluate() {
        guard isOpen else { return }
        now = clock()
        armTimer()
        onChange?()
    }

    static func mainTimer(_ date: Date, _ fire: @escaping () -> Void) -> () -> Void {
        let timer = Timer(fire: date, interval: 0, repeats: false) { _ in fire() }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        return { timer.invalidate() }
    }

    static func wakeObserver(_ handler: @escaping () -> Void) -> () -> Void {
        let center = NSWorkspace.shared.notificationCenter
        let token = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in handler() }
        return { center.removeObserver(token) }
    }
}

extension UsageModel {
    static let codexBundleID = "com.openai.codex"

    /// The installed clients, each on its own lane: one live helper and one pending launch per provider.
    static func live() -> UsageModel {
        let claudeLane = HelperLane(label: "com.davidkim.munja.usage.claude")
        let codexLane = HelperLane(label: "com.davidkim.munja.usage.codex")
        let agyLane = HelperLane(label: "com.davidkim.munja.usage.antigravity")
        let gate = ClaudeUsageGate()
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        return UsageModel(fetchers: [
            .claude: { request in
                ClaudeUsage.fetch(executable: { ClaudeUsage.resolveExecutable(home: home, path: environment["PATH"]) },
                                  workingDirectory: neutralHelperDirectory, environment: environment,
                                  lane: claudeLane, gate: gate, request: request)
            },
            .codex: { request in
                CodexUsage.fetch(executable: {
                    // The Codex app, running or registered, wherever it is installed.
                    let app = NSRunningApplication.runningApplications(withBundleIdentifier: codexBundleID).first?.bundleURL
                        ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: codexBundleID)
                    return CodexUsage.resolveExecutable(application: app, home: home, path: environment["PATH"])
                }, workingDirectory: neutralHelperDirectory, environment: environment, lane: codexLane, request: request)
            },
            .antigravity: { request in
                AntigravityUsage.fetch(executable: { AntigravityUsage.resolveExecutable(home: home, path: environment["PATH"]) },
                                       workingDirectory: neutralHelperDirectory, environment: environment,
                                       lane: agyLane, request: request)
            },
        ], shutdown: {
            let lanes = [claudeLane, codexLane, agyLane]
            for lane in lanes { lane.cancelAll() }
            for lane in lanes { lane.waitUntilIdle(timeout: 1.5) }
        })
    }

    /// An empty directory Munja owns under its caches folder, so no client reads project files.
    static func neutralHelperDirectory() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let directory = caches.appendingPathComponent("com.davidkim.munja", isDirectory: true)
            .appendingPathComponent("usage-helper", isDirectory: true)
        if (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                      attributes: [.posixPermissions: 0o700])) != nil {
            return directory
        }
        return FileManager.default.temporaryDirectory
    }
}
