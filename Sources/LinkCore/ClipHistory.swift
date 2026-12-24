import Foundation

/// In-memory-only clipboard history shared across Mac and phone copies (never written to disk in plaintext).
/// Beats Apple's single-slot ephemeral Universal Clipboard while never caching concealed/sensitive items.
public final class ClipHistory {
    public struct Entry: Equatable {
        public let text: String
        public let fromPhone: Bool
        public let at: Date
        public init(text: String, fromPhone: Bool, at: Date = Date()) {
            self.text = text; self.fromPhone = fromPhone; self.at = at
        }
        /// Single-line menu preview, capped to keep the menu crisp.
        public var preview: String {
            let one = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let clipped = one.count > 44 ? String(one.prefix(43)) + "…" : one
            return (fromPhone ? "📱 " : "💻 ") + (clipped.isEmpty ? "(whitespace)" : clipped)
        }
    }

    public let maxItems: Int
    public let maxBytes: Int
    private let lock = NSLock()
    private var list: [Entry] = []

    public init(maxItems: Int = 25, maxBytes: Int = 64 * 1024) {
        self.maxItems = maxItems
        self.maxBytes = maxBytes
    }

    public func record(_ text: String, fromPhone: Bool, at: Date = Date()) {
        guard !text.isEmpty, text.utf8.count <= maxBytes else { return }
        lock.withLock {
            list.removeAll { $0.text == text }
            list.insert(Entry(text: text, fromPhone: fromPhone, at: at), at: 0)
            if list.count > maxItems { list.removeLast(list.count - maxItems) }
        }
    }

    public var entries: [Entry] { lock.withLock { list } }
    public func clear() { lock.withLock { list.removeAll() } }
}
