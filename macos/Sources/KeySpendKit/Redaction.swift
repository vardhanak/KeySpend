import Foundation

/// Wrapper for secrets. Printing or logging this never reveals the value;
/// the only way out is `.reveal()`, which should happen at the call site of a
/// network request and nowhere else.
public struct Redacted: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let value: String

    public init(_ value: String) { self.value = value }

    public func reveal() -> String { value }

    public var isEmpty: Bool { value.isEmpty }

    public var description: String { "<redacted>" }
    public var debugDescription: String { "<redacted>" }
    /// `dump()` and debuggers look inside a type unless told otherwise.
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Strips things we never want on screen, in a screenshot, or in a log line.
///
/// Provider errors are not written with our privacy in mind: LiteLLM's
/// budget_exceeded message embeds the email address of whoever owns the budget.
public enum Sanitizer {
    private static let patterns: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            // Email addresses.
            ("[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}", "<redacted>"),
            // Anything shaped like an API key.
            ("sk-[A-Za-z0-9._\\-]{3,}", "sk-<redacted>"),
            ("vck_[A-Za-z0-9._\\-]{3,}", "vck_<redacted>"),
            // Signed tokens (JWT), and whatever follows "Bearer" if it has a digit.
            ("eyJ[A-Za-z0-9_\\-]{5,}(?:\\.[A-Za-z0-9_\\-]*)*", "<redacted>"),
            ("\\b([Bb]earer)\\s+(?=\\S*[0-9])[A-Za-z0-9._~+/=\\-]{8,}", "$1 <redacted>"),
            // Long hex blobs (key hashes, tokens).
            ("\\b[A-Fa-f0-9]{24,}\\b", "<redacted>"),
        ]
        return specs.compactMap { pattern, replacement in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, replacement)
        }
    }()

    public static func clean(_ text: String) -> String {
        var output = text
        for (regex, replacement) in patterns {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(
                in: output, range: range, withTemplate: replacement
            )
        }
        return output
    }

    /// Same, and removes `key` itself first: a gateway can use keys of any
    /// shape, and may repeat the one it was sent.
    public static func clean(_ text: String, hiding key: Redacted) -> String {
        clean(hide(key, in: text))
    }

    static func hide(_ key: Redacted, in text: String) -> String {
        key.isEmpty ? text : text.replacingOccurrences(of: key.reveal(), with: "<redacted>")
    }
}
