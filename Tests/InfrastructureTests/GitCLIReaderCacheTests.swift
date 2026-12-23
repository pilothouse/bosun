import XCTest
import Application
import Domain
@testable import Infrastructure

/// `GitCLIReader` asks git about a folder once and then only when something changed (#160): the HEAD
/// path once per folder, the branch again only when HEAD's bytes change, the origin (and "not a
/// checkout") again after `GitReadPolicy.lifetime`. A read that timed out or couldn't start is not an
/// answer and isn't remembered. Git runs through an injected runner that counts the spawns, so no test
/// waits on a process.
final class GitCLIReaderCacheTests: XCTestCase {
    private var root: URL!
    private var head: URL!
    private var git: FakeGit!
    private var clock: TestClock!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitCLIReaderCacheTests-\(UUID().uuidString)", isDirectory: true)
        let gitDir = root.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        head = gitDir.appendingPathComponent("HEAD")
        try writeHead("main")
        git = FakeGit(headPath: head.path)
        clock = TestClock()
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func makeReader() -> GitCLIReader {
        let git = git!
        let clock = clock!
        return GitCLIReader(timeout: 2, now: { clock.now() }, runner: { _, arguments in git.answer(arguments) })
    }

    /// Git rewrites HEAD through a lock file and a rename; an atomic write does the same.
    private func writeHead(_ branch: String) throws {
        try Data("ref: refs/heads/\(branch)\n".utf8).write(to: head, options: .atomic)
    }

    func testFiftyReadsOfAnUnchangedCheckoutRunGitThreeTimes() async {
        let reader = makeReader()
        var answers: [GitWorkspace?] = []
        for _ in 0..<50 { answers.append(await reader.workspace(at: root.path)) }

        let expected = GitWorkspace(branch: "main", originURL: "https://github.com/acme/api.git")
        XCTAssertEqual(answers, Array(repeating: expected, count: 50))
        XCTAssertEqual(git.calls, ["rev-parse", "symbolic-ref", "remote"], "one of each, then the cache")
    }

    func testABranchSwitchIsReadAtTheNextPrompt() async throws {
        let reader = makeReader()
        _ = await reader.workspace(at: root.path)

        try writeHead("feat/avatars-108")
        git.branch = "feat/avatars-108"
        let after = await reader.workspace(at: root.path)

        XCTAssertEqual(after?.branch, "feat/avatars-108")
        XCTAssertEqual(git.count("symbolic-ref"), 2)
        XCTAssertEqual(git.count("rev-parse"), 1, "the HEAD path is still known")
    }

    func testTheOriginIsReadAgainOnceItsLifetimeIsOver() async {
        let reader = makeReader()
        _ = await reader.workspace(at: root.path)
        git.origin = "git@github.com:acme/renamed.git"

        clock.advance(GitReadPolicy.lifetime - 1)
        let early = await reader.workspace(at: root.path)
        clock.advance(1)
        let late = await reader.workspace(at: root.path)

        XCTAssertEqual(early?.originURL, "https://github.com/acme/api.git")
        XCTAssertEqual(late?.originURL, "git@github.com:acme/renamed.git")
        XCTAssertEqual(git.count("symbolic-ref"), 1, "the branch is kept while HEAD is unchanged")
    }

    func testAFolderOutsideGitIsAskedAgainOnlyAfterTheLifetime() async {
        git.headPath = nil
        let reader = makeReader()
        for _ in 0..<10 { _ = await reader.workspace(at: root.path) }
        XCTAssertEqual(git.calls, ["rev-parse"])

        clock.advance(GitReadPolicy.lifetime)
        _ = await reader.workspace(at: root.path)
        XCTAssertEqual(git.calls, ["rev-parse", "rev-parse"])
    }

    func testADetachedHeadIsNotAskedAgainWhileHeadIsUnchanged() async throws {
        // Detaching writes the commit itself into HEAD.
        try Data("3f786850e387550fdab836ed7e6dc881de23001b\n".utf8).write(to: head, options: .atomic)
        git.branch = nil
        let reader = makeReader()
        for _ in 0..<5 {
            let detached = await reader.workspace(at: root.path)
            XCTAssertNil(detached)
        }
        XCTAssertEqual(git.calls, ["rev-parse", "symbolic-ref"])

        try writeHead("main")
        git.branch = "main"
        let reattached = await reader.workspace(at: root.path)
        XCTAssertEqual(reattached?.branch, "main")
    }

    func testFoldersInOneCheckoutShareTheBranchAndOriginReads() async throws {
        let sources = root.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        let reader = makeReader()

        _ = await reader.workspace(at: root.path)
        let nested = await reader.workspace(at: sources.path)

        XCTAssertEqual(nested?.branch, "main")
        XCTAssertEqual(git.calls, ["rev-parse", "symbolic-ref", "remote", "rev-parse"])
    }

    func testAVanishedCheckoutIsAskedAgain() async throws {
        let reader = makeReader()
        _ = await reader.workspace(at: root.path)
        try FileManager.default.removeItem(at: head)
        git.headPath = nil

        let gone = await reader.workspace(at: root.path)

        XCTAssertNil(gone)
        XCTAssertEqual(git.count("rev-parse"), 2)
    }

