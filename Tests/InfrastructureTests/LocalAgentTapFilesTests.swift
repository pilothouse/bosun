import XCTest
import Domain
@testable import Infrastructure

/// Reading a local Claude Code session in place (#156) against a scratch config folder. The "running
/// Claude" is this test process itself (its pid is alive), as a search hands it over: registered under a
/// session and tied to its start by `identify`. A `/bin/sleep` that is stopped stands in for one that exited.
final class LocalAgentTapFilesTests: XCTestCase {
    private var config: URL!
    private let files = LocalAgentTapFiles()

    override func setUpWithError() throws {
        config = FileManager.default.temporaryDirectory.appendingPathComponent("AgentTapFiles-\(UUID().uuidString)")
        for dir in ["sessions", "projects/-w", "projects/-v"] {
            try FileManager.default.createDirectory(at: config.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: config)
    }

    private func register(_ pid: Int32, session: String) throws {
        try Data(#"{"pid":\#(pid),"sessionId":"\#(session)","cwd":"/w"}"#.utf8)
            .write(to: config.appendingPathComponent("sessions/\(pid).json"))
    }

    private func writeTranscript(_ session: String, _ text: String, project: String = "-w") throws {
        try Data(text.utf8).write(to: config.appendingPathComponent("projects/\(project)/\(session).jsonl"))
    }

    /// This test process as a search hands it over: registered under `session`, then identified.
    private func me(registeredAs session: String = "s1") async throws -> ClaudeProcess {
        try register(getpid(), session: session)
        let identified = await files.identify(ClaudeProcess(pid: getpid(), configDirectory: config.path), sessionId: session)
        return try XCTUnwrap(identified)
    }

    private var sessionFile: String { config.appendingPathComponent("sessions/\(getpid()).json").path }

    private let line = #"{"type":"assistant","message":{"content":[]}}"# + "\n"

    // MARK: Reading

    func testReadsTheKnownSessionsTranscriptFromTheStart() async throws {
        let me = try await me()
        try writeTranscript("s1", line + line)
        let poll = await files.read(me, sessionId: nil, offset: -1)
        XCTAssertEqual(poll, AgentTapPoll(sessionId: "s1", chunk: .init(start: 0, end: 2 * line.utf8.count,
                                                                         bytes: Data((line + line).utf8))))
    }

    func testResumesFromTheOffsetOfTheSameSession() async throws {
        let me = try await me()
        try writeTranscript("s1", line + line)
        let poll = await files.read(me, sessionId: "s1", offset: line.utf8.count)
        XCTAssertEqual(poll?.chunk?.start, line.utf8.count)
        XCTAssertEqual(poll?.chunk?.bytes, Data(line.utf8))
    }

    func testNothingNewIsAnEmptyChunkAtTheEnd() async throws {
        let me = try await me()
        try writeTranscript("s1", line)
        let poll = await files.read(me, sessionId: "s1", offset: line.utf8.count)
        XCTAssertEqual(poll?.chunk, .init(start: line.utf8.count, end: line.utf8.count, bytes: Data()))
    }

    func testABigTranscriptGivesOnlyItsTail() async throws {
        let me = try await me()
        let big = String(repeating: line, count: 300_000 / line.utf8.count + 1)
        try writeTranscript("s1", big)
        let poll = await files.read(me, sessionId: nil, offset: -1)
        XCTAssertEqual(poll?.chunk?.end, big.utf8.count)
        XCTAssertEqual(poll?.chunk?.bytes.count, AgentTap.chunkCap)
    }

    /// `/clear` in Claude Code starts a new session in the same process: its file names the new one.
    func testANewSessionOfTheSameProcessIsReadFromItsTail() async throws {
        let me = try await me()
        try register(getpid(), session: "s2")
        try writeTranscript("s2", line)
        let poll = await files.read(me, sessionId: "s1", offset: 5000)
        XCTAssertEqual(poll?.sessionId, "s2")
        XCTAssertEqual(poll?.chunk?.start, 0)
    }

    func testASessionWithoutATranscriptYet() async throws {
        let me = try await me(registeredAs: "s-new")
        let poll = await files.read(me, sessionId: nil, offset: -1)
        XCTAssertEqual(poll, AgentTapPoll(sessionId: "s-new", chunk: nil))
    }

    func testTheNewestTranscriptOfTheSessionWins() async throws {
        let me = try await me()
        try writeTranscript("s1", line, project: "-v")
        let old = config.appendingPathComponent("projects/-v/s1.jsonl").path
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: old)
        try writeTranscript("s1", line + line, project: "-w")
        let poll = await files.read(me, sessionId: nil, offset: -1)
        XCTAssertEqual(poll?.chunk?.end, 2 * line.utf8.count)
    }

    func testAProcessNoLongerRegisteredIsAMiss() async throws {
        let me = try await me()
        try FileManager.default.removeItem(atPath: sessionFile)
        let poll = await files.read(me, sessionId: "s1", offset: 0)
        XCTAssertNil(poll)
    }

    /// A process that exited is a miss, even though its session file is still there.
    func testAProcessThatExitedIsAMiss() async throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        sleeper.terminationHandler = { _ in }
        try sleeper.run()
        defer { if sleeper.isRunning { sleeper.terminate() } }
        try register(sleeper.processIdentifier, session: "s1")
        try writeTranscript("s1", line)
        let identified = await files.identify(ClaudeProcess(pid: sleeper.processIdentifier, configDirectory: config.path),
                                              sessionId: "s1")
        let found = try XCTUnwrap(identified)
        sleeper.terminate()
        let reaped = Date() + 3
        while sleeper.isRunning, Date() < reaped { try await Task.sleep(for: .milliseconds(20)) }
        let poll = await files.read(found, sessionId: "s1", offset: 0)
        XCTAssertNil(poll)
    }

