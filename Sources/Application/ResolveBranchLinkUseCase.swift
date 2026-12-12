import Domain
import Foundation

/// Finds the issue/PR a terminal session's folder links to through its git branch: git reads the
/// branch and origin, `BranchItemLink` turns the origin into a github.com repo, GitHub is asked about
/// that (repo, branch), and `BranchItemLink.pick` chooses the item.
///
/// Lookups are cached per (repo, branch) for the lifetimes `BranchItemLink` sets, so every pane on
/// the same checkout — and every prompt in it — costs at most one GitHub request per lifetime. A
/// second caller arriving while that request runs waits for it instead of sending its own. When a
/// lookup fails the last link for that (repo, branch) is kept and retried after
/// `BranchItemLink.failureRetryDelay`. An actor because panes resolve concurrently against one
/// shared cache. Three collaborators: git, GitHub, and the clock (injected so tests move time).
public actor ResolveBranchLinkUseCase {
    private struct CacheKey: Hashable {
        let repo: GitHubRepoName
        let branch: String
    }

    private struct CacheEntry {
        let link: BranchLink?
        let freshUntil: Date
    }

    private let git: GitWorkspaceReader
    private let gitHub: GitHubBranchLookup
    private let now: @Sendable () -> Date
    private var cache: [CacheKey: CacheEntry] = [:]
    private var inFlight: [CacheKey: Task<BranchLink?, Never>] = [:]
    /// Bumped by `reset()` so a lookup that was running across a sign-out doesn't refill the cache.
    private var generation = 0

    public init(git: GitWorkspaceReader, gitHub: GitHubBranchLookup,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.git = git
        self.gitHub = gitHub
        self.now = now
    }

    /// The link for the checkout containing `directory`, or nil when it has none (not a github.com
    /// checkout, the default branch, nothing on GitHub matches, or the first lookup failed).
    public func callAsFunction(directory: String) async -> BranchLink? {
        guard let workspace = await git.workspace(at: directory),
              let repo = BranchItemLink.gitHubRepo(fromRemoteURL: workspace.originURL) else { return nil }
        let key = CacheKey(repo: repo, branch: workspace.branch)
        if let entry = cache[key], entry.freshUntil > now() { return entry.link }
        if let running = inFlight[key] { return await running.value }

        let task = Task { await lookUp(key) }
        inFlight[key] = task
        let link = await task.value
        // A `reset()` meanwhile may have let a newer lookup take this slot — leave that one alone.
        if inFlight[key] == task { inFlight[key] = nil }
        return link
    }

    /// Forget every cached link (sign-out): the next call asks GitHub again with the new account.
    public func reset() {
        generation += 1
        cache = [:]
        inFlight = [:]
    }

    private func lookUp(_ key: CacheKey) async -> BranchLink? {
        let startedIn = generation
        let link: BranchLink?
        let lifetime: TimeInterval
        do {
            let lookup = try await gitHub.lookUpBranch(owner: key.repo.owner, repo: key.repo.name,
                                                       branch: key.branch,
                                                       numbers: BranchItemLink.numbers(inBranch: key.branch))
            link = BranchItemLink.pick(branch: key.branch, lookup: lookup)
            lifetime = BranchItemLink.lifetime(of: link)
        } catch {
            link = cache[key]?.link
            lifetime = BranchItemLink.failureRetryDelay
        }
        guard startedIn == generation else { return nil }
        cache[key] = CacheEntry(link: link, freshUntil: now() + lifetime)
        return link
    }
}