    /// On a volume with whole-second times (HFS+, SMB, exFAT) two switches within a second between
    /// names of the same length can leave HEAD's inode, size and modification time as they were. Its
    /// bytes still differ.
    func testASwitchThatKeepsHeadsInodeSizeAndTimeIsStillSeen() async throws {
        let second = Date(timeIntervalSince1970: 1_700_000_000)
        try writeHead("feat/aaaa")
        try FileManager.default.setAttributes([.modificationDate: second], ofItemAtPath: head.path)
        git.branch = "feat/aaaa"
        let reader = makeReader()
        _ = await reader.workspace(at: root.path)

        let handle = try FileHandle(forWritingTo: head)   // in place: same inode, same size
        try handle.write(contentsOf: Data("ref: refs/heads/feat/bbbb\n".utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: second], ofItemAtPath: head.path)
        git.branch = "feat/bbbb"
        let after = await reader.workspace(at: root.path)

        XCTAssertEqual(after?.branch, "feat/bbbb")
    }

    /// A read that timed out (or couldn't start) says nothing about the folder: the next prompt asks
    /// again instead of taking "not a checkout" / "no origin" for a lifetime.
    func testATimedOutReadIsAskedAgainAtTheNextPrompt() async {
        git.failOnce("rev-parse")
        let reader = makeReader()

        let first = await reader.workspace(at: root.path)
        let second = await reader.workspace(at: root.path)

        XCTAssertNil(first)
        XCTAssertEqual(second?.branch, "main")
        XCTAssertEqual(git.count("rev-parse"), 2)
    }

    func testATimedOutOriginIsAskedAgainAtTheNextPrompt() async {
        git.failOnce("remote")
        let reader = makeReader()

        let first = await reader.workspace(at: root.path)
        let second = await reader.workspace(at: root.path)

        XCTAssertNil(first)
        XCTAssertEqual(second?.originURL, "https://github.com/acme/api.git")
        XCTAssertEqual(git.count("remote"), 2)
        XCTAssertEqual(git.count("symbolic-ref"), 1, "the branch answer is kept")
    }

    // MARK: Real git

    /// The live runner against a checkout written by hand (no helper process): a relative
    /// `--git-path` answer resolves against the folder, and a switch shows at the next read.
    func testRealGitSeesABranchSwitchThroughTheHeadFile() async throws {
        let gitDir = root.appendingPathComponent(".git", isDirectory: true)
        for folder in ["objects", "refs/heads"] {
            try FileManager.default.createDirectory(at: gitDir.appendingPathComponent(folder),
                                                    withIntermediateDirectories: true)
        }
        try Data("""
            [core]
            \trepositoryformatversion = 0
            \tbare = false
            [remote "origin"]
            \turl = https://github.com/acme/api.git
            """.utf8).write(to: gitDir.appendingPathComponent("config"))
        let sources = root.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        let reader = GitCLIReader(timeout: 5)

        let before = await reader.workspace(at: sources.path)
        try writeHead("fix/chips-159")
        let after = await reader.workspace(at: sources.path)

        XCTAssertEqual(before, GitWorkspace(branch: "main", originURL: "https://github.com/acme/api.git"))
        XCTAssertEqual(after?.branch, "fix/chips-159")
    }
}

/// Answers the three git reads the way the CLI would — an answer is `.output`, git's error exit is
/// `.refused` — and records which ones ran (by subcommand). `failOnce` makes the next read of a
/// subcommand time out (`.unavailable`). `xcode-select` (the git lookup when Homebrew's git is missing)
/// answers a path and isn't recorded.
private final class FakeGit: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var state: (headPath: String?, branch: String?, origin: String?)
    private var timeouts: Set<String> = []

    init(headPath: String) {
        state = (headPath, "main", "https://github.com/acme/api.git")
    }

    var calls: [String] { lock.withLock { recorded } }
    func count(_ subcommand: String) -> Int { calls.filter { $0 == subcommand }.count }

    var headPath: String? {
        get { lock.withLock { state.headPath } }
        set { lock.withLock { state.headPath = newValue } }
    }
    var branch: String? {
        get { lock.withLock { state.branch } }
        set { lock.withLock { state.branch = newValue } }
    }
    var origin: String? {
        get { lock.withLock { state.origin } }
        set { lock.withLock { state.origin = newValue } }
    }

    func failOnce(_ subcommand: String) { lock.withLock { _ = timeouts.insert(subcommand) } }

    func answer(_ arguments: [String]) -> GitCLIReader.Reply {
        guard arguments.first == "-C", arguments.count > 2 else { return .output("/Library/Developer/CommandLineTools") }
        let subcommand = arguments[2]
        return lock.withLock {
            recorded.append(subcommand)
            if timeouts.remove(subcommand) != nil { return .unavailable }
            let text: String?
            switch subcommand {
            case "rev-parse": text = state.headPath
            case "symbolic-ref": text = state.branch
            case "remote": text = state.origin
            default: text = nil
            }
            return text.map(GitCLIReader.Reply.output) ?? .refused
        }
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000_000)
    func now() -> Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
}
