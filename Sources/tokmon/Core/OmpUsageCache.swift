import Foundation
import SQLite3

/// Read-only reader for omp's short-lived Anthropic usage-report cache.
///
/// Cache entries are only reused for the exact OAuth access token that owns
/// them. Any schema, identity, or freshness ambiguity yields nothing.
///
/// Between full fetches omp folds the rate-limit headers of ordinary Claude
/// responses into the cached report. That bumps the report's timestamp but
/// refreshes only the rows the headers carry, so those reports contribute
/// the session and weekly windows and nothing else.
enum OmpUsageCache {
    private static let provider = "anthropic"
    private static let usageEndpoint = "https://api.anthropic.com/api/oauth/usage"
    private static let cachePrefix = "usage_cache:report:3:anthropic:"
    private static let headerSource = "ratelimit-headers"
    private static let headerLimitIDs: Set<String> = ["anthropic:5h", "anthropic:7d"]
    private static let maximumAge: TimeInterval = 300

    static func snapshot(
        accessToken: String,
        databaseURL: URL = OmpCredentialStore.defaultDatabaseURL,
        now: Date = Date()
    ) -> ProviderSnapshot? {
        guard !accessToken.isEmpty,
              let database = openDatabase(at: databaseURL)
        else { return nil }
        defer { sqlite3_close_v2(database) }
        guard let identity = credentialIdentity(for: accessToken, database: database) else { return nil }

        let baseKeys = [
            "\(cachePrefix)https://api.anthropic.com:\(identity.key)",
            "\(cachePrefix)default:\(identity.key)",
        ]
        let nowMilliseconds = now.timeIntervalSince1970 * 1_000
        let nowSeconds = Int64(now.timeIntervalSince1970)
        let entries = baseKeys.compactMap { key in
            cachedReport(
                key: key,
                database: database,
                identity: identity,
                nowMilliseconds: nowMilliseconds,
                nowSeconds: nowSeconds
            )
        }
        guard let newest = entries.max(by: { $0.fetchedAt < $1.fetchedAt }) else { return nil }

        let age = now.timeIntervalSince1970 - newest.fetchedAt / 1_000
        Diag.claude.log("usage source=omp-cache age=\(age, privacy: .public)s")
        return ProviderSnapshot(
            providerID: "claude-subscription",
            fetchedAt: Date(timeIntervalSince1970: newest.fetchedAt / 1_000),
            status: .ok,
            metrics: newest.metrics
        )
    }

    private struct CredentialIdentity {
        let accountID: String?
        let email: String?
        let orgID: String?
        let projectID: String?
        let enterpriseURL: String?

        var key: String {
            var parts = ["oauth"]
            if let accountID { parts.append("account:\(accountID)") }
            if let email { parts.append("email:\(email)") }
            if let orgID { parts.append("org:\(orgID)") }
            if let projectID { parts.append("project:\(projectID)") }
            if let enterpriseURL { parts.append("enterprise:\(enterpriseURL)") }
            return parts.joined(separator: "|")
        }
    }

    private struct CredentialData: Decodable {
        let access: String?
        let accountId: String?
        let email: String?
        let orgId: String?
        let projectId: String?
        let enterpriseUrl: String?
    }

