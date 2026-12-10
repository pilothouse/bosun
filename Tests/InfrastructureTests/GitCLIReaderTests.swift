import XCTest
import Application
import Domain
@testable import Infrastructure

/// Drives `GitCLIReader` against real git repositories in a temporary folder: the branch and origin
/// of a checkout (worktrees included), and nil for everything that has no branch to link.
final class GitCLIReaderTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitCLIReaderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testCheckoutReportsBranchAndOrigin() async throws {
        let repo = try makeRepo("api", branch: "feat/avatars-108", origin: "git@github.com:acme/api.git")
        let workspace = await GitCLIReader().workspace(at: repo.path)
        XCTAssertEqual(workspace, GitWorkspace(branch: "feat/avatars-108", originURL: "git@github.com:acme/api.git"))
    }

    func testSubfolderOfACheckoutReportsItsBranch() async throws {
        let repo = try makeRepo("api", branch: "fix/chips-159", origin: "https://github.com/acme/api.git")
        let sources = repo.appendingPathComponent("Sources")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        let workspace = await GitCLIReader().workspace(at: sources.path)
        XCTAssertEqual(workspace?.branch, "fix/chips-159")
    }

    func testFolderOutsideGitIsNil() async {
        let workspace = await GitCLIReader().workspace(at: root.path)
        XCTAssertNil(workspace)
    }

    func testMissingFolderIsNil() async {
        let workspace = await GitCLIReader().workspace(at: root.appendingPathComponent("gone").path)
        XCTAssertNil(workspace)
    }

    func testCheckoutWithoutOriginIsNil() async throws {
        let repo = try makeRepo("api", branch: "feat/x", origin: nil)
        let workspace = await GitCLIReader().workspace(at: repo.path)
        XCTAssertNil(workspace)
    }

    func testDetachedHeadIsNil() async throws {
        let repo = try makeRepo("api", branch: "feat/x", origin: "https://github.com/acme/api.git")
        try git(["commit", "--allow-empty", "-m", "first"], in: repo)
        try git(["checkout", "--quiet", "--detach"], in: repo)
        let workspace = await GitCLIReader().workspace(at: repo.path)
        XCTAssertNil(workspace)
    }

    func testWorktreeReportsItsOwnBranch() async throws {
        let repo = try makeRepo("api", branch: "main", origin: "https://github.com/acme/api.git")
        try git(["commit", "--allow-empty", "-m", "first"], in: repo)
        let worktree = root.appendingPathComponent("api-108")
        try git(["worktree", "add", "--quiet", "-b", "feat/avatars-108", worktree.path], in: repo)

        let workspace = await GitCLIReader().workspace(at: worktree.path)

        XCTAssertEqual(workspace, GitWorkspace(branch: "feat/avatars-108",
                                               originURL: "https://github.com/acme/api.git"))
    }

    // MARK: Helpers

    private func makeRepo(_ name: String, branch: String, origin: String?) throws -> URL {
        let repo = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "--quiet", "-b", branch], in: repo)
        if let origin { try git(["remote", "add", "origin", origin], in: repo) }
        return repo
    }

    /// Runs git with the user's global/system config switched off, so signing or hooks configured
    /// on this machine can't change what the fixture repos look like.
    private func git(_ arguments: [String], in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", directory.path,
                             "-c", "user.name=Test", "-c", "user.email=test@example.com",
                             "-c", "commit.gpgsign=false"] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " ")) failed")
    }
}
