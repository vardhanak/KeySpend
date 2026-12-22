import Foundation

/// Values from Info.plist.
enum AppInfo {
    /// The release feed (latest.json) the app checks for new versions, set at
    /// build time. Absent: update checks are off.
    static var updateFeedURL: URL? {
        let value = (Bundle.main.object(forInfoDictionaryKey: "KeySpendUpdateFeedURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.flatMap { $0.isEmpty ? nil : URL(string: $0) }
    }

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
}
