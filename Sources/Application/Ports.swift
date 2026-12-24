import Domain
import Foundation

public protocol RunStore: Sendable {
    func activeRunCount(forOrg org: String) async throws -> Int
    func save(_ run: AgentRun) async throws
}

public protocol AgentRunner: Sendable {
    func start(_ run: AgentRun) async throws
}

public protocol RunEventSink: Sendable {
    func emit(_ event: RunEvent) async
}

public enum RunEvent: Sendable {
    case dispatched(runID: UUID)
    case rejected(runID: UUID, reason: String)
}

/// Persistence seam for saved connections and the user folders that group them. The use cases talk
/// to this port; a concrete adapter (a JSON file, later a database) lives in Infrastructure and is
/// wired in `CompositionRoot`. `save` upserts by id; `reorder` sets the persisted order — the stored
/// order is the rail's display order, so a drag-reorder writes it through here. Folders are a
/// parallel collection on the same store (so they persist in one file alongside connections);
/// `Connection.folderId` ties a connection to a folder.
public protocol ConnectionStore: Sendable {
    func all() async throws -> [Connection]
    func save(_ connection: Connection) async throws
    func delete(id: UUID) async throws
    /// Re-sort the stored connections into `orderedIDs`. Ids not present are ignored; any stored
    /// connection the list omits keeps its current relative position at the end.
    func reorder(_ orderedIDs: [UUID]) async throws
    /// The user folders, in their persisted (display) order.
    func folders() async throws -> [Folder]
    /// Upsert a folder by id.
    func saveFolder(_ folder: Folder) async throws
    /// Remove a folder record. Member connections are *not* touched here — the cascade (deleting a
    /// folder's connections) is the use case's job, so the port stays a dumb persistence seam.
    func deleteFolder(id: UUID) async throws
    /// Re-sort the stored folders into `orderedIDs`, with the same omitted-keeps-its-place rule as
    /// `reorder`.
    func reorderFolders(_ orderedIDs: [UUID]) async throws
}

/// Network seam for picking a connection's route: does `host` accept a TCP connection on `port`
/// within `timeout` seconds? Never throws — every failure (refused, no route, unresolvable name,
/// timeout) is simply "no". The concrete adapter (Network.framework) lives in Infrastructure.
public protocol ReachabilityProbe: Sendable {
    func answers(host: String, port: Int, timeout: TimeInterval) async -> Bool
}

/// Persistence seam for UI preferences. The App layer loads once at launch and saves a
/// snapshot whenever a tracked field changes; a concrete adapter (UserDefaults) lives in
/// Infrastructure and is wired in `CompositionRoot`. Deliberately non-throwing: a failed
/// preference write must never surface an error to the user — `load` falls back to defaults
/// and `save` is best-effort.
public protocol PreferencesStore: Sendable {
    func load() async -> Preferences
    func save(_ preferences: Preferences) async
}

/// Transport seam for GitHub's OAuth device flow. Two calls, no state: ask for a device code,
/// then redeem it. The concrete adapter (URLSession → github.com) lives in Infrastructure and
/// is wired in `CompositionRoot`.
public protocol GitHubDeviceAuth: Sendable {
    func requestDeviceCode() async throws -> DeviceCodeGrant
    func redeemDeviceCode(_ deviceCode: String) async throws -> DeviceTokenPoll
}

/// Persistence seam for the OAuth access token. The concrete adapter (a Keychain generic-password
/// item) lives in Infrastructure. `load` returns nil when signed out; `delete` is the sign-out.
public protocol GitHubTokenStore: Sendable {
    func load() async throws -> String?
    func save(_ token: String) async throws
    func delete() async throws
    /// Drop any in-memory copy of the token so the next `load` reads the backing store again. The
    /// API client calls it on a 401: the token it sent was refused, and the store may hold a newer one.
    func forgetCachedToken() async
}

public extension GitHubTokenStore {
    /// A store that keeps no in-memory copy has nothing to forget.
    func forgetCachedToken() async {}
}

/// Injectable delay so the polling use case waits in production but runs instantly in tests.
/// The real adapter wraps `Task.sleep` (which throws on cancel — that's how a cancelled
/// sign-in stops mid-poll); a test fake returns immediately.
public protocol Sleeper: Sendable {
    func sleep(seconds: Int) async throws
}

