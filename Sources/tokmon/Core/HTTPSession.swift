import Foundation

/// The session every provider fetches through.
///
/// `URLSession.shared` defaults `timeoutIntervalForResource` to 604800 —
/// seven days — so a connection that half-dies across a sleep/wake or a
/// DNS blackhole hangs effectively forever. Observed in the wild: single
/// requests outstanding for 939s and 1061s, which parked the provider's
/// whole polling loop.
///
/// These gauges are polled every 5 minutes and nothing downstream cares
/// about a missed cycle, so failing fast is strictly better than waiting:
/// the next tick retries.
enum HTTPSession {
    static let shared: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // No response body within 15s means the far end is gone.
        configuration.timeoutIntervalForRequest = 15
        // Hard ceiling on one fetch, including redirects and retries.
        configuration.timeoutIntervalForResource = 30
        // Fail now rather than parking the request until connectivity
        // returns; the polling loop is the retry mechanism.
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()
}

/// RFC 9110 Retry-After: either delta-seconds or an HTTP-date.
enum RetryAfter {
    private static let httpDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    /// Seconds to wait, never negative; nil when absent or unparseable.
    static func seconds(from value: String?, now: Date = Date()) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = TimeInterval(value) {
            return max(seconds, 0)
        }
        guard let date = httpDate.date(from: value) else { return nil }
        return max(date.timeIntervalSince(now), 0)
    }
}
