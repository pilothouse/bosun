import XCTest
import Domain
@testable import Application

/// Contract tests for `ResolveBranchLinkUseCase`: a session's folder → its git branch → the
/// issue/PR it links to, through fakes for git and GitHub and an adjustable clock. They pin down
/// which calls reach GitHub (cache lifetimes, joined lookups, non-GitHub remotes) and what the
/// session shows when GitHub fails.
final class ResolveBranchLinkUseCaseTests: XCTestCase {

    // MARK: Fakes

    private actor FakeGit: GitWorkspaceReader {
        var current: GitWorkspace?
        private(set) var reads = 0
        init(_ workspace: GitWorkspace?) { current = workspace }
        func set(_ workspace: GitWorkspace?) { current = workspace }
        func workspace(at directory: String) -> GitWorkspace? {
            reads += 1
            return current
        }
    }

    private struct LookupFailed: Error {}

    private struct LookupCall: Equatable { let owner, repo, branch: String; let numbers: [Int] }

    private actor FakeLookup: GitHubBranchLookup {
        private(set) var calls: [LookupCall] = []
        private var reply: Result<BranchLookup, Error>
        private var held = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        init(_ reply: BranchLookup) { self.reply = .success(reply) }
        func answer(_ lookup: BranchLookup) { reply = .success(lookup) }
        func fail() { reply = .failure(LookupFailed()) }
        func hold() { held = true }
        func release() {
            held = false
            waiting.forEach { $0.resume() }
            waiting = []
        }

        func lookUpBranch(owner: String, repo: String, branch: String, numbers: [Int]) async throws -> BranchLookup {
            calls.append(LookupCall(owner: owner, repo: repo, branch: branch, numbers: numbers))
            if held { await withCheckedContinuation { waiting.append($0) } }
            return try reply.get()
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_000_000)
        func now() -> Date { lock.lock(); defer { lock.unlock() }; return current }
        func advance(_ seconds: TimeInterval) { lock.lock(); current += seconds; lock.unlock() }
    }

    private let avatars = GitWorkspace(branch: "feat/avatars-108", originURL: "git@github.com:Acme/API.git")

    private func lookup(heads: [Int] = [], open: [Int: Bool] = [:]) -> BranchLookup {
        BranchLookup(repo: "acme/api", defaultBranch: "main",
                     headPullRequests: heads.map { BranchHeadPullRequest(number: $0, isCrossRepository: false) },
                     isOpenByNumber: open)
    }

    private func makeUseCase(git: FakeGit, gitHub: FakeLookup, clock: Clock) -> ResolveBranchLinkUseCase {
        ResolveBranchLinkUseCase(git: git, gitHub: gitHub, now: { clock.now() })
    }

    // MARK: Tests

    func testHeadPullRequestLinksWithGitHubsRepoName() async {
        let gitHub = FakeLookup(lookup(heads: [112]))
        let resolve = makeUseCase(git: FakeGit(avatars), gitHub: gitHub, clock: Clock())

        let link = await resolve(directory: "/src/api")

        XCTAssertEqual(link?.item.key, "acme/api#112", "the key uses GitHub's nameWithOwner, not the remote's case")
        XCTAssertEqual(link?.isPullRequestHead, true)
        let calls = await gitHub.calls
        XCTAssertEqual(calls, [LookupCall(owner: "Acme", repo: "API", branch: "feat/avatars-108", numbers: [108])])
    }

    func testTransferredRepoLinksUnderItsCurrentName() async {
        // The checkout's origin still names the old owner; GitHub answers for the repo's new home.
        let git = FakeGit(GitWorkspace(branch: "fix/261-tables",
                                       originURL: "https://github.com/apple/swift-markdown.git"))
        let gitHub = FakeLookup(BranchLookup(repo: "swiftlang/swift-markdown", defaultBranch: "main",
                                             headPullRequests: [BranchHeadPullRequest(number: 261,
                                                                                      isCrossRepository: false)],
                                             isOpenByNumber: [261: true]))

        let link = await makeUseCase(git: git, gitHub: gitHub, clock: Clock())(directory: "/src/swift-markdown")

        XCTAssertEqual(link?.item.key, "swiftlang/swift-markdown#261")
        let asked = await gitHub.calls.map { "\($0.owner)/\($0.repo)" }
        XCTAssertEqual(asked, ["apple/swift-markdown"], "GitHub is asked with the remote's name; it resolves the move")
    }

    func testNumberInBranchLinksTheOpenIssue() async {
        let resolve = makeUseCase(git: FakeGit(avatars), gitHub: FakeLookup(lookup(open: [108: true])), clock: Clock())
        let link = await resolve(directory: "/src/api")
        XCTAssertEqual(link, BranchLink(item: MissionItemRef(repo: "acme/api", number: 108),
                                        branch: "feat/avatars-108", isPullRequestHead: false))
    }