/// Why a sign-in didn't complete. `.denied`/`.expired` are normal user/timeout outcomes the
/// sheet renders as a friendly message; `.transport` wraps an underlying network/HTTP failure.
public enum AuthError: Error, Sendable, Equatable {
    case denied
    case expired
    case transport(String)
}

/// Read seam for live GitHub data. One cohesive port over both transports the adapter uses
/// (GraphQL for the nested org/repo/item fetches, REST where it's simpler), so a use case
/// takes it as a single collaborator. The concrete adapter (`GitHubAPIClient`, URLSession →
/// api.github.com, injected the Keychain token) lives in Infrastructure and is wired in
/// `CompositionRoot`. Every method returns pure `Domain` entities — the App layer adds the UI.
public protocol GitHubAPI: Sendable {
    /// The authenticated user behind the stored token.
    func currentUser() async throws -> GitHubUser
    /// The viewer's organizations, each with its repositories and their open-work counts.
    func organizations() async throws -> [GitHubOrg]
    /// The viewer's own (user-owned) repositories with their open-work counts — the personal repos
    /// that live under the user, not an organization. Lets a no-org account still see live data.
    func viewerRepositories() async throws -> [GitHubRepo]
    /// Issues or pull requests in a repo (lead fields only — no comments/checks), restricted to
    /// `states`. Open-only is the cheap default and fetches the full set; a broader selection bounds
    /// closed/merged history (see `GitHubItemList.reachedHistoryCap`).
    func items(owner: String, repo: String, kind: GitHubItemKind,
               states: Set<GitHubItemState>) async throws -> GitHubItemList
    /// Search a repo's issues (REST `GET /search/issues?q=repo:{owner}/{repo}+is:issue+{query}`),
    /// newest first, for the "close as duplicate" parent picker. Returns lead-field `GitHubItem`s
    /// (like `items`). Read-only with no business rule, so callers use it directly.
    func searchIssues(owner: String, repo: String, query: String) async throws -> [GitHubItem]
    /// The cheap list pass of a refresh: each repo's issues or PRs in `states` as fingerprints (id,
    /// `updatedAt`, and for issues the parent and blocker count), without bodies. Repos of any owners
    /// share each aliased request, a few requests run at once, and a repo whose list overflows a page
    /// continues from its cursor in a later request. `states` restricts and bounds history like
    /// `items`. Returns one `GitHubRepoFingerprints` per repo that resolved, in the order asked — an
    /// inaccessible repo is omitted, leaving its cache untouched.
    func itemFingerprints(repos: [(owner: String, name: String)], kind: GitHubItemKind,
                          states: Set<GitHubItemState>) async throws -> [GitHubRepoFingerprints]
    /// Issues and PRs by GraphQL node id, with the same lead fields as `items` (no comments/checks).
    /// The refresh's second pass: only the items `itemFingerprints` showed new or changed. Each item is
    /// named by the `repository` (`owner/name`) it was asked for under — the spelling the list pass
    /// and the cache use — not GitHub's. Order follows `requests`; an id that no longer resolves
    /// (deleted, or hidden from this token) is omitted.
    func itemsByID(_ requests: [(id: String, repository: String)]) async throws -> [GitHubItem]
    /// One item fully hydrated: body-derived tasks, comments, and (for PRs) check runs.
    func itemDetail(owner: String, repo: String, number: Int) async throws -> GitHubItem
    /// Numbers of same-repo issues that block this one — GitHub's native issue dependencies
    /// (REST `GET /repos/{owner}/{repo}/issues/{number}/dependencies/blocked_by`). One call per
    /// issue, so it suits a single item; list callers read `GitHubItem.blockedBy`, which the
    /// `items`/`itemsByID` fetches already carry. Cross-repo blockers and any when the feature is
    /// unavailable are dropped, yielding an empty list.
    func issueDependencies(owner: String, repo: String, number: Int) async throws -> [Int]
    /// Post a comment on an issue/PR and return it as GitHub stored it. The first write on this
    /// otherwise read-only port (REST `POST /repos/{owner}/{repo}/issues/{number}/comments`).
    func addComment(owner: String, repo: String, number: Int, body: String) async throws -> GitHubComment
    /// Merge a pull request per `merge` (method + optional commit text), returning the outcome
    /// GitHub reported. The second write on this port (REST
    /// `PUT /repos/{owner}/{repo}/pulls/{number}/merge`). A non-mergeable PR surfaces as
    /// `GitHubAPIError.http` from the adapter.
    func mergePullRequest(owner: String, repo: String, number: Int,
                          merge: PRMergeRequest) async throws -> PRMergeResult
    /// Edit an issue/PR's title/body/labels/assignees per `edit` and return it as GitHub stored it.
    /// The third write on this port (REST `PATCH /repos/{owner}/{repo}/issues/{number}`, which serves
    /// PRs too). Only the non-nil fields of `edit` are sent; `labels`/`assignees` *replace* the whole
    /// set. A permission denial surfaces as `GitHubAPIError.http` from the adapter.
    func editItem(owner: String, repo: String, number: Int,
                  edit: GitHubItemEdit) async throws -> GitHubItem
    /// Request reviews on a PR from `logins` and return the PR's requested (pending) reviewers after
    /// the change (REST `POST /repos/{owner}/{repo}/pulls/{number}/requested_reviewers`). The
    /// returned reviewers are all `.pending` — the REST response carries the requested set, not
    /// submitted review states. A permission denial / invalid reviewer surfaces as
    /// `GitHubAPIError.http` from the adapter.
    func requestReviewers(owner: String, repo: String, number: Int,
                          logins: [String]) async throws -> [GitHubReviewer]
    /// Cancel pending review requests on a PR for `logins` and return the requested (pending)
    /// reviewers that remain (REST `DELETE /repos/{owner}/{repo}/pulls/{number}/requested_reviewers`).
    /// Only cancels *pending* requests — a submitted review can't be removed through this endpoint.
    func removeRequestedReviewers(owner: String, repo: String, number: Int,
                                  logins: [String]) async throws -> [GitHubReviewer]
    /// Close an open pull request without merging it, returning the PR as GitHub stored it (now
    /// `closed`). Implemented as REST `PATCH /repos/{owner}/{repo}/issues/{number}` with
    /// `{"state":"closed"}` — the issues endpoint serves PRs and keeps the `pull_request` marker, so
    /// the response decodes back as a PR. A permission denial surfaces as `GitHubAPIError.http`.
    func closePullRequest(owner: String, repo: String, number: Int) async throws -> GitHubItem
    /// Close an open issue with a `state_reason` (REST `PATCH /repos/{owner}/{repo}/issues/{number}`
    /// with `{"state":"closed","state_reason":"<reason>"}`) and return the issue as GitHub stored it.
    /// A permission denial surfaces as `GitHubAPIError.http`.
    func closeIssue(owner: String, repo: String, number: Int,
                    reason: IssueCloseReason) async throws -> GitHubItem
    /// Delete a branch (git ref) in a repo (REST `DELETE /repos/{owner}/{repo}/git/refs/heads/{branch}`).
    /// Used after closing a PR to remove its head branch. A missing branch (404), a protected branch
    /// (422), or a permission denial (403) surface as `GitHubAPIError.http` from the adapter.
    func deleteBranch(owner: String, repo: String, branch: String) async throws
    /// The labels a repository defines, for the edit pane's label picker (REST
    /// `GET /repos/{owner}/{repo}/labels`). Read-only — no business rule, so callers use it directly.
    func repositoryLabels(owner: String, repo: String) async throws -> [GitHubLabel]
    /// The users assignable to a repository's issues/PRs, for the edit pane's assignee picker (REST
    /// `GET /repos/{owner}/{repo}/assignees`). Read-only, like `repositoryLabels`.
    func assignableUsers(owner: String, repo: String) async throws -> [GitHubActor]
    /// The last rate-limit snapshot per GitHub budget (core / graphql / search …), parsed from the
    /// `x-ratelimit-*` headers of every response. Lets the background scheduler throttle on the budget
    /// its work spends (#97) rather than only reacting to a 429. Read-only and best-effort — never throws.
    func rateLimitBudgets() async -> RateLimitBudgets
}

