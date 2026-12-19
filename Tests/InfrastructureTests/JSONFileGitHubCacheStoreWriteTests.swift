import XCTest
@testable import Application
@testable import Domain
@testable import Infrastructure

/// When the on-disk GitHub cache writes: a save that changes nothing writes nothing, a changed save
/// is on disk when it returns, `saveOrgs` drops the item lists of repos no longer in the viewer's
/// orgs or own repos, and a file in the earlier pretty-printed format still loads.
///
/// "Did it write?" is observed by deleting the file after a save: an identical save leaves it
/// absent, a changed one recreates it.
final class JSONFileGitHubCacheStoreWriteTests: XCTestCase {
    private var dir: URL!
    private var url: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bosun-cache-write-tests-\(UUID().uuidString)", isDirectory: true)
        url = dir.appendingPathComponent("github-cache.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func store() -> JSONFileGitHubCacheStore { JSONFileGitHubCacheStore(url: url) }

    private var fileExists: Bool { FileManager.default.fileExists(atPath: url.path) }

    private func deleteFile() throws { try FileManager.default.removeItem(at: url) }

    private func repo(_ owner: String, _ name: String, open: Int = 0) -> GitHubRepo {
        GitHubRepo(id: "\(owner)/\(name)", name: name, owner: owner, openIssues: open, openPullRequests: 0)
    }

    private func item(_ number: Int, title: String = "t", repo: String = "acme/app") -> GitHubItem {
        GitHubItem(id: "node-\(number)", number: number, kind: .pullRequest, title: title,
                   state: .open, author: GitHubActor(login: "maya"), createdAt: Date(timeIntervalSince1970: 0),
                   body: "body \(number)", repositoryNameWithOwner: repo)
    }

    private var acme: GitHubOrg {
        GitHubOrg(id: "1", login: "acme", repositories: [repo("acme", "app"), repo("acme", "api")])
    }

    // MARK: - saveItems

    func testIdenticalSaveItemsDoesNotWrite() async throws {
        let cache = store()
        await cache.saveItems([item(1), item(2)], repoKey: "acme/app", kind: .pullRequest)
        try deleteFile()

        await cache.saveItems([item(1), item(2)], repoKey: "acme/app", kind: .pullRequest)

        XCTAssertFalse(fileExists)
    }

    func testSavingAnEmptyListForAnUncachedRepoDoesNotWrite() async throws {
        let cache = store()
        await cache.saveItems([item(1)], repoKey: "acme/app", kind: .pullRequest)
        try deleteFile()

        await cache.saveItems([], repoKey: "acme/api", kind: .issue)

        XCTAssertFalse(fileExists, "a missing list and an empty one are the same cache content")
    }

    func testChangedSaveItemsIsOnDiskWhenItReturns() async throws {
        let cache = store()
        await cache.saveOrgs([acme], viewerRepos: [], login: "maya")
        await cache.saveItems([item(1)], repoKey: "acme/app", kind: .pullRequest)
        try deleteFile()

        await cache.saveItems([item(1, title: "renamed"), item(2)], repoKey: "acme/app", kind: .pullRequest)

        let reader = store()
        let items = await reader.loadItems(repoKey: "acme/app", kind: .pullRequest)
        let orgs = await reader.loadOrgs()
        XCTAssertEqual(items, [item(1, title: "renamed"), item(2)])
        XCTAssertEqual(orgs, [acme], "the rewrite keeps the rest of the cache")
    }

    func testIdenticalSavesAfterAChangeStillDoNotWrite() async throws {
        let cache = store()
        await cache.saveItems([item(1)], repoKey: "acme/app", kind: .pullRequest)
        await cache.saveItems([item(1), item(2)], repoKey: "acme/app", kind: .pullRequest)
        try deleteFile()

        for _ in 0..<140 {
            await cache.saveItems([item(1), item(2)], repoKey: "acme/app", kind: .pullRequest)
        }

        XCTAssertFalse(fileExists)
    }

    // MARK: - saveOrgs

    func testIdenticalSaveOrgsDoesNotWrite() async throws {
        let cache = store()
        await cache.saveOrgs([acme], viewerRepos: [repo("maya", "dotfiles")], login: "maya")
        try deleteFile()

        await cache.saveOrgs([acme], viewerRepos: [repo("maya", "dotfiles")], login: "maya")

        XCTAssertFalse(fileExists)
    }

    func testChangedSaveOrgsIsOnDiskWhenItReturns() async throws {
        let cache = store()
        await cache.saveOrgs([acme], viewerRepos: [], login: "maya")
        try deleteFile()

        let updated = [repo("maya", "dotfiles", open: 2)]
        await cache.saveOrgs([acme], viewerRepos: updated, login: "maya")

        let repos = await store().loadViewerRepos()
        XCTAssertEqual(repos, updated)
    }

    func testTheSameOrgsUnderAnotherLoginWrite() async throws {
        let cache = store()
        await cache.saveOrgs([acme], viewerRepos: [], login: "maya")
        try deleteFile()

        await cache.saveOrgs([acme], viewerRepos: [], login: "alex")

        let login = await store().cachedLogin()
        XCTAssertEqual(login, "alex")
    }

    // MARK: - Pruning

    func testSaveOrgsDropsTheListsOfAReposNoLongerInScope() async throws {
        let cache = store()
        let gone = repo("acme", "old")
        let withOld = GitHubOrg(id: "1", login: "acme", repositories: [repo("acme", "app"), gone])
        await cache.saveOrgs([withOld], viewerRepos: [repo("maya", "dotfiles")], login: "maya")
        await cache.saveItems([item(1)], repoKey: "acme/app", kind: .pullRequest)
        await cache.saveItems((10..<40).map { item($0, repo: "acme/old") }, repoKey: "acme/old", kind: .pullRequest)
        await cache.saveItems([item(50, repo: "acme/old")], repoKey: "acme/old", kind: .issue)
        await cache.saveItems([item(60, repo: "maya/dotfiles")], repoKey: "maya/dotfiles", kind: .issue)
        let sizeBefore = try fileSize()

        // `acme/old` left the org.
        let withoutOld = GitHubOrg(id: "1", login: "acme", repositories: [repo("acme", "app")])
        await cache.saveOrgs([withoutOld], viewerRepos: [repo("maya", "dotfiles")], login: "maya")

        let reader = store()
        let oldPRs = await reader.loadItems(repoKey: "acme/old", kind: .pullRequest)
        let oldIssues = await reader.loadItems(repoKey: "acme/old", kind: .issue)
        let appPRs = await reader.loadItems(repoKey: "acme/app", kind: .pullRequest)
        let ownIssues = await reader.loadItems(repoKey: "maya/dotfiles", kind: .issue)
        XCTAssertTrue(oldPRs.isEmpty)
        XCTAssertTrue(oldIssues.isEmpty)
        XCTAssertEqual(appPRs, [item(1)], "an org repo's list stays")
        XCTAssertEqual(ownIssues, [item(60, repo: "maya/dotfiles")], "a viewer repo's list stays")
        XCTAssertLessThan(try fileSize(), sizeBefore)
    }

    func testSaveOrgsWithUnchangedOrgsStillWritesWhenItPrunes() async throws {
        let cache = store()
        await cache.saveOrgs([acme], viewerRepos: [], login: "maya")
        // A list saved for a repo outside the orgs (e.g. its repo vanished between two org loads).
        await cache.saveItems([item(1, repo: "acme/old")], repoKey: "acme/old", kind: .pullRequest)
        try deleteFile()

        await cache.saveOrgs([acme], viewerRepos: [], login: "maya")

        XCTAssertTrue(fileExists, "dropping a list is a change, so it must reach disk")
        let oldPRs = await store().loadItems(repoKey: "acme/old", kind: .pullRequest)
        XCTAssertTrue(oldPRs.isEmpty)
    }

    // MARK: - Format

    /// The previous adapter wrote the same snapshot pretty-printed with sorted keys.
    func testAPrettyPrintedFileFromTheEarlierFormatStillLoads() async throws {
        struct EarlierSnapshot: Encodable {
            let login: String?
            let orgs: [GitHubOrg]
            let viewerRepos: [GitHubRepo]
            let items: [String: [GitHubItem]]
        }
        let viewerRepos = [repo("maya", "dotfiles")]
        let earlier = EarlierSnapshot(login: "maya", orgs: [acme], viewerRepos: viewerRepos,
                                      items: ["acme/app#pullRequest": [item(1), item(2)]])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try encoder.encode(earlier).write(to: url)

        let cache = store()
        let login = await cache.cachedLogin()
        let orgs = await cache.loadOrgs()
        let repos = await cache.loadViewerRepos()
        let items = await cache.loadItems(repoKey: "acme/app", kind: .pullRequest)
        XCTAssertEqual(login, "maya")
        XCTAssertEqual(orgs, [acme])
        XCTAssertEqual(repos, viewerRepos)
        XCTAssertEqual(items, [item(1), item(2)])
    }

    private func fileSize() throws -> Int {
        try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
    }
}
