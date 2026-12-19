import Foundation

/// An issue/PR a session can link to. `key` is `owner/name#number`; `repo` is `owner/name`.
public struct MissionItemRef: Sendable, Equatable {
    public let repo: String
    public let number: Int

    public init(repo: String, number: Int) {
        self.repo = repo
        self.number = number
    }

    public var key: String { "\(repo)#\(number)" }
}

/// Why a session is linked to its item — shown in the tile chip's tooltip.
public enum SessionLinkReason: Sendable, Equatable {
    /// The user attached (pinned) the session to the item.
    case pinned
    /// The session's git branch links to the item; the value is the branch name.
    case branch(String)
    /// The tab title names the item.
    case title
}

/// A session's linked item key (`owner/name#123`) and why it's linked.
public struct SessionLink: Sendable, Equatable {
    public let key: String
    public let reason: SessionLinkReason

    public init(key: String, reason: SessionLinkReason) {
        self.key = key
        self.reason = reason
    }
}

/// Links a terminal session to the issue/PR it works on. A manual link (the user attached the
/// session) always wins; then the session's git branch (see `BranchItemLink`); otherwise the tab
/// title is scanned for `owner/name#123` (exact) or a bare `#123` (only when exactly one known item
/// has that number — ambiguity links nothing).
public enum SessionItemLink {

    public static func resolve(manual: String?, title: String, items: [MissionItemRef]) -> String? {
        resolve(manual: manual, branch: nil, title: title, items: items)?.key
    }

    /// The first of pin, branch link, and tab title that links, with which one it was.
    public static func resolve(manual: String?, branch: BranchLink?, title: String,
                               items: [MissionItemRef]) -> SessionLink? {
        if let link = pinOrBranch(manual: manual, branch: branch) { return link }
        return autoLink(title: title, items: items).map { SessionLink(key: $0, reason: .title) }
    }

    /// Like `resolve(manual:branch:title:items:)`, with a second list the title may link to when
    /// `items` give nothing: `items` keep priority, and a `fallback` item that is also in `items` is
    /// left out, so a second copy can't make a bare `#123` ambiguous. Mission Control passes the
    /// classic panel's items, then the Owners items. A title that names no `#123` returns before
    /// either list is looked at; to link many titles against the same lists, build one
    /// `SessionLinkCatalog` instead (#154).
    public static func resolve(manual: String?, branch: BranchLink?, title: String, items: [MissionItemRef],
                               fallback: [MissionItemRef]) -> SessionLink? {
        if let link = pinOrBranch(manual: manual, branch: branch) { return link }
        guard mayReference(title) else { return nil }
        return SessionLinkCatalog(items: items, fallback: fallback).resolve(manual: nil, branch: nil, title: title)
    }

    /// The pin, else the branch link: the two that win over any title.
    static func pinOrBranch(manual: String?, branch: BranchLink?) -> SessionLink? {
        if let manual { return SessionLink(key: manual, reason: .pinned) }
        if let branch { return SessionLink(key: branch.item.key, reason: .branch(branch.branch)) }
        return nil
    }

    /// Whether `title` can name an item at all: every reference has a `#`. Most titles (a shell's
    /// folder, an agent's spinner) don't, and this answers without looking at any item.
    static func mayReference(_ title: String) -> Bool {
        title.utf8.contains(UInt8(ascii: "#"))
    }

    /// The `owner/name` part of an item key (`owner/name#123`), or nil when the key has no `#`.
    public static func repo(ofKey key: String) -> String? {
        guard let hash = key.lastIndex(of: "#"), hash > key.startIndex else { return nil }
        return String(key[..<hash])
    }

    public static func autoLink(title: String, items: [MissionItemRef]) -> String? {
        guard mayReference(title) else { return nil }
        for ref in references(in: title) {
            if let repo = ref.repo {
                if let hit = items.first(where: { $0.repo.caseInsensitiveCompare(repo) == .orderedSame
                                                  && $0.number == ref.number }) {
                    return hit.key
                }
                continue
            }
            let hits = items.filter { $0.number == ref.number }
            if hits.count == 1 { return hits[0].key }
        }
        return nil
    }

    /// Every `#<digits>` in `title`, with the `owner/name` immediately before it when present.
    static func references(in title: String) -> [(repo: String?, number: Int)] {
        let chars = Array(title)
        var found: [(repo: String?, number: Int)] = []
        var index = 0
        while index < chars.count {
            guard chars[index] == "#" else { index += 1; continue }
            var end = index + 1
            while end < chars.count, chars[end].isASCII, chars[end].isNumber { end += 1 }
            guard end > index + 1, let number = Int(String(chars[(index + 1)..<end])) else {
                index += 1
                continue
            }
            found.append((repoPrefix(chars, before: index), number))
            index = end
        }
        return found
    }

    /// The `owner/name` token ending right before `hashIndex`, or nil when there isn't one.
    private static func repoPrefix(_ chars: [Character], before hashIndex: Int) -> String? {
        var start = hashIndex
        while start > 0, isRepoChar(chars[start - 1]) { start -= 1 }
        let token = String(chars[start..<hashIndex])
        let parts = token.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return token
    }

    private static func isRepoChar(_ char: Character) -> Bool {
        char.isASCII && (char.isLetter || char.isNumber || char == "-" || char == "_" || char == "." || char == "/")
    }
}

/// The items Mission Control links tab titles against, prepared once per snapshot (#154): the classic
/// panel's items first, then the Owners items that aren't among them, each key once — so a second copy
/// of an item can't make a bare `#123` ambiguous. `resolve` answers exactly like
/// `SessionItemLink.resolve(manual:branch:title:items:fallback:)` without rebuilding the lists for
/// every pane.
public struct SessionLinkCatalog: Sendable, Equatable {
    public let items: [MissionItemRef]
    /// The fallback items not in `items`, first copy of each key only.
    public let extra: [MissionItemRef]

    public init(items: [MissionItemRef], fallback: [MissionItemRef]) {
        self.items = items
        let known = Set(items.map(\.key))
        var seen = Set<String>()
        self.extra = fallback.filter { !known.contains($0.key) && seen.insert($0.key).inserted }
    }

    /// The pin, else the branch link, else the first item the title names: in `items`, then in `extra`.
    public func resolve(manual: String?, branch: BranchLink?, title: String) -> SessionLink? {
        if let link = SessionItemLink.pinOrBranch(manual: manual, branch: branch) { return link }
        guard SessionItemLink.mayReference(title) else { return nil }
        let key = SessionItemLink.autoLink(title: title, items: items) ?? SessionItemLink.autoLink(title: title, items: extra)
        return key.map { SessionLink(key: $0, reason: .title) }
    }
}