    private static func credentialIdentity(for accessToken: String, database: OpaquePointer) -> CredentialIdentity? {
        let sql = """
        SELECT data FROM auth_credentials
        WHERE provider = ?1 AND credential_type = 'oauth' AND disabled_cause IS NULL
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_text(statement, 1, provider, -1, transient) == SQLITE_OK else { return nil }

        var identity: CredentialIdentity?
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let text = sqlite3_column_text(statement, 0),
                  let row = try? JSONDecoder().decode(CredentialData.self, from: Data(String(cString: text).utf8)),
                  row.access == accessToken
            else { continue }
            let candidate = CredentialIdentity(
                accountID: stable(row.accountId),
                email: stable(row.email)?.lowercased(),
                orgID: stable(row.orgId),
                projectID: stable(row.projectId),
                enterpriseURL: stable(row.enterpriseUrl)?.lowercased()
            )
            guard candidate.accountID != nil || candidate.email != nil || candidate.orgID != nil else { continue }
            // A duplicated token with incompatible identities is not safe to
            // attribute; avoid choosing one based on incidental row order.
            if let identity, identity.key != candidate.key { return nil }
            identity = candidate
        }
        return identity
    }

    private struct CacheWrapper: Decodable {
        let value: Report?
        let expiresAt: Double?
    }

    private struct Report: Decodable {
        let provider: String?
        let fetchedAt: Double?
        let limits: [Limit]?
        let metadata: Metadata?
    }

    private struct Metadata: Decodable {
        let accountId: String?
        let email: String?
        let orgId: String?
        let projectId: String?
        let enterpriseUrl: String?
        let endpoint: String?
        let source: String?
        let headersUpdatedAt: Double?
    }

    private struct Limit: Decodable {
        struct Amount: Decodable {
            let used: Double?
            let limit: Double?
            let usedFraction: Double?
            let remainingFraction: Double?
            let unit: String?
        }
        struct Window: Decodable { let resetsAt: Double? }
        let id: String?
        let amount: Amount?
        let window: Window?
    }

    private struct CachedReport {
        let fetchedAt: Double
        let metrics: [UsageMetric]
    }

    private static func cachedReport(
        key: String,
        database: OpaquePointer,
        identity: CredentialIdentity,
        nowMilliseconds: Double,
        nowSeconds: Int64
    ) -> CachedReport? {
        let sql = "SELECT value, expires_at FROM cache WHERE key = ?1"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_text(statement, 1, key, -1, transient) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW,
              let valueText = sqlite3_column_text(statement, 0),
              sqlite3_column_type(statement, 1) != SQLITE_NULL
        else { return nil }

        let sqliteExpiry = sqlite3_column_int64(statement, 1)
        guard sqliteExpiry > nowSeconds,
              let wrapper = try? JSONDecoder().decode(CacheWrapper.self, from: Data(String(cString: valueText).utf8)),
              let report = wrapper.value,
              report.provider == provider,
              let metadata = report.metadata,
              metadataMatches(metadata, identity: identity),
              let updatedAt = metadata.headersUpdatedAt ?? report.fetchedAt,
              updatedAt.isFinite, updatedAt > 0,
              updatedAt <= nowMilliseconds,
              nowMilliseconds - updatedAt <= maximumAge * 1_000,
              var limits = report.limits
        else { return nil }

        if metadata.source == headerSource || metadata.headersUpdatedAt != nil {
            // The wrapper expiry belongs to the last full fetch and is
            // normally past by now; the age check above bounds these rows.
            // A window that reset before the update was not in the headers.
            limits = limits.filter { limit in
                guard let id = limit.id, headerLimitIDs.contains(id) else { return false }
                return limit.window?.resetsAt.map { $0 > updatedAt } ?? true
            }
            guard limits.count == headerLimitIDs.count else { return nil }
        } else {
            guard let expiresAt = wrapper.expiresAt, expiresAt.isFinite, expiresAt > nowMilliseconds
            else { return nil }
        }

        let mappedMetrics = limits.map(metric(from:))
        guard !mappedMetrics.isEmpty, mappedMetrics.allSatisfy({ $0 != nil }) else { return nil }
        return CachedReport(fetchedAt: updatedAt, metrics: mappedMetrics.compactMap { $0 })
    }

    private static func metadataMatches(_ metadata: Metadata, identity: CredentialIdentity) -> Bool {
        // A report built from headers alone never names an endpoint.
        guard metadata.endpoint == usageEndpoint
                || (metadata.endpoint == nil && metadata.source == headerSource)
        else { return false }
        if let accountID = identity.accountID,
           let reported = stable(metadata.accountId),
           reported != accountID { return false }
        if let email = identity.email,
           let reported = stable(metadata.email)?.lowercased(),
           reported != email { return false }
        if let orgID = identity.orgID,
           let reported = stable(metadata.orgId),
           reported != orgID { return false }
        if let projectID = identity.projectID,
           let reported = stable(metadata.projectId),
           reported != projectID { return false }
        if let enterpriseURL = identity.enterpriseURL,
           let reported = stable(metadata.enterpriseUrl)?.lowercased(),
           reported != enterpriseURL { return false }
        return true
    }

    private static func metric(from limit: Limit) -> UsageMetric? {
        guard let id = limit.id, let amount = limit.amount else { return nil }
        switch id {
        case "anthropic:5h":
            guard amount.unit == "percent", let fraction = usedFraction(amount) else { return nil }
            return percentMetric(id: "session", label: "Session", fraction: fraction, duration: 18_000, resetsAt: limit.window?.resetsAt)
        case "anthropic:7d":
            guard amount.unit == "percent", let fraction = usedFraction(amount) else { return nil }
            return percentMetric(id: "weekly_all", label: "Weekly", fraction: fraction, duration: 604_800, resetsAt: limit.window?.resetsAt)
        case let scoped where scoped.hasPrefix("anthropic:7d:"):
            guard amount.unit == "percent", let fraction = usedFraction(amount) else { return nil }
            let tier = String(scoped.dropFirst("anthropic:7d:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tier.isEmpty else { return nil }
            let displayTier = tier.capitalized
            return percentMetric(id: "weekly_scoped-\(displayTier)", label: "Weekly (\(displayTier))", fraction: fraction, duration: 604_800, resetsAt: limit.window?.resetsAt)
        case "anthropic:extra":
            guard amount.unit == "usd",
                  let used = validNonnegative(amount.used)
            else { return nil }
            if let limit = amount.limit {
                guard let validLimit = validNonnegative(limit) else { return nil }
                return UsageMetric(id: "extra-credits", label: "Extra credits", kind: .spend, used: used, limit: validLimit, unit: .usd, window: nil)
            }
            return UsageMetric(id: "extra-credits", label: "Extra credits", kind: .spend, used: used, limit: nil, unit: .usd, window: nil)
        default:
            return nil
        }
    }

    private static func percentMetric(id: String, label: String, fraction: Double, duration: TimeInterval, resetsAt: Double?) -> UsageMetric {
        UsageMetric(
            id: id, label: label, kind: .rateLimitWindow, used: fraction * 100, limit: 100, unit: .percent,
            window: MetricWindow(duration: duration, resetsAt: resetsAt.map { Date(timeIntervalSince1970: $0 / 1_000) })
        )
    }

    private static func usedFraction(_ amount: Limit.Amount) -> Double? {
        if let fraction = validUsageFraction(amount.usedFraction) { return fraction }
        if let used = amount.used, let limit = amount.limit, limit > 0 {
            return validUsageFraction(used / limit)
        }
        if let remaining = validFraction(amount.remainingFraction) { return 1 - remaining }
        return nil
    }

    private static func validUsageFraction(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }

    private static func validFraction(_ value: Double?) -> Double? {
        guard let value, value.isFinite, (0...1).contains(value) else { return nil }
        return value
    }

    private static func validNonnegative(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }

    private static func stable(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func openDatabase(at url: URL) -> OpaquePointer? {
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else {
            sqlite3_close_v2(database)
            return nil
        }
        return database
    }
}
