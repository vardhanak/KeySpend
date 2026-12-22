import Foundation
#if canImport(AppKit)
import AppKit
#endif

/// The rules behind the editor's API key field, kept out of the view so they
/// can be tested: what the field shows, and which key Show/Copy act on.
public enum KeyField {
    /// "sk-…wxyz": enough to recognise a key, never enough to use it. Keys
    /// too short to mask safely show only dots.
    public static func masked(_ raw: String) -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.count >= 12 else { return key.isEmpty ? "" : "••••" }
        let head = key.hasPrefix("sk-") ? "sk-" : String(key.prefix(3))
        return "\(head)…\(key.suffix(4))"
    }

    /// True for text with an API key in it. Names and server addresses are
    /// saved in a plain file, so a key pasted into the wrong field must not
    /// be accepted there.
    public static func containsKey(_ text: String, typedKey: String = "") -> Bool {
        let key = typedKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.count >= 12, text.contains(key) { return true }
        return text.range(of: "(sk-|vck_)[A-Za-z0-9_-]{16,}", options: .regularExpression) != nil
    }

    /// The key Show/Copy act on: what's typed if anything (a replacement in
    /// progress), otherwise the saved key. Nil when there's neither.
    public static func activeKey(typed: String, saved: String?) -> String? {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        guard let s = saved?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    /// Placeholder of the empty field: the saved key (masked, or in full
    /// while revealed), or a prompt when there's no saved key.
    public static func placeholder(saved: String?, revealed: Bool, isNew: Bool) -> String {
        guard let s = saved?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
            return isNew ? "Paste your API key" : "No saved key. Paste one"
        }
        return revealed ? s : masked(s)
    }

    #if canImport(AppKit)
    /// Marker clipboard managers (Raycast, Maccy, Paste, 1Password…) honour
    /// to keep an item out of their history.
    public static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    public static let clearAfter: TimeInterval = 60

    /// Copies `key`, marked concealed and for this Mac only (otherwise
    /// Handoff offers it to the user's other Apple devices), and returns the
    /// change count so the caller can clear it later only if it's still ours.
    @discardableResult
    public static func copy(_ key: String, to board: NSPasteboard = .general) -> Int {
        board.prepareForNewContents(with: .currentHostOnly)
        board.setString(key, forType: .string)
        board.setString("", forType: concealedType)
        return board.changeCount
    }

    /// Clears the pasteboard if nothing was copied since (`changeCount`
    /// unchanged), so something the user copied later is never wiped.
    @discardableResult
    public static func clearIfUnchanged(_ changeCount: Int, on board: NSPasteboard = .general) -> Bool {
        guard board.changeCount == changeCount else { return false }
        board.clearContents()
        return true
    }
    #endif
}
