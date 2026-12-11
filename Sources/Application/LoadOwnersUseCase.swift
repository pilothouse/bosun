import Domain
import Foundation

/// What the Owners sidebar shows: the merged "Mine" items of every owner (the caller filters to the
/// followed ones, so following or unfollowing needs no refetch), when they were last fetched, which
/// searches hit the page cap and their totals, what the last refresh cost, and the last refresh's
/// failure (the previous items stay).
public struct OwnersSnapshot: Sendable, Equatable {
    public let items: [OwnerItem]
    public let fetchedAt: Date?
    public let truncated: Set<MineSearch>
    public let totals: [MineSearch: Int]
    /// GraphQL points the last successful refresh spent.
    public let cost: Int
    public let failure: GitHubAPIError?

    public init(items: [OwnerItem], fetchedAt: Date?, truncated: Set<MineSearch>, totals: [MineSearch: Int],
                cost: Int, failure: GitHubAPIError?) {
        self.items = items
        self.fetchedAt = fetchedAt
        self.truncated = truncated
        self.totals = totals
        self.cost = cost
        self.failure = failure
    }

    public static let empty = OwnersSnapshot(items: [], fetchedAt: nil, truncated: [], totals: [:],
                                             cost: 0, failure: nil)

    func failing(_ error: GitHubAPIError) -> OwnersSnapshot {
        OwnersSnapshot(items: items, fetchedAt: fetchedAt, truncated: truncated, totals: totals,
                       cost: cost, failure: error)
    }

    func with(items: [OwnerItem]) -> OwnersSnapshot {
        OwnersSnapshot(items: items, fetchedAt: fetchedAt, truncated: truncated, totals: totals,
                       cost: cost, failure: failure)
    }
}

