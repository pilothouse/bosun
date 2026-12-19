import XCTest
@testable import Domain

/// The pure rule behind the GitHub cache's pruning: a per-repo item list (keyed `owner/name#kind`)
/// stays only while its repo is one of the viewer's org repos or own repos. Repos match on the exact
/// `owner/name` the data layer builds every key from.
final class GitHubCachePruneTests: XCTestCase {
    private func repo(_ owner: String, _ name: String) -> GitHubRepo {
        GitHubRepo(id: "\(owner)/\(name)", name: name, owner: owner, openIssues: 0, openPullRequests: 0)
    }

    private func org(_ login: String, repos: [GitHubRepo]) -> GitHubOrg {
        GitHubOrg(id: login, login: login, repositories: repos)
    }

    // MARK: - Keys

    func testItemsKeyJoinsRepoAndKind() {
        XCTAssertEqual(GitHubCachePrune.itemsKey(repoKey: "acme/app", kind: .pullRequest), "acme/app#pullRequest")
        XCTAssertEqual(GitHubCachePrune.itemsKey(repoKey: "acme/app", kind: .issue), "acme/app#issue")
    }

    func testRepoKeyOfAnItemsKeyIsTheOwnerAndName() {
        XCTAssertEqual(GitHubCachePrune.repoKey(ofItemsKey: "acme/app#issue"), "acme/app")
        XCTAssertEqual(GitHubCachePrune.repoKey(ofItemsKey: "acme/app.v2#pullRequest"), "acme/app.v2")
    }

    func testRepoKeyRoundTripsEveryKind() {
        for kind in [GitHubItemKind.issue, .pullRequest] {
            let key = GitHubCachePrune.itemsKey(repoKey: "acme/my-app", kind: kind)
            XCTAssertEqual(GitHubCachePrune.repoKey(ofItemsKey: key), "acme/my-app")
        }
    }

    func testAKeyWithoutAKindIsAllRepo() {
        XCTAssertEqual(GitHubCachePrune.repoKey(ofItemsKey: "acme/app"), "acme/app")
    }

    // MARK: - Pruning

    func testKeepsListsOfOrgReposAndViewerRepos() {
        let items = ["acme/app#issue": 1, "acme/app#pullRequest": 2, "maya/dotfiles#issue": 3]
        let kept = GitHubCachePrune.pruned(items, orgs: [org("acme", repos: [repo("acme", "app")])],
                                           viewerRepos: [repo("maya", "dotfiles")])
        XCTAssertEqual(kept, items)
    }

    func testDropsBothListsOfARepoNoLongerInScope() {
        let items = ["acme/app#issue": 1, "acme/old#issue": 2, "acme/old#pullRequest": 3]
        let kept = GitHubCachePrune.pruned(items, orgs: [org("acme", repos: [repo("acme", "app")])],
                                           viewerRepos: [])
        XCTAssertEqual(kept, ["acme/app#issue": 1])
    }

    func testTheSameRepoNameUnderAnotherOwnerIsOutOfScope() {
        let items = ["globex/app#issue": 1]
        let kept = GitHubCachePrune.pruned(items, orgs: [org("acme", repos: [repo("acme", "app")])],
                                           viewerRepos: [])
        XCTAssertTrue(kept.isEmpty)
    }

    func testNoOrgsAndNoViewerReposDropsEverything() {
        let kept = GitHubCachePrune.pruned(["acme/app#issue": 1, "maya/dotfiles#pullRequest": 2],
                                           orgs: [], viewerRepos: [])
        XCTAssertTrue(kept.isEmpty)
    }

    func testAnOrgWithoutReposKeepsNothingOfItsOwn() {
        let kept = GitHubCachePrune.pruned(["acme/app#issue": 1], orgs: [org("acme", repos: [])],
                                           viewerRepos: [])
        XCTAssertTrue(kept.isEmpty)
    }
}