public extension GitHubAPI {
    /// Default for conformers that don't track rate limits (test fakes, offline demos): no snapshots,
    /// which the scheduler reads as "budget unknown → proceed". Only the live client overrides this.
    func rateLimitBudgets() async -> RateLimitBudgets { RateLimitBudgets() }
}

/// Why posting a comment didn't happen before the network was even touched. `.empty` is a blank
/// (whitespace-only) body — there's nothing to post; transport/HTTP failures surface as
/// `GitHubAPIError` from the adapter, not here.
public enum AddCommentError: Error, Sendable, Equatable {
    case empty
}

/// Why editing an issue/PR didn't happen before the network was even touched. `.emptyTitle` is a
/// title edited down to blank (GitHub would reject it); `.noChanges` is an edit that changes nothing.
/// Transport/HTTP failures (including a permission denial) surface as `GitHubAPIError`, not here.
public enum EditItemError: Error, Sendable, Equatable {
    case emptyTitle
    case noChanges
}

/// Why requesting/removing reviewers didn't happen before the network was even touched. `.empty` is
/// an empty `logins` set — there's no one to request or remove; transport/HTTP failures (including a
/// permission denial) surface as `GitHubAPIError` from the adapter, not here.
public enum ManageReviewersError: Error, Sendable, Equatable {
    case empty
}

