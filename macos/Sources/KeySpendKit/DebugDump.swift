import Foundation

/// Opt-in capture of gateway responses for diagnosing parsing problems.
///
/// Off unless the `KeySpend/debug` folder exists in Application Support.
/// Delete the folder to turn it off.
/// Anything that looks like a secret or personal detail is replaced before it
/// touches disk; the Authorization header is never part of what is written.
public enum DebugDump {
    public static var directory: URL? {
        AppFolder.url?.appendingPathComponent("debug", isDirectory: true)
    }

    public static var isEnabled: Bool {
        guard let directory else { return false }
        return FileManager.default.fileExists(atPath: directory.path)
    }

    private static let scrubbedKeys = ["key", "token", "secret", "password", "email", "metadata"]

    static func write(path: String, status: Int, response: URLResponse, body: Data, hiding key: Redacted, elapsed: TimeInterval) {
        guard isEnabled, let dir = directory else { return }
        let body = Data(Sanitizer.hide(key, in: String(decoding: body, as: UTF8.self)).utf8)

        var headers: [String: String] = [:]
        if let http = response as? HTTPURLResponse {
            for (name, value) in http.allHeaderFields {
                let n = "\(name)".lowercased()
                if n.contains("ratelimit") || n == "retry-after" { headers[n] = "\(value)" }
            }
        }
        let parsed = (try? JSONSerialization.jsonObject(with: body)).map(scrub)
            ?? Sanitizer.clean(String(decoding: body.prefix(400), as: UTF8.self))
        let record: [String: Any] = [
            "path": path, "status": status, "headers": headers, "body": parsed,
            "elapsed_ms": Int(elapsed * 1000), "bytes": body.count,
        ]
        guard let out = try? JSONSerialization.data(
            withJSONObject: record, options: [.prettyPrinted, .sortedKeys]
        ) else { return }
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let name = "\(stamp)-\(path.replacingOccurrences(of: "/", with: "_")).json"
        try? out.write(to: dir.appendingPathComponent(name), options: .atomic)
    }

    /// Public for the self-test.
    public static func scrub(_ value: Any) -> Any {
        switch value {
        case let dict as [String: Any]:
            var copy: [String: Any] = [:]
            for (k, v) in dict {
                let lowered = k.lowercased()
                let sensitive = scrubbedKeys.contains { lowered.contains($0) }
                    && !lowered.hasSuffix("_limit") && lowered != "keys"
                copy[k] = sensitive ? "<redacted>" : scrub(v)
            }
            return copy
        case let array as [Any]:
            return array.map(scrub)
        case let string as String:
            return string.contains("@") ? "<redacted>" : Sanitizer.clean(string)
        default:
            return value
        }
    }
}
