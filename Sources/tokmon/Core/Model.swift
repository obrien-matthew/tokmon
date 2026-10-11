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

    var fraction: Double? {
        guard let limit, limit > 0 else { return nil }
        return min(max(used / limit, 0), 1)
    }
}

enum ProviderStatus: Codable, Sendable, Equatable {
    case ok
    case authRequired(hint: String)
    /// The upstream answered 429; cached metrics are shown until the
    /// cool-down ends and the polling loop retries on its own.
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
}

struct ProviderDescriptor: Sendable, Equatable {
    var displayName: String
    var systemImage: String
    /// Single character identifying the provider in the menu bar rows.
    /// Both Claude and Codex start with C, so these are hand-picked.
    var menuBarGlyph: String
}

enum ProviderError: Error {
    case authRequired(hint: String)
    /// HTTP 429. `retryAfter` is the server's Retry-After, when it sent one;
    /// `fallback` is an optional fresh, provider-owned snapshot to display
    /// degraded without treating it as a successful refresh.
    case rateLimited(retryAfter: TimeInterval?, fallback: ProviderSnapshot? = nil)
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
