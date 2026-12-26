import Foundation
import XCTest
@testable import tokmon

/// Regression coverage for the wedge observed in the field: one fetch that
/// never returned parked a provider's polling loop for 938s, because every
/// recovery path (loop, menu open, wake, network restore) is gated on the
/// provider's in-flight entry.
///
/// Synchronisation is by signal, not by sleeping long enough: the provider
/// announces each attempt and the collector awaits publications, so a
/// loaded CI runner slows these tests down rather than failing them.
final class RefreshEngineTests: XCTestCase {
    private var directory: URL!
    private var engine: RefreshEngine?

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokmon-engine-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        // start() installs a wake observer, an NWPathMonitor, and a
        // per-provider loop; without this they outlive the test.
        await engine?.stop()
        engine = nil
        try FileManager.default.removeItem(at: directory)
    }

    private func makeEngine(
        providers: [any UsageProvider],
        initial: [String: ProviderSnapshot] = [:],
        fetchDeadline: TimeInterval,
        collector: Collector
    ) -> RefreshEngine {
        let engine = RefreshEngine(
            providers: providers,
            cache: SnapshotCache(directory: directory),
            initial: initial,
            fetchDeadline: fetchDeadline,
            publish: { publication in await collector.append(publication) }
        )
        self.engine = engine
        return engine
    }

    private func makeProvider(id: String) -> ControllableProvider {
        let provider = ControllableProvider(id: id)
        addTeardownBlock {
            // The stub deliberately ignores cancellation while blocked.
            // Always release its continuations, including when a test fails.
            await provider.release()
        }
        return provider
    }

    func testHungFetchIsAbandonedAndTheProviderStillRecovers() async throws {
        let provider = makeProvider(id: "hang")
        let collector = Collector()
        let engine = makeEngine(providers: [provider], fetchDeadline: 0.2, collector: collector)

        await engine.refreshAll(force: true)
        let degraded = try await collector.next()
        XCTAssertFalse(degraded.status.isOK, "the deadline must end the fetch instead of hanging")

        // The slot must be free again: a later refresh has to go through,
        // which is exactly what the wedge prevented.
        await provider.release()
        await engine.refreshAll(force: true)
        let recovered = try await collector.next()
        XCTAssertTrue(recovered.status.isOK, "provider must be reachable after a hung fetch")
        let attempts = await provider.attempts
        XCTAssertGreaterThanOrEqual(attempts, 2)
    }

    /// The polling loop awaits its own in-flight task, so the deadline
    /// must be enforced inside the fetch — not only by the overdue-cancel
    /// in `startRefresh`, which needs an external nudge to fire. Here
    /// `start()` is the only trigger and nothing else touches the engine.
    func testPollingLoopIterationEndsWithoutAnExternalTrigger() async throws {
        let provider = makeProvider(id: "hang")
        let collector = Collector()
        let engine = makeEngine(providers: [provider], fetchDeadline: 0.2, collector: collector)

        await engine.start()

        let published = try await collector.next()
        XCTAssertFalse(published.status.isOK, "the loop must come back from a hung fetch on its own")
    }

    /// `stop()` cancels in-flight work, which surfaces to the fetch as a
    /// failure. Publishing that would hand a callback to an owner that has
    /// already torn down — in tests, one whose temp directory is gone.
    func testStoppedEngineDoesNotPublish() async throws {
        let provider = makeProvider(id: "hang")
        let collector = Collector()
        let engine = makeEngine(providers: [provider], fetchDeadline: 0.2, collector: collector)

        await engine.refreshAll(force: true)
        await engine.stop()

        // Long enough for the deadline to fire and its failure to travel
        // through performFetch.
        try await Task.sleep(for: .seconds(0.5))
        let published = await collector.snapshots
        XCTAssertTrue(published.isEmpty, "a stopped engine must not publish")
    }

    /// A fetch may pass the engine-side lifecycle check and then suspend
    /// while its publication crosses to another actor. Stop during that
    /// suspension must close the destination gate before the callback lands.
    func testStopRejectsPublicationAlreadyAwaitingItsDestination() async throws {
        let provider = makeProvider(id: "fast")
        await provider.release()
        let collector = Collector()
        let release = AsyncGate()
        let entered = expectation(description: "publication entered sink")
        let finished = expectation(description: "publication left sink")
        let engine = RefreshEngine(
            providers: [provider],
            cache: SnapshotCache(directory: directory),
            initial: [:],
            fetchDeadline: 1,
            publish: { publication in
                entered.fulfill()
                await release.wait()
                await collector.append(publication)
                finished.fulfill()
            }
        )
        self.engine = engine

        await engine.refreshAll(force: true)
        await fulfillment(of: [entered], timeout: 5)
        await engine.stop()
        await release.open()
        await fulfillment(of: [finished], timeout: 5)

        let published = await collector.snapshots
        XCTAssertTrue(published.isEmpty, "a queued callback must not apply after stop")
    }

    // Supersession is covered where it is actually observable:
    // `AppStateTests.testStaleSequenceCannotOverwriteANewerSnapshot`.
    // An engine-level test cannot reach it — once a fetch times out,
    // `performFetch` has already returned and its straggler can never
    // publish again, so any such test passes with the guards removed.
    // Verified by stripping every `isCurrent` check in a scratch
    // worktree: two successive attempts at writing one both stayed green.

    func testCachePersistsSuccessesToItsOwnDirectory() async throws {
        let provider = makeProvider(id: "hang")
        await provider.release()
        let collector = Collector()
        let engine = makeEngine(providers: [provider], fetchDeadline: 1, collector: collector)

        await engine.refreshAll(force: true)
        _ = try await collector.next()

        let reloaded = SnapshotCache(directory: directory).load()
        XCTAssertEqual(reloaded["hang"]?.metrics.count, 1)
    }

    /// Field logs showed menu opens firing two more requests within 90s of
    /// a 429, each answered 429 again. Inside the cool-down no path may
    /// reach the provider; once it lapses, the next refresh must.
    func testRateLimitCoolDownBlocksEveryPathUntilItLapses() async throws {
        // Anthropic's usual 429 says "retry now"; one interval must pass.
        let provider = RateLimitedProvider(retryAfter: 0, refreshInterval: 1)
        let collector = Collector()
        let engine = makeEngine(providers: [provider], fetchDeadline: 1, collector: collector)

        await engine.refreshAll(force: true)
        let limited = try await collector.next()
        XCTAssertEqual(limited.status, .rateLimited)

        await engine.menuOpened()
        await engine.refreshAll(force: true)
        // A started fetch runs in its own task; give one the chance to
        // reach the provider before counting, or a broken gate goes unseen.
        try await Task.sleep(for: .seconds(0.3))
        let attemptsInsideWindow = await provider.attempts
        XCTAssertEqual(attemptsInsideWindow, 1, "no fetch may start inside the cool-down")

        try await Task.sleep(for: .seconds(0.9))
        await engine.refreshAll(force: true)
        // The repeat 429 changes nothing on screen, so nothing is published
        // to await; watch the provider instead.
        let giveUp = Date(timeIntervalSinceNow: 5)
        while await provider.attempts < 2, Date() < giveUp {
            try await Task.sleep(for: .seconds(0.01))
        }
        let attemptsAfterWindow = await provider.attempts
        XCTAssertEqual(attemptsAfterWindow, 2, "the cool-down must lift after one polling interval")
    }

    func testRateLimitedFallbackRetainsOriginalSourceTimestamp() async throws {
        let cachedAt = Date(timeIntervalSince1970: 1_000)
        let fallback = testSnapshot(id: "limited", fetchedAt: cachedAt, used: 40)
        let provider = RateLimitedProvider(retryAfter: 1, fallback: { fallback })
        let collector = Collector()
        let engine = makeEngine(providers: [provider], fetchDeadline: 1, collector: collector)

        await engine.refreshAll(force: true)
        let limited = try await collector.next()

        XCTAssertEqual(limited.status, .rateLimited)
        XCTAssertEqual(limited.fetchedAt, cachedAt)
        XCTAssertEqual(limited.metrics, fallback.metrics)
    }

    func testRateLimitedWithoutFallbackRetainsLastGood() async throws {
        let lastGood = testSnapshot(id: "limited", fetchedAt: Date(timeIntervalSince1970: 2_000), used: 60)
        let provider = RateLimitedProvider(retryAfter: 1)
        let collector = Collector()
        let engine = makeEngine(
            providers: [provider],
            initial: ["limited": lastGood],
            fetchDeadline: 1,
            collector: collector
        )

        await engine.refreshAll(force: true)
        let limited = try await collector.next()

        XCTAssertEqual(limited.status, .rateLimited)
        XCTAssertEqual(limited.fetchedAt, lastGood.fetchedAt)
        XCTAssertEqual(limited.metrics, lastGood.metrics)
    }

    func testOlderRateLimitedFallbackDoesNotReplaceNewerLastGood() async throws {
        let newer = testSnapshot(id: "limited", fetchedAt: Date(timeIntervalSince1970: 2_000), used: 70)
        let older = testSnapshot(id: "limited", fetchedAt: Date(timeIntervalSince1970: 1_000), used: 40)
        let provider = RateLimitedProvider(retryAfter: 1, fallback: { older })
        let collector = Collector()
        let engine = makeEngine(
            providers: [provider],
            initial: ["limited": newer],
            fetchDeadline: 1,
            collector: collector
        )

        await engine.refreshAll(force: true)
        let limited = try await collector.next()

        XCTAssertEqual(limited.status, .rateLimited)
        XCTAssertEqual(limited.fetchedAt, newer.fetchedAt)
        XCTAssertEqual(limited.metrics, newer.metrics)
    }

    func testSuccessfulRefreshRecoversNormallyAfterRateLimitedFallback() async throws {
        let cached = testSnapshot(id: "scripted", fetchedAt: Date(timeIntervalSince1970: 1_000), used: 40)
        let live = testSnapshot(id: "scripted", fetchedAt: Date(timeIntervalSince1970: 2_000), used: 20)
        let provider = ScriptedProvider(id: "scripted", refreshInterval: 0.2, outcomes: [
            .rateLimited(retryAfter: 0, fallback: { cached }),
            .success(live),
        ])
        let collector = Collector()
        let engine = makeEngine(providers: [provider], fetchDeadline: 1, collector: collector)

        await engine.refreshAll(force: true)
        let limited = try await collector.next()
        try await Task.sleep(for: .seconds(0.3))
        await engine.refreshAll(force: true)
        let recovered = try await collector.next()

        XCTAssertEqual(limited.status, .rateLimited)
        XCTAssertEqual(limited.fetchedAt, cached.fetchedAt)
        XCTAssertEqual(recovered, live)
    }

    func testFreshPartialFallbackShowsAsCurrentAndStampsTheRowsItOmits() async throws {
        let liveAt = Date(timeIntervalSinceNow: -2_400)
        var live = testSnapshot(id: "limited", fetchedAt: liveAt, used: 26)
        live.metrics.append(UsageMetric(
            id: "extra-credits", label: "Extra credits", kind: .spend,
            used: 3, limit: 50, unit: .usd, window: nil
        ))
        let reportedAt = Date(timeIntervalSinceNow: -10)
        let report = testSnapshot(id: "limited", fetchedAt: reportedAt, used: 60)
        let provider = RateLimitedProvider(retryAfter: 0, fallback: { report })
        let collector = Collector()
        let engine = makeEngine(
            providers: [provider],
            initial: ["limited": live],
            fetchDeadline: 1,
            collector: collector
        )

        await engine.refreshAll(force: true)
        let shown = try await collector.next()

        XCTAssertEqual(shown.status, .ok)
        XCTAssertEqual(shown.fetchedAt, reportedAt)
        XCTAssertEqual(shown.metrics.map(\.id), ["session", "extra-credits"])
        XCTAssertEqual(shown.metrics.map(\.used), [60, 3])
        XCTAssertEqual(shown.metrics.map(\.asOf), [nil, liveAt])
    }

    func testMenuOpenDuringCoolDownRereadsTheLocalReportWithoutARequest() async throws {
        let reports = ReportSequence(used: [40, 45])
        let provider = RateLimitedProvider(retryAfter: 0, fallback: { await reports.next() })
        let collector = Collector()
        let engine = makeEngine(providers: [provider], fetchDeadline: 1, collector: collector)

        await engine.refreshAll(force: true)
        let first = try await collector.next()
        await engine.menuOpened()
        let second = try await collector.next()

        XCTAssertEqual([first, second].map { $0.metrics.first?.used }, [40, 45])
        let attempts = await provider.attempts
        XCTAssertEqual(attempts, 1)
    }

    /// The gauges must keep moving through a long backoff, and must stop
    /// claiming to be current once omp goes quiet — all without a request.
    func testPollingLoopRereadsTheLocalReportUntilItGoesStale() async throws {
        let reports = ReportSequence(used: [40, 45])
        let provider = RateLimitedProvider(
            retryAfter: 60, refreshInterval: 0.5, fallback: { await reports.next() }
        )
        let collector = Collector()
        let engine = makeEngine(providers: [provider], fetchDeadline: 1, collector: collector)

        await engine.start()
        let first = try await collector.next()
        let second = try await collector.next()
        let stale = try await collector.next()

        XCTAssertEqual([first, second, stale].map { $0.metrics.first?.used }, [40, 45, 45])
        XCTAssertEqual([first, second, stale].map(\.status), [.ok, .ok, .rateLimited])
        let attempts = await provider.attempts
        XCTAssertEqual(attempts, 1)
    }

    private func testSnapshot(id: String, fetchedAt: Date, used: Double) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: id,
            fetchedAt: fetchedAt,
            status: .ok,
            metrics: [UsageMetric(
                id: "session", label: "Session", kind: .rateLimitWindow,
                used: used, limit: 100, unit: .percent, window: nil
            )]
        )
    }
}

