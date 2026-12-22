import Foundation

/// Where the app keeps its files: Application Support/KeySpend.
public enum AppFolder {
    public static var url: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("KeySpend", isDirectory: true)
    }
}
