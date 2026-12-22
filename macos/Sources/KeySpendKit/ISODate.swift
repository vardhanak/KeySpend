import Foundation

/// LiteLLM emits timestamps with six fractional digits and an offset
/// ("2026-11-01T00:00:00+00:00", "2026-10-16T10:00:27.763000+00:00"), and not
/// every deployment agrees on the shape. Try the plausible readings in order
/// rather than failing a whole response over a timestamp.
///
/// Formatters are built per call: `ISO8601DateFormatter` is not `Sendable`,
/// and caching one in a `static let` is a data race under Swift 6. Parsing
/// happens a handful of times per refresh, so the allocation is irrelevant.
public enum ISODate {
    public static func parse(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: raw) { return date }

        // Six-digit fractions ("…:27.763000+00:00") defeat ISO8601DateFormatter,
        // which accepts at most three.
        let micro = DateFormatter()
        micro.locale = Locale(identifier: "en_US_POSIX")
        micro.timeZone = TimeZone(secondsFromGMT: 0)
        micro.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSSXXXXX"
        if let date = micro.date(from: raw) { return date }

        // Trailing "Z" with microseconds.
        micro.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSS'Z'"
        if let date = micro.date(from: raw) { return date }

        // No timezone at all ("2026-11-01T00:00:00", as /team/…/members/me
        // sends it). LiteLLM stores these in UTC, so read them as UTC.
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss.SSSSSS", "yyyy-MM-dd'T'HH:mm:ss.SSS"] {
            micro.dateFormat = format
            if let date = micro.date(from: raw) { return date }
        }
        return nil
    }
}
