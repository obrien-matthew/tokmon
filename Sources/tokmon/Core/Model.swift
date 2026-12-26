import Foundation

// The "narrow waist": every provider compiles its data source into these
// types, and the UI renders them blindly. No provider-specific fields may
// be added here — a provider needing richer display emits more metrics.

enum MetricKind: String, Codable, Sendable {
    /// A window that refills on a clock (5h session, weekly). Only this
    /// kind is eligible for the menu bar title.
    case rateLimitWindow
    /// Money spent against a budget, spend cap, or prepaid balance.
    case spend
    /// A non-monetary allowance (tokens, requests) with no clock window.
    case quota
}

enum MetricUnit: String, Codable, Sendable {
    case percent
    case usd
    case credits
    case tokens
    case requests
}

struct MetricWindow: Codable, Sendable, Equatable {
    var duration: TimeInterval?
    var resetsAt: Date?
}

struct UsageMetric: Codable, Sendable, Equatable, Identifiable {
    /// Stable within a provider only; cross-provider keys must combine
    /// this with the provider ID.
    var id: String
    var label: String
    var kind: MetricKind
    var used: Double
    /// Convention: for `.percent` metrics this is always 100.
    /// nil means an open-ended counter: no bar, no color escalation,
    /// never eligible for the menu bar title.
    var limit: Double?
    var unit: MetricUnit
    var window: MetricWindow?
    /// When this value was read, if older than its snapshot's `fetchedAt`.
    /// Set on rows a partial update could not refresh.
    var asOf: Date? = nil

    var fraction: Double? {
        guard let limit, limit > 0 else { return nil }
        return min(max(used / limit, 0), 1)
    }
}

enum ProviderStatus: Codable, Sendable, Equatable {
    case ok
    case authRequired(hint: String)
    /// The upstream answered 429 and the cached metrics are older than one
    /// polling interval; the loop retries on its own.
    case rateLimited
    case error(message: String)

    var isOK: Bool {
        if case .ok = self { return true }
        return false
    }
}

struct ProviderSnapshot: Codable, Sendable, Equatable {
    var providerID: String
    var fetchedAt: Date
    var status: ProviderStatus
    var metrics: [UsageMetric]

    /// Applies a newer report that may cover only some metrics. Rows it
    /// omits keep their value and are stamped with the time they were read.
    func updated(with newer: ProviderSnapshot) -> ProviderSnapshot {
        var incoming = newer.metrics
        let merged = metrics.map { metric in
            if let index = incoming.firstIndex(where: { $0.id == metric.id }) {
                return incoming.remove(at: index)
            }
            var kept = metric
            kept.asOf = metric.asOf ?? fetchedAt
            return kept
        }
        return ProviderSnapshot(
            providerID: providerID,
            fetchedAt: newer.fetchedAt,
            status: newer.status,
            metrics: merged + incoming
        )
    }
}

struct ProviderDescriptor: Sendable, Equatable {
    var displayName: String
    var systemImage: String
    /// Single character identifying the provider in the menu bar rows.
    /// Both Claude and Codex start with C, so these are hand-picked.
    var menuBarGlyph: String
}

enum ProviderError: Error {
    /// Reads a provider-owned report from this machine, never the network.
    typealias LocalReport = @Sendable () async -> ProviderSnapshot?

    case authRequired(hint: String)
    /// HTTP 429. `retryAfter` is the server's Retry-After, when it sent one.
    /// `fallback` is re-read for as long as the provider stays throttled; it
    /// may cover only some metrics and never counts as a successful refresh.
    case rateLimited(retryAfter: TimeInterval?, fallback: LocalReport? = nil)
}

protocol UsageProvider: Sendable {
    var id: String { get }
    var descriptor: ProviderDescriptor { get }
    var refreshInterval: TimeInterval { get }
    /// Whether the provider runs before the user has expressed a preference.
    /// Dev/mock providers override this to false.
    var enabledByDefault: Bool { get }
    func fetchSnapshot() async throws -> ProviderSnapshot
}

extension UsageProvider {
    var enabledByDefault: Bool { true }
}
