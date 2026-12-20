import XCTest
import Application
import Domain
import Infrastructure

/// `GitHubItem.blockedBy` was added after users already had a `github-cache.json` on disk. An
/// older file (no `blockedBy` key) must still load — otherwise the hydrate-then-delta launch would
/// start cold — and a new value must survive a round trip so a relaunch shows the ⊘ tree at once.
final class GitHubCacheBlockedByTests: XCTestCase {
    private var dir: URL!
    private var url: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bosun-cache-blocked-\(UUID().uuidString)", isDirectory: true)
        url = dir.appendingPathComponent("github-cache.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testCacheFileWrittenBeforeBlockedByStillLoads() async throws {
        // The item shape an older build wrote: every key it knew, and no `blockedBy`.
        let oldFile = """
        {"login":"maya","orgs":[],"viewerRepos":[],"items":{"maya/app#issue":[
          {"id":"I_1","number":7,"kind":"issue","title":"Old row","state":"open",
           "author":{"login":"maya"},"createdAt":0,"body":"","repositoryNameWithOwner":"maya/app",
           "labels":[],"isDraft":false,"comments":[],"checks":[],"tasks":[],"parentNumber":3}
        ]}}
        """
        try Data(oldFile.utf8).write(to: url)

        let items = await JSONFileGitHubCacheStore(url: url).loadItems(repoKey: "maya/app", kind: .issue)

        XCTAssertEqual(items.map(\.number), [7], "the old row decodes instead of reading as a cold cache")
        XCTAssertNil(items.first?.blockedBy)
        XCTAssertEqual(items.first?.parentNumber, 3)
    }

    func testBlockedByRoundTripsAcrossInstances() async {
        let item = GitHubItem(id: "I_2", number: 8, kind: .issue, title: "t", state: .open,
                              author: GitHubActor(login: "maya"), createdAt: Date(timeIntervalSince1970: 0),
                              body: "", repositoryNameWithOwner: "maya/app", blockedBy: [5, 6])
        await JSONFileGitHubCacheStore(url: url).saveItems([item], repoKey: "maya/app", kind: .issue)

        let reloaded = await JSONFileGitHubCacheStore(url: url).loadItems(repoKey: "maya/app", kind: .issue)

        XCTAssertEqual(reloaded.first?.blockedBy, [5, 6])
    }
}
