import Foundation
import XCTest
@testable import tokmon

final class ClaudeSubscriptionProviderTests: XCTestCase {
    func testExtraCreditsShowsZeroUsageAndLimit() throws {
        let usage = try ClaudeSubscriptionProvider.makeDecoder().decode(
            ClaudeSubscriptionProvider.OAuthUsage.self,
            from: Data(#"{"spend":{"used":{"amount_minor":0,"exponent":2},"limit":{"amount_minor":2000,"exponent":2}}}"#.utf8)
        )

        let metric = try XCTUnwrap(ClaudeSubscriptionProvider.metrics(from: usage).last)

        XCTAssertEqual(metric.id, "extra-credits")
        XCTAssertEqual(metric.used, 0)
        XCTAssertEqual(metric.limit, 20)
        XCTAssertEqual(MetricGaugeRow.valueText(for: metric), "$0.00 / $20.00")
    }

    func testExtraCreditsWithoutLimitStillShowsUsage() throws {
        let usage = try ClaudeSubscriptionProvider.makeDecoder().decode(
            ClaudeSubscriptionProvider.OAuthUsage.self,
            from: Data(#"{"spend":{"used":{"amount_minor":1234,"exponent":2}}}"#.utf8)
        )

        let metric = try XCTUnwrap(ClaudeSubscriptionProvider.metrics(from: usage).last)

        XCTAssertEqual(metric.used, 12.34)
        XCTAssertNil(metric.limit)
        XCTAssertEqual(MetricGaugeRow.valueText(for: metric), "$12.34")
    }

    // MARK: - Live-first cache fallback

    func testLive200WinsOverWarmOmpCache() async throws {
        let stale = snapshot(fetchedAt: Date(timeIntervalSince1970: 1), metrics: [
            metric(id: "session", used: 10)
        ])
        let cache = CacheProbe(snapshot: stale)
        let session = makeSession(status: 200, body: """
        {"limits":[{"kind":"session","group":"session","percent":25}],"spend":{"used":{"amount_minor":1234,"exponent":2},"limit":{"amount_minor":2000,"exponent":2}}}
        """)

        let live = try await ClaudeSubscriptionProvider.fetchSnapshot(
            tokens: ["token"],
            session: session,
            cacheSnapshot: { token in cache.snapshot(for: token) }
        )

        let cacheCalls = await cache.calls
        XCTAssertEqual(cacheCalls, 0)
        XCTAssertEqual(live.status, .ok)
        XCTAssertEqual(live.metrics.map(\.id), ["session", "extra-credits"])
        XCTAssertEqual(live.metrics.last?.used, 12.34)
    }

    func test429UsesFreshOmpCacheAsRateLimitedFallback() async {
        let cachedAt = Date(timeIntervalSince1970: 1_000)
        let cached = snapshot(fetchedAt: cachedAt, metrics: [metric(id: "session", used: 40)])
        let cache = CacheProbe(snapshot: cached)

        do {
            _ = try await ClaudeSubscriptionProvider.fetchSnapshot(
                tokens: ["token"],
                session: makeSession(status: 429),
                cacheSnapshot: { token in cache.snapshot(for: token) }
            )
            XCTFail("Expected rate limit")
        } catch ProviderError.rateLimited(let retryAfter, let fallback) {
            XCTAssertNil(retryAfter)
            let report = await fallback?()
            XCTAssertEqual(report, cached)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func test429FallbackIsReadAgainOnEveryCall() async {
        let cache = CacheProbe(snapshot: nil)

        do {
            _ = try await ClaudeSubscriptionProvider.fetchSnapshot(
                tokens: ["token"],
                session: makeSession(status: 429),
                cacheSnapshot: { token in cache.snapshot(for: token) }
            )
            XCTFail("Expected rate limit")
        } catch ProviderError.rateLimited(_, let fallback) {
            let first = await fallback?()
            _ = await fallback?()
            XCTAssertNil(first)
            let cacheCalls = await cache.calls
            XCTAssertEqual(cacheCalls, 2)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private func makeSession(status: Int, body: String = "") -> URLSession {
        StubURLProtocol.response = (status, Data(body.utf8), [:])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func snapshot(fetchedAt: Date, metrics: [UsageMetric]) -> ProviderSnapshot {
        ProviderSnapshot(providerID: "claude-subscription", fetchedAt: fetchedAt, status: .ok, metrics: metrics)
    }

    private func metric(id: String, used: Double) -> UsageMetric {
        UsageMetric(id: id, label: id, kind: .rateLimitWindow, used: used, limit: 100, unit: .percent, window: nil)
    }

    // MARK: - Credential candidate resolution

    private let now = Date(timeIntervalSince1970: 1_786_710_000)

    private func keychainJSON(token: String = "sk-keychain", expiresAtMS: Double?) -> String {
        let expiry = expiresAtMS.map { ",\"expiresAt\":\($0)" } ?? ""
        return #"{"claudeAiOauth":{"accessToken":"\#(token)"\#(expiry)}}"#
    }

    private func ompCredential(token: String = "sk-omp", expiresAt: Date?) -> OmpOAuthCredential {
        OmpOAuthCredential(accessToken: token, accountId: "acct", expiresAt: expiresAt)
    }

    func testKeychainFirstThenOmp() {
        let resolution = ClaudeSubscriptionProvider.resolveTokens(
            keychainJSON: keychainJSON(expiresAtMS: (now.timeIntervalSince1970 + 3600) * 1000),
            omp: ompCredential(expiresAt: now.addingTimeInterval(3600)),
            now: now
        )
        XCTAssertEqual(resolution.tokens, ["sk-keychain", "sk-omp"])
        XCTAssertFalse(resolution.anyExpired)
    }

    func testExpiredKeychainFallsBackToOmp() {
        let resolution = ClaudeSubscriptionProvider.resolveTokens(
            keychainJSON: keychainJSON(expiresAtMS: (now.timeIntervalSince1970 - 60) * 1000),
            omp: ompCredential(expiresAt: now.addingTimeInterval(3600)),
            now: now
        )
        XCTAssertEqual(resolution.tokens, ["sk-omp"])
        XCTAssertTrue(resolution.anyExpired)
    }

    func testAllExpiredSelectsRefreshHintState() {
        let resolution = ClaudeSubscriptionProvider.resolveTokens(
            keychainJSON: keychainJSON(expiresAtMS: (now.timeIntervalSince1970 - 60) * 1000),
            omp: ompCredential(expiresAt: now.addingTimeInterval(-60)),
            now: now
        )
        XCTAssertTrue(resolution.tokens.isEmpty)
        XCTAssertTrue(resolution.anyExpired)
    }

    func testNoCredentialsAnywhere() {
        let resolution = ClaudeSubscriptionProvider.resolveTokens(keychainJSON: nil, omp: nil, now: now)
        XCTAssertTrue(resolution.tokens.isEmpty)
        XCTAssertFalse(resolution.anyExpired)
    }

    func testUndecodableKeychainSkippedWithoutExpiredFlag() {
        let resolution = ClaudeSubscriptionProvider.resolveTokens(
            keychainJSON: "not json",
            omp: ompCredential(expiresAt: nil),
            now: now
        )
        XCTAssertEqual(resolution.tokens, ["sk-omp"])
        XCTAssertFalse(resolution.anyExpired)
    }

    func testIdenticalTokensDeduplicated() {
        let resolution = ClaudeSubscriptionProvider.resolveTokens(
            keychainJSON: keychainJSON(token: "sk-same", expiresAtMS: nil),
            omp: ompCredential(token: "sk-same", expiresAt: nil),
            now: now
        )
        XCTAssertEqual(resolution.tokens, ["sk-same"])
    }

    // MARK: - Retry-After

    func testRetryAfterAcceptsBothRFCForms() {
        XCTAssertEqual(RetryAfter.seconds(from: "120", now: now), 120)
        // 1_786_710_000 is Fri, 14 Aug 2026 12:20:00 GMT.
        XCTAssertEqual(RetryAfter.seconds(from: "Fri, 14 Aug 2026 12:25:00 GMT", now: now), 300)
    }

    func testRetryAfterPastDateMeansNoWaitAndGarbageMeansAbsent() {
        XCTAssertEqual(RetryAfter.seconds(from: "Fri, 14 Aug 2026 12:00:00 GMT", now: now), 0)
        XCTAssertNil(RetryAfter.seconds(from: "soon", now: now))
        XCTAssertNil(RetryAfter.seconds(from: nil, now: now))
    }
}

private final class CacheProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let cachedSnapshot: ProviderSnapshot?
    private var count = 0

    init(snapshot: ProviderSnapshot?) {
        cachedSnapshot = snapshot
    }

    var calls: Int {
        get async {
            lock.withLock { count }
        }
    }

    func snapshot(for _: String) -> ProviderSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return cachedSnapshot
    }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var response: (status: Int, body: Data, headers: [String: String]) = (200, Data(), [:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = Self.response
        let urlResponse = HTTPURLResponse(
            url: request.url!,
            statusCode: response.status,
            httpVersion: "HTTP/1.1",
            headerFields: response.headers
        )!
        client?.urlProtocol(self, didReceive: urlResponse, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