/// Read seam for a local git checkout: the branch and `origin` of the folder a terminal session is
/// in. Deliberately non-throwing — a folder outside git, a detached HEAD, a missing origin, or git
/// not being installed all mean "no branch to link" (nil). The concrete adapter (the `git` CLI) lives
/// in Infrastructure and is wired in `CompositionRoot`.
public protocol GitWorkspaceReader: Sendable {
    func workspace(at directory: String) async -> GitWorkspace?
}

/// What GitHub knows about one branch of a repo, in one request: the repo's canonical name and
/// default branch, the open PRs headed by `branch`, and whether each of `numbers` is an open
/// issue/PR. Kept apart from `GitHubAPI` so that port's fakes stay untouched; the live
/// `GitHubAPIClient` conforms to both. A repo the token can't see throws `GitHubAPIError.notFound`.
public protocol GitHubBranchLookup: Sendable {
    func lookUpBranch(owner: String, repo: String, branch: String, numbers: [Int]) async throws -> BranchLookup
}

/// One page of a "Mine" search. `total` is GitHub's match count for the whole search; `rateLimit` is
/// the GraphQL budget after this page and `cost` the points it spent, when GitHub reported them;
/// `viewer` is the signed-in login, read with the search.
public struct MineSearchPage: Sendable, Equatable {
    public let items: [OwnerItem]
    public let hasNextPage: Bool
    public let endCursor: String?
    public let total: Int
    public let rateLimit: RateLimit?
    public let cost: Int?
    public let viewer: String?

    public init(items: [OwnerItem], hasNextPage: Bool, endCursor: String?, total: Int,
                rateLimit: RateLimit?, cost: Int?, viewer: String? = nil) {
        self.items = items
        self.hasNextPage = hasNextPage
        self.endCursor = endCursor
        self.total = total
        self.rateLimit = rateLimit
        self.cost = cost
        self.viewer = viewer
    }
}

/// Reads the viewer's open issues/PRs for the Owners sidebar: one page of a `MineSearch`, or items
/// re-read by node id after a write (search lags new data by seconds). A port of its own so
/// `GitHubAPI` and its fakes stay untouched; the live `GitHubAPIClient` conforms to both. Ids GitHub
/// can't resolve (deleted, no access) are left out of `items(ids:)`.
public protocol GitHubMineSearch: Sendable {
    func search(_ search: MineSearch, after cursor: String?) async throws -> MineSearchPage
    func items(ids: [String]) async throws -> [OwnerItem]
}

/// Writes GitHub's issue dependencies by node id: the issue `issueID` gains or loses
/// `blockingIssueID` as a blocker (GitHub's `addBlockedBy` / `removeBlockedBy`). A port of its own so
/// `GitHubAPI` and its fakes stay untouched. GitHub refusing the edit throws `GitHubAPIError.graphQL`
/// with its message.
public protocol GitHubBlockerEditing: Sendable {
    func addBlockedBy(issueID: String, blockingIssueID: String) async throws
    func removeBlockedBy(issueID: String, blockingIssueID: String) async throws
}

