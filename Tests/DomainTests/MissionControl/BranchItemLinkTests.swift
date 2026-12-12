import XCTest
@testable import Domain

/// Contract tests for `BranchItemLink`: which issue/PR a session's git branch links to, and for the
/// branch-aware `SessionItemLink.resolve` that ranks a pin over the branch over the tab title.
final class BranchItemLinkTests: XCTestCase {

    // MARK: Numbers in a branch name

    func testRealBranchNamesYieldTheirIssueNumber() {
        XCTAssertEqual(BranchItemLink.numbers(inBranch: "perf/125-height-resize"), [125])
        XCTAssertEqual(BranchItemLink.numbers(inBranch: "feat/avatars-108"), [108])
        XCTAssertEqual(BranchItemLink.numbers(inBranch: "fix/chips-159"), [159])
    }

    func testUnderscoreSeparatesTokens() {
        XCTAssertEqual(BranchItemLink.numbers(inBranch: "fix_42_crash"), [42])
    }

    func testLeadingZeroIsNotAnIssueNumber() {
        XCTAssertEqual(BranchItemLink.numbers(inBranch: "rc-050"), [])
        XCTAssertEqual(BranchItemLink.numbers(inBranch: "feat/0-x"), [])
    }

    func testBranchWithoutNumbersYieldsNone() {
        XCTAssertEqual(BranchItemLink.numbers(inBranch: "main"), [])
        XCTAssertEqual(BranchItemLink.numbers(inBranch: "feat/session-branch-link"), [])
    }

    func testDottedVersionIsNotAnIssueNumber() {
        XCTAssertEqual(BranchItemLink.numbers(inBranch: "release/1.4"), [])
    }

    func testMixedLetterTokenIsNotAnIssueNumber() {
        XCTAssertEqual(BranchItemLink.numbers(inBranch: "feat/v2-api"), [])
    }

    func testRepeatedNumberCountsOnce() {
        XCTAssertEqual(BranchItemLink.numbers(inBranch: "fix/12-again-12"), [12])
    }

    func testAtMostThreeCandidatesInBranchOrder() {
        XCTAssertEqual(BranchItemLink.numbers(inBranch: "deps/bump-4-17-21-9"), [4, 17, 21])
    }

    func testNumberTooLargeForIntIsIgnored() {
        XCTAssertEqual(BranchItemLink.numbers(inBranch: "fix/99999999999999999999999-7"), [7])
    }

    // MARK: GitHub repo from a remote URL

    func testGitHubRemoteURLFormsYieldOwnerAndName() {
        let expected = GitHubRepoName(owner: "acme", name: "api")
        let urls = [
            "git@github.com:acme/api.git",
            "git@github.com:acme/api",
            "ssh://git@github.com/acme/api.git",
            "ssh://git@github.com:22/acme/api.git",
            "https://github.com/acme/api.git",
            "https://github.com/acme/api",
            "https://github.com/acme/api/",
            "https://token@github.com/acme/api.git",
            "https://x-access-token:secret@github.com/acme/api.git",
            "git://github.com/acme/api.git"
        ]
        for url in urls {
            XCTAssertEqual(BranchItemLink.gitHubRepo(fromRemoteURL: url), expected, url)
        }
    }

    func testHostMatchesCaseInsensitivelyAndKeepsPathCase() {
        XCTAssertEqual(BranchItemLink.gitHubRepo(fromRemoteURL: "https://GitHub.com/Acme/API.git"),
                       GitHubRepoName(owner: "Acme", name: "API"))
    }

    func testNonGitHubRemotesYieldNil() {
        let urls = [
            "git@gitlab.com:acme/api.git",
            "https://gitlab.com/acme/api.git",
            "https://github.com.evil.example/acme/api.git",
            "https://github.com/acme",
            "https://github.com/acme/api/tree/main",
            "/Users/me/src/api",
            "file:///Users/me/src/api",
            ""
        ]
        for url in urls {
            XCTAssertNil(BranchItemLink.gitHubRepo(fromRemoteURL: url), url)
        }
    }

    func testRepoNameJoinsOwnerAndName() {
        XCTAssertEqual(GitHubRepoName(owner: "acme", name: "api").nameWithOwner, "acme/api")
    }

    // MARK: Picking the item

    private func lookup(defaultBranch: String? = "main",
                        heads: [BranchHeadPullRequest] = [],
                        open: [Int: Bool] = [:]) -> BranchLookup {
        BranchLookup(repo: "acme/api", defaultBranch: defaultBranch,
                     headPullRequests: heads, isOpenByNumber: open)
    }

    func testDefaultBranchLinksNothing() {
        let result = BranchItemLink.pick(branch: "main",
                                         lookup: lookup(heads: [.init(number: 5, isCrossRepository: false)]))
        XCTAssertNil(result)
    }

    func testSameRepoHeadPullRequestLinks() {
        let result = BranchItemLink.pick(branch: "feat/avatars",
                                         lookup: lookup(heads: [.init(number: 5, isCrossRepository: false)]))
        XCTAssertEqual(result, BranchLink(item: MissionItemRef(repo: "acme/api", number: 5),
                                          branch: "feat/avatars", isPullRequestHead: true))
    }