private struct CollectorTimeout: LocalizedError {
    let seconds: TimeInterval
    var errorDescription: String? { "No snapshot published within \(seconds)s" }
}


/// Awaits publications instead of sleeping for them.
private actor Collector {
    var snapshots: [ProviderSnapshot] = []
    private var consumed = 0

    private var waiter: CheckedContinuation<ProviderSnapshot?, Never>?

    func append(_ publication: RefreshPublication) {
        publication.consume { snapshot, sequence in
            snapshots.append(snapshot)
            if let waiter {
                self.waiter = nil
                consumed += 1
                waiter.resume(returning: snapshot)
            }
        }
    }

    /// The next publication not yet returned by `next()`. Fails fast
    /// rather than hanging the suite: a cancelled task cannot resume a
    /// checked continuation, so the timeout resumes the waiter itself.
    func next(timeout: TimeInterval = 5) async throws -> ProviderSnapshot {
        if consumed < snapshots.count {
            defer { consumed += 1 }
            return snapshots[consumed]
        }
        let deadline = Task { [weak self] in
            try await Task.sleep(for: .seconds(timeout))
            await self?.timeOutWaiter()
        }
        defer { deadline.cancel() }
        guard let snapshot = await withCheckedContinuation({ continuation in
            waiter = continuation
        }) else {
            throw CollectorTimeout(seconds: timeout)
        }
        return snapshot
    }

    private func timeOutWaiter() {
        guard let waiter else { return }
        self.waiter = nil
        waiter.resume(returning: nil)
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

/// Hands out one just-updated report per value, then nothing: omp going quiet.
private actor ReportSequence {
    private var used: [Double]

    init(used: [Double]) {
        self.used = used
    }

    func next() -> ProviderSnapshot? {
        guard !used.isEmpty else { return nil }
        return ProviderSnapshot(
            providerID: "limited",
            fetchedAt: Date(),
            status: .ok,
            metrics: [UsageMetric(
                id: "session", label: "Session", kind: .rateLimitWindow,
                used: used.removeFirst(), limit: 100, unit: .percent, window: nil
            )]
        )
    }
}

private actor RateLimitedProvider: UsageProvider {
    nonisolated let id = "limited"
    nonisolated let descriptor = ProviderDescriptor(displayName: "limited", systemImage: "gauge", menuBarGlyph: "L")
    nonisolated let refreshInterval: TimeInterval
    private let retryAfter: TimeInterval
    private let fallback: ProviderError.LocalReport?
    private(set) var attempts = 0

    init(
        retryAfter: TimeInterval,
        refreshInterval: TimeInterval = 300,
        fallback: ProviderError.LocalReport? = nil
    ) {
        self.retryAfter = retryAfter
        self.refreshInterval = refreshInterval
        self.fallback = fallback
    }

    func fetchSnapshot() async throws -> ProviderSnapshot {
        attempts += 1
        throw ProviderError.rateLimited(retryAfter: retryAfter, fallback: fallback)
    }
}

private actor ScriptedProvider: UsageProvider {
    enum Outcome: Sendable {
        case success(ProviderSnapshot)
        case rateLimited(retryAfter: TimeInterval?, fallback: ProviderError.LocalReport?)
    }

    nonisolated let id: String
    nonisolated let descriptor: ProviderDescriptor
    nonisolated let refreshInterval: TimeInterval
    private var outcomes: [Outcome]

    init(id: String, refreshInterval: TimeInterval, outcomes: [Outcome]) {
        self.refreshInterval = refreshInterval
        self.id = id
        self.descriptor = ProviderDescriptor(displayName: id, systemImage: "gauge", menuBarGlyph: "S")
        self.outcomes = outcomes
    }

    func fetchSnapshot() throws -> ProviderSnapshot {
        let outcome = outcomes.removeFirst()
        switch outcome {
        case .success(let snapshot):
            return snapshot
        case .rateLimited(let retryAfter, let fallback):
            throw ProviderError.rateLimited(retryAfter: retryAfter, fallback: fallback)
        }
    }
}

/// Hangs on a continuation until released, mimicking an operation that
/// does not honor task cancellation. A cooperative stub would not exercise
/// the deadline; the test case's teardown block releases every continuation.
private final class ControllableProvider: UsageProvider, @unchecked Sendable {
    let id: String
    let descriptor: ProviderDescriptor
    let refreshInterval: TimeInterval = 300
    private let state = State()

    var attempts: Int {
        get async { await state.attempts }
    }

    init(id: String) {
        self.id = id
        self.descriptor = ProviderDescriptor(displayName: id, systemImage: "gauge", menuBarGlyph: "H")
    }

    func release() async {
        await state.set(.succeed)
    }

    /// Lets a still-running abandoned attempt finish, as a failure.
    func failOutstanding() async {
        await state.set(.fail)
    }

    func fetchSnapshot() async throws -> ProviderSnapshot {
        let mode = await state.beginAttempt()
        if mode == .fail {
            throw URLError(.cannotConnectToHost)
        }
        return ProviderSnapshot(
            providerID: id,
            fetchedAt: Date(),
            status: .ok,
            metrics: [UsageMetric(
                id: "m", label: "M", kind: .spend,
                used: 1, limit: nil, unit: .usd, window: nil
            )]
        )
    }

    private actor State {
        enum Mode { case hang, succeed, fail }
        var mode: Mode = .hang
        var attempts = 0
        private var waiters: [CheckedContinuation<Mode, Never>] = []

        func set(_ mode: Mode) {
            self.mode = mode
            guard mode != .hang else { return }
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume(returning: mode) }
        }

        func beginAttempt() async -> Mode {
            attempts += 1
            guard mode == .hang else { return mode }
            return await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
    }
}
