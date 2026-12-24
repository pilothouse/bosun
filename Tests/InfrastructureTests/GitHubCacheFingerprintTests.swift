import XCTest
import Application
import Domain
import Infrastructure

/// `GitHubItem.updatedAt` and `blockedByTotal` were added after users already had a
/// `github-cache.json` on disk. An older file must still load (a refresh then fetches those rows in
/// full once, since nothing proves they're current), and new values must survive a round trip so the
/// next launch's refresh can skip unchanged items.
final class GitHubCacheFingerprintTests: XCTestCase {
    private var dir: URL!
    private var url: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bosun-cache-fingerprint-\(UUID().uuidString)", isDirectory: true)
        url = dir.appendingPathComponent("github-cache.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testCacheFileWrittenBeforeFingerprintsStillLoads() async throws {
        let oldFile = """
        {"login":"maya","orgs":[],"viewerRepos":[],"items":{"maya/app#issue":[
          {"id":"I_1","number":7,"kind":"issue","title":"Old row","state":"open",
           "author":{"login":"maya"},"createdAt":0,"body":"","repositoryNameWithOwner":"maya/app",
           "labels":[],"isDraft":false,"comments":[],"checks":[],"tasks":[],"blockedBy":[3]}
        ]}}
        """
        try Data(oldFile.utf8).write(to: url)

        let items = await JSONFileGitHubCacheStore(url: url).loadItems(repoKey: "maya/app", kind: .issue)

        XCTAssertEqual(items.map(\.number), [7], "the old row decodes instead of reading as a cold cache")
        XCTAssertNil(items.first?.updatedAt)
        XCTAssertNil(items.first?.blockedByTotal)
    }

    func testFingerprintFieldsRoundTripAcrossInstances() async {
        let stamp = Date(timeIntervalSince1970: 1_766_520_000)
        let item = GitHubItem(id: "I_2", number: 8, kind: .issue, title: "t", state: .open,
                              author: GitHubActor(login: "maya"), createdAt: Date(timeIntervalSince1970: 0),
                              body: "", repositoryNameWithOwner: "maya/app",
                              updatedAt: stamp, blockedByTotal: 2)
        await JSONFileGitHubCacheStore(url: url).saveItems([item], repoKey: "maya/app", kind: .issue)

        let reloaded = await JSONFileGitHubCacheStore(url: url).loadItems(repoKey: "maya/app", kind: .issue)

        XCTAssertEqual(reloaded.first?.updatedAt, stamp, "the stamp compares equal after a round trip")
        XCTAssertEqual(reloaded.first?.blockedByTotal, 2)
    }
}
