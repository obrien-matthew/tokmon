import Foundation
import SQLite3
import XCTest
@testable import tokmon

final class OmpUsageCacheTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_786_710_000)
    private var databaseURL: URL!

    override func setUpWithError() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokmon-usage-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databaseURL = directory.appendingPathComponent("agent.db")
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: databaseURL.deletingLastPathComponent())
    }

    private func createDatabase(
        credentials: [(String, String?, Bool)] = [("token-a", "org-a", false)],
        credentialPayloads: [String: String] = [:],
        cache: [(String, String, Int64)] = []
    ) throws {
        var database: OpaquePointer?
        defer { sqlite3_close_v2(database) }
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let database else {
            throw XCTSkip("Cannot create SQLite fixture")
        }
        try execute(database, "PRAGMA journal_mode=WAL")
        try execute(database, "CREATE TABLE auth_credentials (provider TEXT, credential_type TEXT, data TEXT, disabled_cause TEXT)")
        try execute(database, "CREATE TABLE cache (key TEXT PRIMARY KEY, value TEXT, expires_at INTEGER)")
        for (token, org, disabled) in credentials {
            let data = credentialPayloads[token] ?? "{\"access\":\"\(token)\",\"accountId\":\"account-a\",\"email\":\" User@Example.com \",\"orgId\":\"\(org ?? "")\",\"projectId\":\"project-a\",\"enterpriseUrl\":\"HTTPS://Enterprise.Example\"}"
            try insert(database, "INSERT INTO auth_credentials VALUES ('anthropic', 'oauth', ?1, ?2)", values: [data, disabled ? "disabled" : nil])
        }
        for (key, value, expiresAt) in cache {
            try insert(database, "INSERT INTO cache VALUES (?1, ?2, ?3)", values: [key, value, String(expiresAt)])
        }
    }

    private func execute(_ database: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw XCTSkip("Fixture SQL failed") }
    }

    private func insert(_ database: OpaquePointer, _ sql: String, values: [String?]) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw XCTSkip("Fixture prepare failed") }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            if let value {
                guard sqlite3_bind_text(statement, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { throw XCTSkip("Fixture bind failed") }
            } else {
                sqlite3_bind_null(statement, Int32(index + 1))
            }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw XCTSkip("Fixture insert failed") }
    }

    private func identity(org: String = "org-a") -> String {
        "oauth|account:account-a|email:user@example.com|org:\(org)|project:project-a|enterprise:https://enterprise.example"
    }

    private func key(_ baseURL: String = "default", org: String = "org-a") -> String {
        "usage_cache:report:3:anthropic:\(baseURL):\(identity(org: org))"
    }

    private func cacheKey(identity: String, baseURL: String = "default") -> String {
        "usage_cache:report:3:anthropic:\(baseURL):\(identity)"
    }

    private func report(fetchedAt: Double? = nil, expiresAt: Double? = nil, metadata: String? = nil, limits: String? = nil) -> String {
        let fetched = fetchedAt ?? now.timeIntervalSince1970 * 1_000 - 1_000
        let expiry = expiresAt ?? now.timeIntervalSince1970 * 1_000 + 60_000
        let metadata = metadata ?? #"{"accountId":"account-a","email":"user@example.com","orgId":"org-a","projectId":"project-a","enterpriseUrl":"https://enterprise.example","endpoint":"https://api.anthropic.com/api/oauth/usage","source":"usage-api"}"#
        let limits = limits ?? #"[{"id":"anthropic:5h","amount":{"usedFraction":0.25,"unit":"percent"},"window":{"resetsAt":1786713600000}}]"#
        return "{\"expiresAt\":\(expiry),\"value\":{\"provider\":\"anthropic\",\"fetchedAt\":\(fetched),\"metadata\":\(metadata),\"limits\":\(limits)}}"
    }

    func testMatchesExactEnabledTokenAndUsesNormalizedMetrics() throws {
        try createDatabase(cache: [(key(), report(limits: #"[{"id":"anthropic:5h","amount":{"usedFraction":0.25,"unit":"percent"},"window":{"resetsAt":1786713600000}},{"id":"anthropic:7d:fable","amount":{"used":1,"limit":4,"unit":"percent"},"window":{"resetsAt":1787318400000}},{"id":"anthropic:extra","amount":{"used":12.5,"limit":20,"unit":"usd"}}]"#), Int64(now.timeIntervalSince1970 + 60))])

        let snapshot = try XCTUnwrap(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: databaseURL, now: now))
        XCTAssertEqual(snapshot.fetchedAt.timeIntervalSince1970, now.timeIntervalSince1970 - 1)
        XCTAssertEqual(snapshot.status, .ok)
        XCTAssertEqual(snapshot.metrics.map(\.id), ["session", "weekly_scoped-Fable", "extra-credits"])
        XCTAssertEqual(snapshot.metrics[0].used, 25)
        XCTAssertEqual(snapshot.metrics[1].label, "Weekly (Fable)")
        XCTAssertEqual(snapshot.metrics[2].used, 12.5)
        XCTAssertEqual(snapshot.metrics[2].limit, 20)
    }

    func testTokenMismatchDoesNotReuseAnotherAccountsValidCache() throws {
        try createDatabase(credentials: [("token-a", "org-a", false), ("keychain-other", "org-b", false)], cache: [(key(), report(), Int64(now.timeIntervalSince1970 + 60))])
        XCTAssertNil(OmpUsageCache.snapshot(accessToken: "keychain-other", databaseURL: databaseURL, now: now))
    }

    func testOrgAndReportMetadataConflictsAreRejected() throws {
        let badMetadata = #"{"accountId":"account-a","email":"user@example.com","orgId":"org-b","endpoint":"https://api.anthropic.com/api/oauth/usage","source":"usage-api"}"#
        try createDatabase(cache: [(key(), report(metadata: badMetadata), Int64(now.timeIntervalSince1970 + 60))])
        XCTAssertNil(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: databaseURL, now: now))
    }

    func testNewestCanonicalOrDefaultValidReportWins() throws {
        try createDatabase(cache: [
            (key("default"), report(fetchedAt: now.timeIntervalSince1970 * 1_000 - 2_000), Int64(now.timeIntervalSince1970 + 60)),
            (key("https://api.anthropic.com"), report(fetchedAt: now.timeIntervalSince1970 * 1_000 - 1_000), Int64(now.timeIntervalSince1970 + 60)),
        ])
        XCTAssertEqual(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: databaseURL, now: now)?.fetchedAt.timeIntervalSince1970, now.timeIntervalSince1970 - 1)
    }

    func testRejectsStaleRenewedFutureAndExpiredReports() throws {
        let stale = report(fetchedAt: now.timeIntervalSince1970 * 1_000 - 300_001)
        try createDatabase(cache: [(key(), stale, Int64(now.timeIntervalSince1970 + 60))])
        XCTAssertNil(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: databaseURL, now: now))

        try FileManager.default.removeItem(at: databaseURL)
        let future = report(fetchedAt: now.timeIntervalSince1970 * 1_000 + 1)
        try createDatabase(cache: [(key(), future, Int64(now.timeIntervalSince1970 + 60))])
        XCTAssertNil(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: databaseURL, now: now))

        try FileManager.default.removeItem(at: databaseURL)
        try createDatabase(cache: [(key(), report(), Int64(now.timeIntervalSince1970 - 1))])
        XCTAssertNil(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: databaseURL, now: now))

        try FileManager.default.removeItem(at: databaseURL)
        try createDatabase(cache: [(key(), report(expiresAt: now.timeIntervalSince1970 * 1_000), Int64(now.timeIntervalSince1970 + 60))])
        XCTAssertNil(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: databaseURL, now: now))
    }

    func testAcceptsAnyStableAccountEmailOrOrgButRejectsMissingIdentity() throws {
        let emailIdentity = "oauth|email:user@example.com"
        let emailMetadata = #"{"email":"user@example.com","endpoint":"https://api.anthropic.com/api/oauth/usage","source":"usage-api"}"#
        try createDatabase(
            credentialPayloads: ["token-a": #"{"access":"token-a","email":" User@Example.com "}"#],
            cache: [(cacheKey(identity: emailIdentity), report(metadata: emailMetadata), Int64(now.timeIntervalSince1970 + 60))]
        )
        XCTAssertNotNil(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: databaseURL, now: now))

        try FileManager.default.removeItem(at: databaseURL)
        try createDatabase(
            credentialPayloads: ["token-a": #"{"access":"token-a"}"#],
            cache: [(key(), report(), Int64(now.timeIntervalSince1970 + 60))]
        )
        XCTAssertNil(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: databaseURL, now: now))
    }

    func testRejectsUnknownOrWrongUnitLimitsAndPreservesOverage() throws {
        let overage = #"[{"id":"anthropic:5h","amount":{"usedFraction":1.2,"unit":"percent"}}]"#
        try createDatabase(cache: [(key(), report(limits: overage), Int64(now.timeIntervalSince1970 + 60))])
        XCTAssertEqual(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: databaseURL, now: now)?.metrics.first?.used, 120)

        try FileManager.default.removeItem(at: databaseURL)
        let unsupported = #"[{"id":"anthropic:5h","amount":{"usedFraction":0.2,"unit":"usd"}},{"id":"anthropic:future","amount":{"usedFraction":0.2,"unit":"percent"}}]"#
        try createDatabase(cache: [(key(), report(limits: unsupported), Int64(now.timeIntervalSince1970 + 60))])
        XCTAssertNil(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: databaseURL, now: now))
    }

    /// omp leaves the wrapper expired after a header update and carries
    /// scoped and spend rows over from the last full fetch, however old.
    func testHeaderUpdatedReportYieldsOnlySessionAndWeeklyDespiteExpiredWrapper() throws {
        let nowMS = now.timeIntervalSince1970 * 1_000
        let updated = report(
            fetchedAt: nowMS - 1_000,
            expiresAt: nowMS - 60_000,
            metadata: headerMetadata(updatedAt: nowMS - 1_000),
            limits: headerLimits(sessionResetsAt: nowMS + 3_600_000)
        )
        try createDatabase(cache: [(key(), updated, Int64(now.timeIntervalSince1970 + 60))])

        let snapshot = try XCTUnwrap(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: databaseURL, now: now))
        XCTAssertEqual(snapshot.fetchedAt.timeIntervalSince1970, now.timeIntervalSince1970 - 1)
        XCTAssertEqual(snapshot.metrics.map(\.id), ["session", "weekly_all"])
        XCTAssertEqual(snapshot.metrics.map(\.used), [60, 19])
    }

    func testHeaderOnlyReportWithoutAnEndpointIsUsable() throws {
        let nowMS = now.timeIntervalSince1970 * 1_000
        let headerOnly = report(
            expiresAt: nowMS - 1,
            metadata: #"{"accountId":"account-a","email":"user@example.com","orgId":"org-a","source":"ratelimit-headers"}"#,
            limits: headerLimits(sessionResetsAt: nowMS + 3_600_000)
        )
        try createDatabase(cache: [(key(), headerOnly, Int64(now.timeIntervalSince1970 + 60))])
        XCTAssertNotNil(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: databaseURL, now: now))
    }

    func testRejectsHeaderUpdatedReportsThatAreStaleOrMissingACurrentWindow() throws {
        let nowMS = now.timeIntervalSince1970 * 1_000
        let current = headerLimits(sessionResetsAt: nowMS + 3_600_000)
        let rejected = [
            // Older than five minutes, even if the report claims otherwise.
            report(metadata: headerMetadata(updatedAt: nowMS - 300_001), limits: current),
            // Session row predates its own reset: the headers never touched it.
            report(metadata: headerMetadata(updatedAt: nowMS - 1_000), limits: headerLimits(sessionResetsAt: nowMS - 2_000)),
            // No weekly row.
            report(metadata: headerMetadata(updatedAt: nowMS - 1_000)),
        ]
        for value in rejected {
            try createDatabase(cache: [(key(), value, Int64(now.timeIntervalSince1970 + 60))])
            XCTAssertNil(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: databaseURL, now: now))
            try FileManager.default.removeItem(at: databaseURL)
        }
    }

    private func headerMetadata(updatedAt: Double) -> String {
        "{\"accountId\":\"account-a\",\"email\":\"user@example.com\",\"orgId\":\"org-a\",\"endpoint\":\"https://api.anthropic.com/api/oauth/usage\",\"headersUpdatedAt\":\(updatedAt)}"
    }

    private func headerLimits(sessionResetsAt: Double) -> String {
        "[{\"id\":\"anthropic:5h\",\"amount\":{\"usedFraction\":0.6,\"unit\":\"percent\"},\"window\":{\"resetsAt\":\(sessionResetsAt)}},"
            + #"{"id":"anthropic:7d","amount":{"usedFraction":0.19,"unit":"percent"},"window":{"resetsAt":1787318400000}},"#
            + #"{"id":"anthropic:7d:fable","amount":{"usedFraction":0.32,"unit":"percent"}},"#
            + #"{"id":"anthropic:extra","amount":{"used":5,"limit":20,"unit":"usd"}}]"#
    }

    func testRejectsMalformedAndDisabledRowsWithoutWriting() throws {
        try createDatabase(credentials: [("token-a", "org-a", true)], cache: [(key(), "not-json", Int64(now.timeIntervalSince1970 + 60))])
        XCTAssertNil(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: databaseURL, now: now))

        let missing = databaseURL.deletingLastPathComponent().appendingPathComponent("missing.db")
        XCTAssertNil(OmpUsageCache.snapshot(accessToken: "token-a", databaseURL: missing, now: now))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }
}
