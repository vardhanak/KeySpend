import Foundation

/// The small JSON file published with each release (see packaging/release.sh):
///
///     {"version": "0.2.0",
///      "url": "https://…/KeySpend-0.2.0.zip",
///      "notes": "Faster refresh"}
public struct UpdateInfo: Codable, Sendable, Hashable {
    public let version: String
    public let url: URL?
    public let notes: String?

    public init(version: String, url: URL? = nil, notes: String? = nil) {
        self.version = version
        self.url = url
        self.notes = notes
    }
}

/// Notices when a newer release exists. It never downloads or installs
/// anything: updating stays `brew upgrade` (or a manual download).
public enum UpdateCheck {
    /// Command users run to update; shown with a copy button.
    public static let brewCommand = "brew update && brew upgrade --cask keyspend"

    /// Compares dotted versions numerically: "0.10.0" is newer than "0.9.2",
    /// and "1.2" equals "1.2.0". Non-numeric parts count as 0.
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            v.trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                .split(separator: ".")
                .map { Int($0.prefix { $0.isNumber }) ?? 0 }
        }
        let a = parts(candidate), b = parts(current)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// Fetches the feed; nil on any failure. An update check must never
    /// surface an error to someone who just wants to see their budget.
    public static func fetch(feed: URL, session: URLSession) async -> UpdateInfo? {
        var request = URLRequest(url: feed)
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        guard let info = try? JSONDecoder().decode(UpdateInfo.self, from: data) else { return nil }
        // Opened by a click, so nothing but a web address.
        return info.url?.scheme?.lowercased() == "https" ? info : UpdateInfo(version: info.version, notes: info.notes)
    }

    public enum Outcome: Sendable, Equatable {
        case upToDate
        case available(UpdateInfo)
        /// The feed couldn't be read; says nothing about being up to date.
        case failed
    }

    public static func check(feed: URL, current: String, session: URLSession) async -> Outcome {
        guard let info = await fetch(feed: feed, session: session) else { return .failed }
        return isNewer(info.version, than: current) ? .available(info) : .upToDate
    }

    /// The newer release, if `feed` lists one beyond `current`.
    public static func available(feed: URL, current: String, session: URLSession) async -> UpdateInfo? {
        if case .available(let info) = await check(feed: feed, current: current, session: session) {
            return info
        }
        return nil
    }
}