    func testForkPullRequestIsIgnored() {
        let result = BranchItemLink.pick(branch: "feat/avatars",
                                         lookup: lookup(heads: [.init(number: 5, isCrossRepository: true)]))
        XCTAssertNil(result)
    }

    func testTwoHeadPullRequestsLinkTheLowestNumber() {
        let heads = [BranchHeadPullRequest(number: 9, isCrossRepository: false),
                     BranchHeadPullRequest(number: 4, isCrossRepository: false)]
        XCTAssertEqual(BranchItemLink.pick(branch: "feat/x", lookup: lookup(heads: heads))?.item.number, 4)
    }

    func testHeadPullRequestBeatsNumberInBranch() {
        let result = BranchItemLink.pick(branch: "feat/avatars-108",
                                         lookup: lookup(heads: [.init(number: 112, isCrossRepository: false)],
                                                        open: [108: true]))
        XCTAssertEqual(result?.item.number, 112)
        XCTAssertEqual(result?.isPullRequestHead, true)
    }

    func testOpenNumberInBranchLinks() {
        let result = BranchItemLink.pick(branch: "feat/avatars-108", lookup: lookup(open: [108: true]))
        XCTAssertEqual(result, BranchLink(item: MissionItemRef(repo: "acme/api", number: 108),
                                          branch: "feat/avatars-108", isPullRequestHead: false))
    }

    func testClosedNumberLinksNothing() {
        XCTAssertNil(BranchItemLink.pick(branch: "feat/avatars-108", lookup: lookup(open: [108: false])))
    }

    func testUnknownNumberLinksNothing() {
        XCTAssertNil(BranchItemLink.pick(branch: "feat/avatars-108", lookup: lookup(open: [:])))
    }

    func testTwoOpenNumbersLinkNothing() {
        XCTAssertNil(BranchItemLink.pick(branch: "fix/12-and-40", lookup: lookup(open: [12: true, 40: true])))
    }

    func testOneOpenAmongClosedNumbersLinks() {
        let result = BranchItemLink.pick(branch: "fix/12-and-40", lookup: lookup(open: [12: false, 40: true]))
        XCTAssertEqual(result?.item.number, 40)
    }

    func testRepoWithoutDefaultBranchStillLinks() {
        let result = BranchItemLink.pick(branch: "fix/7", lookup: lookup(defaultBranch: nil, open: [7: true]))
        XCTAssertEqual(result?.item.key, "acme/api#7")
    }

    // MARK: Cache lifetimes

    func testPullRequestHeadLinkLivesLongest() {
        let link = BranchLink(item: MissionItemRef(repo: "acme/api", number: 5), branch: "b", isPullRequestHead: true)
        XCTAssertEqual(BranchItemLink.lifetime(of: link), 600)
    }

    func testIssueLinkIsRecheckedSoonerSoItMovesToItsPullRequest() {
        let link = BranchLink(item: MissionItemRef(repo: "acme/api", number: 5), branch: "b", isPullRequestHead: false)
        XCTAssertEqual(BranchItemLink.lifetime(of: link), 120)
    }

    func testNoLinkIsRecheckedLikeAnIssueLink() {
        XCTAssertEqual(BranchItemLink.lifetime(of: nil), 120)
    }

    func testFailedLookupRetriesAfterAMinute() {
        XCTAssertEqual(BranchItemLink.failureRetryDelay, 60)
    }

    // MARK: Session link order: pin > branch > title

    private let items = [MissionItemRef(repo: "acme/web", number: 40)]
    private let branchLink = BranchLink(item: MissionItemRef(repo: "acme/api", number: 108),
                                        branch: "feat/avatars-108", isPullRequestHead: false)

    func testPinBeatsBranchAndTitle() {
        let link = SessionItemLink.resolve(manual: "acme/api#1", branch: branchLink, title: "#40", items: items)
        XCTAssertEqual(link, SessionLink(key: "acme/api#1", reason: .pinned))
    }

    func testBranchBeatsTitle() {
        let link = SessionItemLink.resolve(manual: nil, branch: branchLink, title: "#40", items: items)
        XCTAssertEqual(link, SessionLink(key: "acme/api#108", reason: .branch("feat/avatars-108")))
    }

    func testTitleLinksWhenThereIsNoBranchLink() {
        let link = SessionItemLink.resolve(manual: nil, branch: nil, title: "#40", items: items)
        XCTAssertEqual(link, SessionLink(key: "acme/web#40", reason: .title))
    }

    func testNothingLinksWithoutPinBranchOrTitleMatch() {
        XCTAssertNil(SessionItemLink.resolve(manual: nil, branch: nil, title: "zsh", items: items))
    }

    func testLegacyResolveStillReturnsTheKeyWithoutABranch() {
        XCTAssertEqual(SessionItemLink.resolve(manual: nil, title: "#40", items: items), "acme/web#40")
    }
}