    func testNonGitHubRemoteNeverCallsGitHub() async {
        let gitHub = FakeLookup(lookup(heads: [1]))
        let git = FakeGit(GitWorkspace(branch: "feat/x-1", originURL: "git@gitlab.com:acme/api.git"))
        let link = await makeUseCase(git: git, gitHub: gitHub, clock: Clock())(directory: "/src/api")

        XCTAssertNil(link)
        let calls = await gitHub.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testFolderOutsideGitNeverCallsGitHub() async {
        let gitHub = FakeLookup(lookup(heads: [1]))
        let link = await makeUseCase(git: FakeGit(nil), gitHub: gitHub, clock: Clock())(directory: "/tmp")

        XCTAssertNil(link)
        let calls = await gitHub.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testIssueLinkIsServedFromCacheInsideItsLifetime() async {
        let gitHub = FakeLookup(lookup(open: [108: true]))
        let clock = Clock()
        let resolve = makeUseCase(git: FakeGit(avatars), gitHub: gitHub, clock: clock)

        _ = await resolve(directory: "/src/api")
        clock.advance(119)
        let link = await resolve(directory: "/src/api/Sources")

        XCTAssertEqual(link?.item.number, 108)
        let count = await gitHub.calls.count
        XCTAssertEqual(count, 1, "a second pane on the same repo and branch reuses the lookup")
    }

    func testPullRequestHeadLinkIsServedFromCacheForTenMinutes() async {
        let gitHub = FakeLookup(lookup(heads: [112]))
        let clock = Clock()
        let resolve = makeUseCase(git: FakeGit(avatars), gitHub: gitHub, clock: clock)

        _ = await resolve(directory: "/src/api")
        clock.advance(599)
        _ = await resolve(directory: "/src/api")

        let count = await gitHub.calls.count
        XCTAssertEqual(count, 1)
    }

    func testIssueLinkMovesToItsPullRequestAfterTwoMinutes() async {
        let gitHub = FakeLookup(lookup(open: [108: true]))
        let clock = Clock()
        let resolve = makeUseCase(git: FakeGit(avatars), gitHub: gitHub, clock: clock)

        _ = await resolve(directory: "/src/api")
        await gitHub.answer(lookup(heads: [112], open: [108: true]))
        clock.advance(121)
        let link = await resolve(directory: "/src/api")

        XCTAssertEqual(link?.item.number, 112)
        let count = await gitHub.calls.count
        XCTAssertEqual(count, 2)
    }

    func testBranchSwitchLooksUpTheNewBranch() async {
        let git = FakeGit(avatars)
        let gitHub = FakeLookup(lookup(open: [108: true, 109: true]))
        let resolve = makeUseCase(git: git, gitHub: gitHub, clock: Clock())

        _ = await resolve(directory: "/src/api")
        await git.set(GitWorkspace(branch: "feat/court-109", originURL: avatars.originURL))
        let link = await resolve(directory: "/src/api")

        XCTAssertEqual(link?.item.number, 109)
        XCTAssertEqual(link?.branch, "feat/court-109")
        let branches = await gitHub.calls.map(\.branch)
        XCTAssertEqual(branches, ["feat/avatars-108", "feat/court-109"])
    }

    func testFailedLookupKeepsTheLastLinkAndRetriesAfterAMinute() async {
        let gitHub = FakeLookup(lookup(open: [108: true]))
        let clock = Clock()
        let resolve = makeUseCase(git: FakeGit(avatars), gitHub: gitHub, clock: clock)

        _ = await resolve(directory: "/src/api")
        await gitHub.fail()
        clock.advance(121)
        let kept = await resolve(directory: "/src/api")
        clock.advance(59)
        _ = await resolve(directory: "/src/api")
        let callsWithinRetry = await gitHub.calls.count
        clock.advance(2)
        _ = await resolve(directory: "/src/api")
        let callsAfterRetry = await gitHub.calls.count

        XCTAssertEqual(kept?.item.number, 108, "a failed lookup keeps the link the session already had")
        XCTAssertEqual(callsWithinRetry, 2, "no new lookup inside the retry delay")
        XCTAssertEqual(callsAfterRetry, 3, "retried once the delay has passed")
    }

    func testFailedFirstLookupLinksNothing() async {
        let gitHub = FakeLookup(lookup(open: [108: true]))
        await gitHub.fail()
        let link = await makeUseCase(git: FakeGit(avatars), gitHub: gitHub, clock: Clock())(directory: "/src/api")
        XCTAssertNil(link)
    }

    func testConcurrentPanesOnOneBranchShareOneLookup() async {
        let git = FakeGit(avatars)
        let gitHub = FakeLookup(lookup(heads: [112]))
        await gitHub.hold()
        let resolve = makeUseCase(git: git, gitHub: gitHub, clock: Clock())

        async let first = resolve(directory: "/src/api")
        async let second = resolve(directory: "/src/api/Sources")
        // Let both calls reach the lookup stage before GitHub answers.
        while await git.reads < 2 { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }
        await gitHub.release()
        let links = await [first, second]

        XCTAssertEqual(links.map { $0?.item.number }, [112, 112])
        let count = await gitHub.calls.count
        XCTAssertEqual(count, 1, "the second pane joins the lookup already in flight")
    }

    func testResetForgetsCachedLinks() async {
        let gitHub = FakeLookup(lookup(heads: [112]))
        let resolve = makeUseCase(git: FakeGit(avatars), gitHub: gitHub, clock: Clock())

        _ = await resolve(directory: "/src/api")
        await resolve.reset()
        _ = await resolve(directory: "/src/api")

        let count = await gitHub.calls.count
        XCTAssertEqual(count, 2, "after sign-out nothing from the previous account is reused")
    }
}
