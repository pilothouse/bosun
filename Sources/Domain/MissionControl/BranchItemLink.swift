import Foundation

/// A local git checkout as `git` reports it: the attached branch and the `origin` remote URL. A
/// detached HEAD, a folder outside git, or a checkout without `origin` has no workspace.
public struct GitWorkspace: Sendable, Equatable {
    public let branch: String
    public let originURL: String

    public init(branch: String, originURL: String) {
        self.branch = branch
        self.originURL = originURL
    }
}

/// A github.com repository named by its owner and name, as parsed from a remote URL. The case is the
/// remote's, which may differ from GitHub's canonical `nameWithOwner` — link keys use the latter.
public struct GitHubRepoName: Sendable, Equatable, Hashable {
    public let owner: String
    public let name: String

    public init(owner: String, name: String) {
        self.owner = owner
        self.name = name
    }

    public var nameWithOwner: String { "\(owner)/\(name)" }
}

/// An open pull request whose head is the looked-up branch. `isCrossRepository` marks a fork's PR,
/// whose head branch only shares the name (every fork has a `main`).
public struct BranchHeadPullRequest: Sendable, Equatable {
    public let number: Int
    public let isCrossRepository: Bool

    public init(number: Int, isCrossRepository: Bool) {
        self.number = number
        self.isCrossRepository = isCrossRepository
    }
}

/// What GitHub said about one (repo, branch): the repo's canonical `nameWithOwner`, its default
/// branch (nil for an empty repo), the open PRs headed by the branch, and whether each number asked
/// about is an open issue/PR (`true`), a closed one (`false`), or missing (absent).
public struct BranchLookup: Sendable, Equatable {
    public let repo: String
    public let defaultBranch: String?
    public let headPullRequests: [BranchHeadPullRequest]
    public let isOpenByNumber: [Int: Bool]

    public init(repo: String, defaultBranch: String?,
                headPullRequests: [BranchHeadPullRequest], isOpenByNumber: [Int: Bool]) {
        self.repo = repo
        self.defaultBranch = defaultBranch
        self.headPullRequests = headPullRequests
        self.isOpenByNumber = isOpenByNumber
    }
}

/// The item a session's branch links to. `isPullRequestHead` is true when the branch is the PR's
/// head (a stable link), false when it came from a number in the branch name.
public struct BranchLink: Sendable, Equatable {
    public let item: MissionItemRef
    public let branch: String
    public let isPullRequestHead: Bool

    public init(item: MissionItemRef, branch: String, isPullRequestHead: Bool) {
        self.item = item
        self.branch = branch
        self.isPullRequestHead = isPullRequestHead
    }
}

/// Links a session's git branch to an issue/PR. First hit wins: an open same-repo PR whose head is
/// the branch, then exactly one open issue/PR among the numbers in the branch name. The default
/// branch links nothing — every checkout of `main` would otherwise claim the same item.
public enum BranchItemLink {

    /// A PR-head link only changes when the PR closes, so it's re-checked rarely.
    public static let pullRequestHeadLifetime: TimeInterval = 600
    /// Anything else (an issue link, no link) is re-checked sooner, so an issue link moves to its PR
    /// within about two minutes of the PR opening.
    public static let defaultLifetime: TimeInterval = 120
    /// A failed lookup (offline, rate-limited, signed out) is retried after this long.
    public static let failureRetryDelay: TimeInterval = 60
    /// Branch names like `deps/bump-4-17-21` carry version parts, not issues; more tokens than this
    /// are dropped so one lookup stays small.
    static let maxNumberCandidates = 3

    /// Issue/PR number candidates in a branch name, in order: tokens split on `/`, `-`, `_` that are
    /// all ASCII digits without a leading zero (`rc-050` and `release/1.4` yield none). At most three,
    /// each once.
    public static func numbers(inBranch branch: String) -> [Int] {
        var found: [Int] = []
        for token in branch.split(whereSeparator: { $0 == "/" || $0 == "-" || $0 == "_" }) {
            guard found.count < maxNumberCandidates,
                  token.first != "0",
                  token.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(token),
                  !found.contains(number) else { continue }
            found.append(number)
        }
        return found
    }

    /// The github.com repo a remote URL points at, or nil for any other host or a local path. Reads
    /// the scp form (`git@github.com:owner/name.git`) and `ssh://`, `https://`, `git://` URLs, with or
    /// without a user, port, `.git` suffix, or trailing slash.
    public static func gitHubRepo(fromRemoteURL url: String) -> GitHubRepoName? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let scheme = trimmed.range(of: "://") {
            // `scheme://[user[:secret]@]host[:port]/owner/name`
            guard ["https", "ssh", "git"].contains(trimmed[..<scheme.lowerBound].lowercased()) else { return nil }
            let rest = trimmed[scheme.upperBound...]
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            var host = withoutUser(rest[..<slash])
            if let port = host.firstIndex(of: ":") { host = host[..<port] }
            guard isGitHub(host) else { return nil }
            return repoName(fromPath: rest[rest.index(after: slash)...])
        }
        // scp form: `[user@]host:owner/name`
        guard let colon = trimmed.firstIndex(of: ":"), isGitHub(withoutUser(trimmed[..<colon])) else { return nil }
        return repoName(fromPath: trimmed[trimmed.index(after: colon)...])
    }

    /// The link for `branch` given what GitHub said about it, or nil (see the type's doc).
    public static func pick(branch: String, lookup: BranchLookup) -> BranchLink? {
        if branch == lookup.defaultBranch { return nil }
        let heads = lookup.headPullRequests.filter { !$0.isCrossRepository }
        if let head = heads.min(by: { $0.number < $1.number }) {
            return BranchLink(item: MissionItemRef(repo: lookup.repo, number: head.number),
                              branch: branch, isPullRequestHead: true)
        }
        let open = numbers(inBranch: branch).filter { lookup.isOpenByNumber[$0] == true }
        guard open.count == 1 else { return nil }
        return BranchLink(item: MissionItemRef(repo: lookup.repo, number: open[0]),
                          branch: branch, isPullRequestHead: false)
    }

    /// How long a lookup's outcome stays fresh before the branch is looked up again.
    public static func lifetime(of link: BranchLink?) -> TimeInterval {
        link?.isPullRequestHead == true ? pullRequestHeadLifetime : defaultLifetime
    }

    private static func withoutUser(_ authority: Substring) -> Substring {
        guard let user = authority.lastIndex(of: "@") else { return authority }
        return authority[authority.index(after: user)...]
    }

    private static func isGitHub(_ host: Substring) -> Bool {
        host.lowercased() == "github.com"
    }

    /// `owner/name` from a remote path, dropping a trailing `/` and `.git`; nil unless exactly two
    /// non-empty parts remain.
    private static func repoName(fromPath path: Substring) -> GitHubRepoName? {
        var path = path
        while path.hasSuffix("/") { path = path.dropLast() }
        if path.hasSuffix(".git") { path = path.dropLast(4) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return GitHubRepoName(owner: String(parts[0]), name: String(parts[1]))
    }
}
