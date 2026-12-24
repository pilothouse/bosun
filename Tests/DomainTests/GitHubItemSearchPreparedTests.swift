import XCTest
@testable import Domain

/// The list search prepares the query once per keystroke and each item's fields once per list (#159),
/// instead of trimming the query, building a field array and running a diacritic-insensitive search
/// for every item on every keystroke. These tests pin that a prepared match answers exactly what
/// the one-shot rule always answered — including the Unicode corners where a naive fold would not —
/// and print how long a keystroke takes at the item counts the issue measured.
final class GitHubItemSearchPreparedTests: XCTestCase {

    /// The one-shot rule as it was before #159, kept verbatim as the oracle.
    private static func reference(_ query: String, _ title: String, _ number: Int, _ labels: [String]) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return true }
        let fields = [title, "#\(number)"] + labels
        return fields.contains {
            $0.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    private static func prepared(_ query: String, _ title: String, _ number: Int, _ labels: [String]) -> Bool {
        GitHubItemSearch.Query(query).matches(GitHubItemSearch.Haystack(title: title, number: number, labels: labels))
    }

    // MARK: the prepared API

    func testAnEmptyOrBlankQueryIsEmptyAndMatchesEverything() {
        for raw in ["", "   ", "\n\t "] {
            let query = GitHubItemSearch.Query(raw)
            XCTAssertTrue(query.isEmpty, "\(raw.debugDescription) is no query")
            XCTAssertTrue(query.matches(GitHubItemSearch.Haystack(title: "", number: 0, labels: [])))
        }
    }

    func testAQueryWithTextIsNotEmpty() {
        XCTAssertFalse(GitHubItemSearch.Query(" bug ").isEmpty)
    }

    func testOneQueryMatchesAcrossManyItems() {
        let query = GitHubItemSearch.Query("CRASH")
        let items = [GitHubItemSearch.Haystack(title: "Fix crash on launch", number: 1, labels: []),
                     GitHubItemSearch.Haystack(title: "Docs", number: 2, labels: ["crash-report"]),
                     GitHubItemSearch.Haystack(title: "Docs", number: 3, labels: ["docs"])]
        XCTAssertEqual(items.map(query.matches), [true, true, false])
    }

    func testTheOneShotRuleAndAPreparedMatchAgree() {
        XCTAssertEqual(GitHubItemSearch.matches(query: "#76", title: "x", number: 76, labels: []),
                       Self.prepared("#76", "x", 76, []))
    }

    // MARK: equivalence with the one-shot rule

    /// Fields and queries where Foundation's search differs from a simple fold: Turkish dotted and
    /// dotless i, ß vs ss, the ﬁ ligature, the Kelvin sign, composed vs decomposed accents, emoji
    /// (ZWJ sequences, skin tones, flags), Devanagari spacing marks and Arabic prefix marks that join
    /// a grapheme with their neighbor, CRLF (one grapheme), Greek final sigma, CJK, NUL and DEL.
    private static let trickyFields = [
        "İstanbul", "ISTANBUL", "ıstanbul", "Straße", "STRASSE", "ﬁle", "file", "\u{212A}elvin", "kelvin",
        "Café", "Cafe\u{301}", "cafe", "naïve", "NAÏVE", "👩‍💻 dev", "👍🏽 ok", "🇩🇪 de", "🚀", "क्षः", "xःy",
        "x\u{0600}y", "a\r\nb", "a\rb", "a\nb", "ΣΊΣΥΦΟΣ", "σίσυφος", "日本語のテキスト", "a\u{0}b", "a\u{7F}b",
        "Fix crash", "fix-crash", "[WIP] Ünïcödé", "", " ", "#12", "priority: P2"
    ]
    private static let trickyQueries = [
        "i", "I", "İ", "ı", "is", "ist", "ss", "ß", "s", "fi", "ﬁ", "k", "K", "\u{212A}", "e", "é", "E\u{301}",
        "cafe", "café", "ï", "👩", "💻", "👩‍💻", "👍", "🏽", "🇩", "x", "y", "ः", "\u{0600}", "\r", "\n", "a\r\nb",
        "\r\n", "σ", "ς", "Σ", "日本", "テ", "\u{0}", "\u{7F}", "a", "b", "fix", "FIX C", "#1", "#12", "12",
        " p2", "p2 ", "-", "[", "ü", "Ü", "u"
    ]

    func testTrickyUnicodeAgreesWithTheOneShotRule() {
        for title in Self.trickyFields {
            for query in Self.trickyQueries {
                XCTAssertEqual(Self.prepared(query, title, 12, []), Self.reference(query, title, 12, []),
                               "query \(query.debugDescription) in title \(title.debugDescription)")
                XCTAssertEqual(Self.prepared(query, "", 3, ["x", title]), Self.reference(query, "", 3, ["x", title]),
                               "query \(query.debugDescription) in label \(title.debugDescription)")
            }
        }
    }

    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }
    }

    func testRandomStringsAgreeWithTheOneShotRule() {
        var rng = SeededGenerator(state: 159)
        let alphabet: [String] = ["a", "B", "c", "S", "s", "ß", "i", "İ", "ı", "é", "e", "\u{301}", "ﬁ", "f", "#", "1",
                                  " ", "-", "\r", "\n", "\u{0903}", "👩", "\u{200D}", "💻", "🏽", "Σ", "ς", "日", "\u{0}"]
        func randomString(_ maxLength: Int) -> String {
            (0..<Int.random(in: 0...maxLength, using: &rng)).map { _ in alphabet.randomElement(using: &rng)! }.joined()
        }
        for _ in 0..<20_000 {
            let title = randomString(10), label = randomString(6), query = randomString(3)
            let number = Int.random(in: 0...200, using: &rng)
            XCTAssertEqual(Self.prepared(query, title, number, [label]),
                           Self.reference(query, title, number, [label]),
                           "query \(query.debugDescription) title \(title.debugDescription) "
                           + "label \(label.debugDescription)")
        }
    }

    // MARK: timing (printed for the issue's table; bounds are generous so a slow CI box never flakes)

    private func measureKeystrokes(_ count: Int, bound: TimeInterval) {
        var rng = SeededGenerator(state: 76)
        let words = ["Fix", "crash", "when", "opening", "settings", "Add", "support", "dark", "mode", "search",
                     "Refactor", "network", "layer", "Update", "CI", "field"]
        // About one title in seven carries a non-ASCII word (an accent, an emoji, a dash), as real lists do.
        let unicodeWords = ["Café", "naïve", "🚀", "—"]
        let items = (0..<count).map { index in
            var title = (0..<Int.random(in: 3...10, using: &rng)).map { _ in words.randomElement(using: &rng)! }
            if index % 7 == 0 { title.insert(unicodeWords.randomElement(using: &rng)!, at: 1) }
            return (title: title.joined(separator: " "), number: index + 1, labels: ["bug", "type: feature"])
        }
        let buildStart = Date()
        let haystacks = items.map { GitHubItemSearch.Haystack(title: $0.title, number: $0.number, labels: $0.labels) }
        let build = Date().timeIntervalSince(buildStart)
        let keystrokes = ["s", "se", "sea", "sear", "searc", "search"]
        let start = Date()
        var matched = 0
        for typed in keystrokes {
            let query = GitHubItemSearch.Query(typed)
            matched += haystacks.reduce(0) { $0 + (query.matches($1) ? 1 : 0) }
        }
        let perKeystroke = Date().timeIntervalSince(start) / Double(keystrokes.count)
        print("GitHubItemSearch × \(count): \(String(format: "%.2f", perKeystroke * 1000)) ms per keystroke, "
              + "\(String(format: "%.1f", build * 1000)) ms to prepare the list")
        XCTAssertGreaterThan(matched, 0)
        XCTAssertLessThan(perKeystroke, bound, "search keystroke over \(count) items")
    }

    func testKeystrokeTiming() {
        measureKeystrokes(5_000, bound: 1)
        measureKeystrokes(45_000, bound: 5)
    }
}