    /// The pid a search found, given out again to a later Claude that registered under it: the later one
    /// started at another time, so its fresh session file is not this pane's — a miss, and a search.
    func testAProcessThatStartedAtAnotherTimeIsAMissEvenWithAFreshSessionFile() async throws {
        try register(getpid(), session: "s1")
        try writeTranscript("s1", line)
        let earlier = ClaudeProcess(pid: getpid(), configDirectory: config.path, started: "1000000.000000")
        let poll = await files.read(earlier, sessionId: "s1", offset: 0)
        XCTAssertNil(poll)
    }

    /// A process not tied to its start (not identified) can't be told from a later one with its pid.
    func testAProcessWithoutAStartIsAMiss() async throws {
        try register(getpid(), session: "s1")
        try writeTranscript("s1", line)
        let poll = await files.read(ClaudeProcess(pid: getpid(), configDirectory: config.path), sessionId: "s1", offset: 0)
        XCTAssertNil(poll)
    }

    /// File times are not compared: a clock step, or a session file restored with an old time, must not
    /// turn a live Claude into a search every poll.
    func testASessionFileWithAnOldTimeIsStillRead() async throws {
        let me = try await me()
        try writeTranscript("s1", line)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: sessionFile)
        let poll = await files.read(me, sessionId: "s1", offset: 0)
        XCTAssertEqual(poll?.sessionId, "s1")
    }

    /// A FIFO where the session file should be never blocks the reads: opening one for reading waits for
    /// a writer, and every local pane's read queues behind it.
    func testASessionFileThatIsAFIFOIsAMissAtOnce() async throws {
        let me = try await me()
        let path = sessionFile
        try FileManager.default.removeItem(atPath: path)
        XCTAssertEqual(mkfifo(path, 0o600), 0)
        // If a read does block on it, a writer opening the FIFO lets it go after the test.
        defer { let writer = open(path, O_WRONLY | O_NONBLOCK); if writer >= 0 { close(writer) } }
        let done = expectation(description: "the read returned")
        let files = files
        Task.detached {
            let poll = await files.read(me, sessionId: nil, offset: -1)
            XCTAssertNil(poll)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 2)
    }

    func testATranscriptThatIsAFIFOIsNotRead() async throws {
        let me = try await me()
        XCTAssertEqual(mkfifo(config.appendingPathComponent("projects/-w/s1.jsonl").path, 0o600), 0)
        let poll = await files.read(me, sessionId: nil, offset: -1)
        XCTAssertEqual(poll, AgentTapPoll(sessionId: "s1", chunk: nil))
    }

    /// The script's `[ -f ]` follows a symlinked transcript; reading in place does the same.
    func testASymlinkedTranscriptIsRead() async throws {
        let me = try await me()
        let real = config.appendingPathComponent("elsewhere.jsonl")
        try Data(line.utf8).write(to: real)
        try FileManager.default.createSymbolicLink(atPath: config.appendingPathComponent("projects/-w/s1.jsonl").path,
                                                   withDestinationPath: real.path)
        let poll = await files.read(me, sessionId: nil, offset: -1)
        XCTAssertEqual(poll?.chunk?.bytes, Data(line.utf8))
    }

    func testAPidOfOneOrLessIsAMissNeverASignal() async throws {
        for pid: Int32 in [-1, 0, 1] {
            let poll = await files.read(ClaudeProcess(pid: pid, configDirectory: config.path), sessionId: nil, offset: -1)
            XCTAssertNil(poll, "pid \(pid)")
        }
    }

    // MARK: Identifying

    func testIdentifyingKeepsWhereAndHowTheProcessWasFound() async throws {
        try register(getpid(), session: "s1")
        let found = ClaudeProcess(pid: getpid(), configDirectory: config.path, throughTmux: true, started: "Wed_Dec_23_20:54:10_2026")
        let identified = await files.identify(found, sessionId: "s1")
        let process = try XCTUnwrap(identified)
        XCTAssertEqual(process.pid, found.pid)
        XCTAssertEqual(process.configDirectory, config.path)
        XCTAssertTrue(process.throughTmux)
        let again = await files.identify(found, sessionId: "s1")
        XCTAssertEqual(again, process, "the same process is identified the same way every time")
    }

    /// By the time a search's answer comes back, its pid may belong to a later Claude that registered a
    /// session of its own: that one is not the process the search saw.
    func testAProcessWhoseSessionFileNamesAnotherSessionIsNotIdentified() async throws {
        try register(getpid(), session: "s2")
        let identified = await files.identify(ClaudeProcess(pid: getpid(), configDirectory: config.path), sessionId: "s1")
        XCTAssertNil(identified)
    }

    func testAProcessNoLongerRegisteredIsNotIdentified() async throws {
        let identified = await files.identify(ClaudeProcess(pid: getpid(), configDirectory: config.path), sessionId: "s1")
        XCTAssertNil(identified)
    }

    /// A process that exited but isn't reaped yet (a zombie) still has its pid and start: it is gone all
    /// the same. Spawned without Foundation, which would reap it; this test reaps it at the end.
    func testAZombieIsGone() async throws {
        var pid: pid_t = 0
        let words: [String] = ["/bin/sleep", "0.3"]
        var argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        XCTAssertEqual(posix_spawn(&pid, "/bin/sleep", nil, nil, &argv, nil), 0)
        defer { var status: Int32 = 0; kill(pid, SIGKILL); waitpid(pid, &status, 0) }
        try register(pid, session: "s1")
        try writeTranscript("s1", line)
        let alive = await files.identify(ClaudeProcess(pid: pid, configDirectory: config.path), sessionId: "s1")
        let found = try XCTUnwrap(alive)
        var identified: ClaudeProcess? = found
        let deadline = Date() + 3
        while identified != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            identified = await files.identify(found, sessionId: "s1")
        }
        XCTAssertNil(identified, "an exited, unreaped process is not identified")
        let poll = await files.read(found, sessionId: "s1", offset: 0)
        XCTAssertNil(poll)
    }

    func testAProcessThatExitedIsNotIdentified() async throws {
        let done = Process()
        done.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        done.terminationHandler = { _ in }
        try done.run()
        let reaped = Date() + 3
        while done.isRunning, Date() < reaped { try await Task.sleep(for: .milliseconds(20)) }
        try register(done.processIdentifier, session: "s1")
        let identified = await files.identify(ClaudeProcess(pid: done.processIdentifier, configDirectory: config.path),
                                              sessionId: "s1")
        XCTAssertNil(identified)
    }
}
