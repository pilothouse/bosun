import Foundation

/// How Owners writes an item key next to other items. The full key is `owner/repo#n`; inside a repo
/// group the key drops whatever the group already says: `#n` in the same repo, `repo#n` for another
/// repo of the same owner, the full key otherwise.
public enum OwnersKeyFormat {

    /// `key` as seen from the repo group `context` (`owner/repo`).
    public static func short(_ key: String, inRepo context: String) -> String {
        guard let hash = key.lastIndex(of: "#"), hash > key.startIndex else { return key }
        let repo = String(key[..<hash])
        let number = key[key.index(after: hash)...]
        if same(repo, context) { return "#\(number)" }
        if same(owner(ofRepo: repo), owner(ofRepo: context)) {
            return "\(name(ofRepo: repo))#\(number)"
        }
        return key
    }

    /// The owner login of `owner/repo`.
    public static func owner(ofRepo repo: String) -> String {
        String(repo.prefix { $0 != "/" })
    }

    /// The repo name of `owner/repo` (the whole string when there is no `/`).
    static func name(ofRepo repo: String) -> String {
        guard let slash = repo.firstIndex(of: "/") else { return repo }
        return String(repo[repo.index(after: slash)...])
    }

    /// GitHub logins and repo names are case-insensitive.
    static func same(_ lhs: String, _ rhs: String) -> Bool {
        lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }
}

/// How long something has waited, written for a pill (`4d`) or a sentence (`4 days`).
public enum OwnersAge {

    /// Minutes under an hour (at least `1m`), hours under a day, then days.
    public static func compact(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds) / 60
        if minutes < 60 { return "\(max(1, minutes))m" }
        if minutes < 24 * 60 { return "\(minutes / 60)h" }
        return "\(minutes / (24 * 60))d"
    }

    /// The same buckets spelled out: `under a minute`, `1 minute`, `3 hours`, `4 days`.
    public static func spelled(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds) / 60
        if minutes < 1 { return "under a minute" }
        if minutes < 60 { return plural(minutes, "minute") }
        if minutes < 24 * 60 { return plural(minutes / 60, "hour") }
        return plural(minutes / (24 * 60), "day")
    }

    private static func plural(_ count: Int, _ unit: String) -> String {
        "\(count) \(unit)\(count == 1 ? "" : "s")"
    }
}
