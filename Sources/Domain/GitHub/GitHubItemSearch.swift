import Foundation

/// Pure rule for the live free-text search over the issue/PR list. Keeping the matching here — not
/// in the view — means the list and any future caller share one definition of "does this item
/// match", just like `ConnectionSearch` does for the rail. The function takes plain values (the
/// fields the list searches: an item's title, its number, and its labels) so Domain needn't know
/// the App's presentation `Item` type.
public enum GitHubItemSearch {
    /// Whether `query` matches the item's title, number, or any label as a case- and
    /// diacritic-insensitive substring. The number is searched as `#<n>`, so both `76` and `#76`
    /// match item 76. An empty or whitespace-only query is the unfiltered list, so it matches
    /// everything.
    public static func matches(query: String, title: String, number: Int, labels: [String]) -> Bool {
        Query(query).matches(Haystack(title: title, number: number, labels: labels))
    }

    /// A query prepared once per keystroke and matched against every item's `Haystack` (#159). Matches
    /// exactly what `matches(query:title:number:labels:)` matches.
    public struct Query {
        /// The query without surrounding whitespace, for Foundation's search.
        private let needle: String
        /// The needle's bytes with ASCII letters lowercased, when it is plain ASCII.
        private let foldedASCII: [UInt8]?

        public init(_ raw: String) {
            needle = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            foldedASCII = Field.isPlainASCII(needle) ? needle.utf8.map(Field.lowercased) : nil
        }

        /// An empty or whitespace-only query: the unfiltered list.
        public var isEmpty: Bool { needle.isEmpty }

        /// Whether the item's title, `#number` or any label contains the query, ignoring case and
        /// diacritics.
        public func matches(_ item: Haystack) -> Bool {
            guard !needle.isEmpty else { return true }
            return item.fields.contains { $0.contains(needle, foldedASCII: foldedASCII) }
        }
    }

    /// One item's searchable fields — title, `#number`, labels — prepared once per item (#159).
    public struct Haystack {
        fileprivate let fields: [Field]

        public init(title: String, number: Int, labels: [String]) {
            fields = ([title, "#\(number)"] + labels).map(Field.init)
        }
    }

    /// One searchable field. A plain-ASCII field is matched byte by byte, folding letter case on the
    /// fly: for ASCII text and an ASCII query that is exactly what Foundation's case- and
    /// diacritic-insensitive search answers. Everything else goes to that search itself — including
    /// CR, since CR LF is one grapheme Foundation won't split. (Not to `NSString`'s search: it answers
    /// differently from `String`'s for queries made of combining marks or emoji modifiers.)
    fileprivate struct Field {
        private let text: String
        private let isPlainASCII: Bool

        init(_ text: String) {
            var native = text
            native.makeContiguousUTF8()
            self.text = native
            isPlainASCII = Self.isPlainASCII(native)
        }

        func contains(_ needle: String, foldedASCII: [UInt8]?) -> Bool {
            if isPlainASCII, let foldedASCII,
               let found = text.utf8.withContiguousStorageIfAvailable({ Self.bytes($0, contain: foldedASCII) }) {
                return found
            }
            return text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }

        static func isPlainASCII(_ text: String) -> Bool {
            text.utf8.allSatisfy { $0 < 0x80 && $0 != 0x0D }
        }

        static func lowercased(_ byte: UInt8) -> UInt8 {
            byte &- 0x41 < 26 ? byte | 0x20 : byte
        }

        /// Whether `haystack`, with ASCII letters lowercased, contains `needle` (already lowercased).
        private static func bytes(_ haystack: UnsafeBufferPointer<UInt8>, contain needle: [UInt8]) -> Bool {
            guard let first = needle.first else { return true }
            guard needle.count <= haystack.count else { return false }
            for start in 0...(haystack.count - needle.count) where lowercased(haystack[start]) == first {
                var offset = 1
                while offset < needle.count, lowercased(haystack[start + offset]) == needle[offset] { offset += 1 }
                if offset == needle.count { return true }
            }
            return false
        }
    }
}