/// Persistence seam for a local copy of the viewer's GitHub data, so the UI hydrates instantly on
/// launch and a refresh applies a `GitHubDelta` instead of a full replace. Deliberately non-throwing
/// and best-effort like `PreferencesStore`: a cache miss or corrupt file reads as empty and a failed
/// write is dropped — caching must never crash the app or block the live fetch. The cache is scoped
/// to a single viewer `login`; `saveOrgs` with a different login drops the previous account's data,
/// and `clear()` is the sign-out wipe. The concrete adapter (a JSON file under Application Support)
/// lives in Infrastructure and is wired in `CompositionRoot`.
public protocol GitHubCacheStore: Sendable {
    /// The login the cached data belongs to, or nil when the cache is empty — lets the caller spot
    /// an account switch and decide whether to merge against or replace the cached rows.
    func cachedLogin() async -> String?
    func loadOrgs() async -> [GitHubOrg]
    func loadViewerRepos() async -> [GitHubRepo]
    func loadItems(repoKey: String, kind: GitHubItemKind) async -> [GitHubItem]
    /// Replace the cached org panel (orgs + the viewer's own repos) for `login`. Saving a login that
    /// differs from the stored one first drops the previous account's orgs *and* per-repo items.
    func saveOrgs(_ orgs: [GitHubOrg], viewerRepos: [GitHubRepo], login: String) async
    func saveItems(_ items: [GitHubItem], repoKey: String, kind: GitHubItemKind) async
    /// Drop everything (sign-out).
    func clear() async
}

/// Why a GitHub API call failed, in terms the App layer can act on rather than raw HTTP. The
/// adapter maps status codes and decode failures onto these; the token is never echoed back.
public enum GitHubAPIError: Error, Sendable, Equatable {
    case unauthorized                  // 401, or no token stored — the user must (re)authenticate
    case rateLimited(resetAt: Date?)   // 403 with the request budget exhausted; resets at `resetAt`
    case notFound                      // 404 — repo/item missing or not visible to this token
    case http(status: Int)             // any other non-2xx response
    case decoding(String)              // a 2xx body that didn't match the expected shape
    case transport(String)             // URLSession/connection failure
    /// A GraphQL 200 whose `errors` array left no usable `data` — GitHub answered, but refused the
    /// query (SAML enforcement, a scope the token lacks, an org the app isn't authorized for). Held
    /// apart from `.transport` because the cause is the *token*, not the network, and GitHub's own
    /// message tells the user exactly what to grant. The value is that message.
    case graphQL(String)
}

/// Runs one agent-tap poll (#137) — a local `sh` or an `ssh` riding a pane's control socket, exactly as
/// `AgentTap.invocation` describes it — and returns everything it printed. Throws only when the process
/// can't be started; a poll that fails or is killed returns its partial output, which `AgentTap.parse`
/// rejects. The adapter must bound each run with a timeout: a stalled ssh master would hang a poll.
public protocol AgentTapRunner: Sendable {
    func run(_ invocation: AgentTapInvocation) async throws -> Data
}

/// Reads a local pane's Claude Code session in place (#156): checks that the process a poll found still
/// runs and is still registered, and reads its transcript from where the last poll stopped (the same
/// byte range the poll script would print) — no process launched. Transcript bytes are only handed back
/// for folding; nothing is written. Never used for an SSH pane: a remote path means nothing on this Mac.
public protocol AgentTapFiles: Sendable {
    /// `claude`, which a local search just found in `sessionId`, tied to this run of its pid: its `started`
    /// becomes the start this Mac's kernel gives it, which `read` then requires. Nil when it no longer runs,
    /// or its session file no longer names `sessionId` — the pid may have gone to a later Claude since.
    func identify(_ claude: ClaudeProcess, sessionId: String) async -> ClaudeProcess?

    /// What a poll of `claude` (as `identify` gave it) would see, or nil when its pid no longer runs, now
    /// belongs to a process that started at another time, or is no longer registered — the pane must then
    /// be searched from scratch.
    func read(_ claude: ClaudeProcess, sessionId: String?, offset: Int) async -> AgentTapPoll?
}