/// Loads the Owners items: the five `MineSearch`es one after another (at most `MineSearch.maxPages`
/// each), merged by `MineSearch.merge`. A caller arriving while a refresh runs joins it. A failed
/// refresh keeps the last good items and reports the failure alongside; it also waits a full
/// interval before the next background try, so an offline Mac doesn't retry every tick. `reset()`
/// (sign-out) forgets everything, and a refresh that was running across it can't refill the list.
/// Blocker edits recorded since the last full load are laid over every list it stores (`record`), so
/// two edits on the same issue, or an edit and a refresh read before it, can't undo each other.
/// An actor because the timer, the titlebar ⟳ and sign-out reach it concurrently. Two
/// collaborators: the search port and the clock (injected so tests move time).
public actor LoadOwnersUseCase {
    private struct Fetched {
        var results: [MineSearch: [OwnerItem]] = [:]
        var truncated: Set<MineSearch> = []
        var totals: [MineSearch: Int] = [:]
        var cost = 0
        var rateLimit: RateLimit?
        var failure: GitHubAPIError?
    }

    private let search: GitHubMineSearch
    private let now: @Sendable () -> Date
    private var snapshot = OwnersSnapshot.empty
    /// When the last refresh finished, success or not: what `OwnersRefreshPolicy` measures from.
    private var lastAttemptAt: Date?
    private var rateLimit: RateLimit?
    private var inFlight: Task<OwnersSnapshot, Never>?
    /// Blocker edits written since the last full load started, oldest first. Laid over every stored
    /// list: a re-read or a refresh may come from before one of them (or from before another edit on
    /// the same issue). Dropped once a refresh that started after them lands.
    private var editsSinceLoad: [BlockerEdit] = []
    /// Changes on every `reset()` (sign-out). A refresh running across one can't refill the list, and
    /// `record` from before one is ignored.
    public private(set) var generation = 0

    public init(search: GitHubMineSearch, now: @escaping @Sendable () -> Date = { Date() }) {
        self.search = search
        self.now = now
    }

    /// The items as last loaded, without fetching.
    public var current: OwnersSnapshot { snapshot }

    /// Whether `load(force:)` would fetch now.
    public func isDue(force: Bool = false) -> Bool {
        OwnersRefreshPolicy.isDue(now: now(), fetchedAt: lastAttemptAt, force: force, rateLimit: rateLimit)
    }

    /// Refreshes when due (`force` for the titlebar ⟳), or joins the refresh already running, and
    /// returns the snapshot. When nothing is due it returns the current snapshot.
    public func load(force: Bool = false) async -> OwnersSnapshot {
        if let running = inFlight { return await running.value }
        guard isDue(force: force) else { return snapshot }
        let task = Task { await refresh() }
        inFlight = task
        let result = await task.value
        // A `reset()` meanwhile may have let a newer refresh take the slot: leave that one alone.
        if inFlight == task { inFlight = nil }
        return result
    }

    /// Forget the items, the budget and any running refresh (sign-out).
    public func reset() {
        generation += 1
        snapshot = .empty
        lastAttemptAt = nil
        rateLimit = nil
        inFlight = nil
        editsSinceLoad = []
    }

    /// Store a written blocker edit: swap in the items re-read after it (see `MineSearch.replacing`)
    /// and lay every edit since the last full load over the list. Ignored when the list was reset
    /// since `generation` was read.
    public func record(_ edit: BlockerEdit, reread items: [OwnerItem], generation: Int) {
        guard generation == self.generation else { return }
        editsSinceLoad.append(edit)
        snapshot = snapshot.with(items: layingEdits(over: MineSearch.replacing(snapshot.items, with: items)))
    }

    private func layingEdits(over items: [OwnerItem]) -> [OwnerItem] {
        editsSinceLoad.reduce(items) { BlockerEditPolicy.applying($1, to: $0) }
    }

    private func refresh() async -> OwnersSnapshot {
        let startedIn = generation
        let editsBefore = editsSinceLoad.count
        let fetched = await fetchAll()
        guard startedIn == generation else { return snapshot }
        lastAttemptAt = now()
        rateLimit = fetched.rateLimit ?? rateLimit
        if let failure = fetched.failure {
            if case .rateLimited(let resetAt) = failure, let resetAt {
                rateLimit = RateLimit(limit: rateLimit?.limit ?? 0, remaining: 0, resetAt: resetAt)
            }
            snapshot = snapshot.failing(failure)
        } else {
            // Edits from before this refresh started are in its data; later ones may not be.
            editsSinceLoad.removeFirst(min(editsBefore, editsSinceLoad.count))
            snapshot = OwnersSnapshot(items: layingEdits(over: MineSearch.merge(fetched.results)),
                                      fetchedAt: lastAttemptAt,
                                      truncated: fetched.truncated, totals: fetched.totals,
                                      cost: fetched.cost, failure: nil)
        }
        return snapshot
    }

    /// Every search in `MineSearch.allCases` order, each page after the last; stops at the first error.
    private func fetchAll() async -> Fetched {
        var fetched = Fetched()
        for kind in MineSearch.allCases {
            var cursor: String?
            var pagesFetched = 0
            repeat {
                let page: MineSearchPage
                do {
                    page = try await search.search(kind, after: cursor)
                } catch {
                    fetched.failure = (error as? GitHubAPIError) ?? .transport(String(describing: error))
                    return fetched
                }
                pagesFetched += 1
                fetched.results[kind, default: []] += page.items
                fetched.totals[kind] = page.total
                fetched.cost += page.cost ?? 0
                fetched.rateLimit = page.rateLimit ?? fetched.rateLimit
                if MineSearch.isTruncated(pagesFetched: pagesFetched, hasNextPage: page.hasNextPage) {
                    fetched.truncated.insert(kind)
                }
                let more = MineSearch.shouldFetchNextPage(pagesFetched: pagesFetched, hasNextPage: page.hasNextPage)
                cursor = more ? page.endCursor : nil
            } while cursor != nil
        }
        return fetched
    }
}
