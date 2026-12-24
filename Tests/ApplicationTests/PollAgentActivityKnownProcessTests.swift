import XCTest
import Domain
@testable import Application

/// `PollAgentActivityUseCase` with a known Claude Code process and over several panes (#156): a local
/// pane's known process is read in place without launching anything, an SSH pane names it to the remote
/// script, and several panes share one run.
final class PollAgentActivityKnownProcessTests: XCTestCase {
    private let paneA = UUID()
    private let paneB = UUID()
    private let claude = ClaudeProcess(pid: 4242, configDirectory: "/c")
    /// `claude` as a host's script tells it: with the start that host gives it.
    private let started = "Wed_Dec_23_20:54:10_2026"
    private var told: ClaudeProcess { ClaudeProcess(pid: 4242, configDirectory: "/c", started: started) }

    private struct LaunchFailed: Error {}

    private actor FakeRunner: AgentTapRunner {
        private var replies: [Result<Data, Error>]
        private(set) var invocations: [AgentTapInvocation] = []
        init(_ replies: [Result<Data, Error>]) { self.replies = replies }
        func run(_ invocation: AgentTapInvocation) async throws -> Data {
            invocations.append(invocation)
            return try replies.removeFirst().get()
        }
    }

    /// Reads answer `reply`. A process is identified with the start `kernelStart` while its session file
    /// names `registered`; not at all when it is gone (`kernelStart` nil) or names another session.
    private actor FakeFiles: AgentTapFiles {
        private let reply: AgentTapPoll?
        private let kernelStart: String?
        private let registered: String
        private(set) var reads: [(ClaudeProcess, String?, Int)] = []
        init(_ reply: AgentTapPoll?, kernelStart: String? = "1766530450.123456", registered: String = "s1") {
            self.reply = reply
            self.kernelStart = kernelStart
            self.registered = registered
        }
        func read(_ claude: ClaudeProcess, sessionId: String?, offset: Int) async -> AgentTapPoll? {
            reads.append((claude, sessionId, offset))
            return reply
        }
        func identify(_ claude: ClaudeProcess, sessionId: String) async -> ClaudeProcess? {
            guard sessionId == registered, let kernelStart else { return nil }
            return ClaudeProcess(pid: claude.pid, configDirectory: claude.configDirectory, throughTmux: claude.throughTmux,
                                 started: kernelStart)
        }
    }

    /// `claude` as a local search hands it over: tied to its start on this Mac.
    private let identified = ClaudeProcess(pid: 4242, configDirectory: "/c", started: "1766530450.123456")

    private let toolLine = #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit","input":{"file_path":"/w/a.swift"}}]}}"#
        + "\n"

    /// One pane's block; its header names `pane` when given (a poll of several panes needs that).
    private func block(pane: UUID? = nil, session: String?, claude: String? = nil, start: Int = 0, _ body: String? = nil) -> String {
        let header = "BOSUN-TAP 1" + (pane.map { " " + $0.uuidString } ?? "") + "\n"
        guard let session else { return header + "session -\nBOSUN-TAP END\n" }
        var text = header + "session {\"sessionId\":\"\(session)\"}\n"
        if let claude { text += "claude \(claude)\n" }
        if let body { text += "chunk \(start) \(start + body.utf8.count)\n\(body)\n" }
        return text + "BOSUN-TAP END\n"
    }

    private func chunk(_ body: String, start: Int = 0) -> AgentTapPoll.Chunk {
        .init(start: start, end: start + body.utf8.count, bytes: Data(body.utf8))
    }

    // MARK: One pane

    func testALocalPanesKnownProcessIsReadInPlaceWithoutLaunchingAnything() async {
        let runner = FakeRunner([])
        let files = FakeFiles(AgentTapPoll(sessionId: "s1", chunk: chunk(toolLine)))
        let poll = PollAgentActivityUseCase(runner: runner, files: files)
        let result = await poll.readKnown(claude, pane: paneA, current: .none)
        XCTAssertEqual(result?.activity.label, "Edit a.swift")
        XCTAssertEqual(result?.outcome, .grew)
        XCTAssertEqual(result?.claude, claude)
        XCTAssertEqual(result?.searched, false)
        let launched = await runner.invocations
        XCTAssertTrue(launched.isEmpty)
    }

    /// A known process that is gone is a miss: the pane joins the next search run, launching nothing now.
    func testALocalKnownProcessThatIsGoneIsAMissWithoutLaunchingAnything() async {
        let runner = FakeRunner([])
        let poll = PollAgentActivityUseCase(runner: runner, files: FakeFiles(nil))
        let result = await poll.readKnown(claude, pane: paneA, current: .none)
        XCTAssertNil(result)
        let launched = await runner.invocations
        XCTAssertTrue(launched.isEmpty)
    }

    /// Without a way to read files in place, the script checks the known process.
    func testWithoutInPlaceReadsTheScriptChecksTheKnownProcess() async {
        let runner = FakeRunner([.success(Data(block(session: "s1", claude: "4242 known \(started) /c", toolLine).utf8))])
        let poll = PollAgentActivityUseCase(runner: runner)
        let result = await poll.readKnown(told, pane: paneA, current: .none)
        XCTAssertEqual(result?.activity.sessionId, "s1")
        let sent = await runner.invocations
        XCTAssertEqual(sent.first?.arguments, ["-s", "--", "pid=4242@\(started)", paneA.uuidString, "-", "-1"])
    }

    func testAnSSHPaneNamesItsKnownProcessToTheRemoteScript() async {
        let runner = FakeRunner([.success(Data(block(session: "s1", claude: "4242 known \(started) /c", toolLine).utf8))])
        let files = FakeFiles(nil)
        let poll = PollAgentActivityUseCase(runner: runner, files: files)
        let result = await poll(target: .ssh(controlPath: "/tmp/s/x"), pane: paneA, current: .none, claude: told)
        let sent = await runner.invocations
        XCTAssertEqual(sent.first?.arguments.last, "/bin/sh -s -- pid=4242@\(started) \(paneA.uuidString) - -1")
        XCTAssertFalse(result.searched, "the remote script found the process it was told about")
        let reads = await files.reads
        XCTAssertTrue(reads.isEmpty, "a remote transcript is never read from this Mac's disk")
    }

    /// The script answers `known` for a process it was told about; how it was first found is kept.
    func testAKnownProcessKeepsHowItWasFirstFound() async {
        let viaTmux = ClaudeProcess(pid: 4242, configDirectory: "/c", throughTmux: true, started: started)
        let runner = FakeRunner([.success(Data(block(session: "s1", claude: "4242 known \(started) /c", toolLine).utf8))])
        let poll = PollAgentActivityUseCase(runner: runner, files: FakeFiles(nil))
        let result = await poll(target: .ssh(controlPath: "/tmp/s/x"), pane: paneA, current: .none, claude: viaTmux)
        XCTAssertEqual(result.claude, viaTmux)
        XCTAssertFalse(result.searched)
    }

    /// A local search's process is tied to its start on this Mac, so reading it in place later can tell it
    /// from a later process given the same pid.
    func testTheProcessALocalSearchFoundComesBackTiedToItsStart() async {
        let runner = FakeRunner([.success(Data(block(session: "s1", claude: "4242 pane Wed_Dec_23_20:54:10_2026 /c",
                                                     toolLine).utf8))])
        let poll = PollAgentActivityUseCase(runner: runner, files: FakeFiles(nil))
        let result = await poll(target: .local, pane: paneA, current: .none)
        XCTAssertEqual(result.claude, identified)
        XCTAssertTrue(result.searched)
    }

    /// Gone already when the search came back: nothing to read in place; the next poll searches.
    func testALocalSearchedProcessThatIsAlreadyGoneIsNotKept() async {
        let runner = FakeRunner([.success(Data(block(session: "s1", claude: "4242 pane - /c", toolLine).utf8))])
        let poll = PollAgentActivityUseCase(runner: runner, files: FakeFiles(nil, kernelStart: nil))
        let result = await poll(target: .local, pane: paneA, current: .none)
        XCTAssertNil(result.claude)
        XCTAssertEqual(result.activity.label, "Edit a.swift", "what the search saw still shows")
    }

    /// By the time the search came back, the pid is registered with another session (a later Claude given
    /// it): not the process the search saw, so nothing is kept; what the search saw still shows.
    func testALocalSearchedProcessNowRegisteredWithAnotherSessionIsNotKept() async {
        let runner = FakeRunner([.success(Data(block(session: "s1", claude: "4242 pane - /c", toolLine).utf8))])
        let poll = PollAgentActivityUseCase(runner: runner, files: FakeFiles(nil, registered: "s-later"))
        let result = await poll(target: .local, pane: paneA, current: .none)
        XCTAssertNil(result.claude)
        XCTAssertEqual(result.activity.sessionId, "s1")
    }

    /// A remote pid means nothing on this Mac: an SSH pane keeps the start its host told.
    func testAnSSHSearchKeepsTheStartItsHostTold() async {
        let runner = FakeRunner([.success(Data(block(session: "s1", claude: "4242 pane Wed_Dec_23_20:54:10_2026 /c",
                                                     toolLine).utf8))])
        let poll = PollAgentActivityUseCase(runner: runner, files: FakeFiles(nil))
        let result = await poll(target: .ssh(controlPath: "/tmp/s/x"), pane: paneA, current: .none)
        XCTAssertEqual(result.claude?.started, "Wed_Dec_23_20:54:10_2026")
    }

    /// A known process without a start can't be checked (the script searches instead), so whatever comes
    /// back was searched for, even when it is the same pid.
    func testAKnownProcessWithoutAStartIsAlwaysSearchedAgain() async {
        let runner = FakeRunner([.success(Data(block(session: "s1", claude: "4242 pane - /c", toolLine).utf8))])
        let poll = PollAgentActivityUseCase(runner: runner, files: FakeFiles(nil))
        let result = await poll(target: .ssh(controlPath: "/tmp/s/x"), pane: paneA, current: .none, claude: claude)
        XCTAssertTrue(result.searched)
    }

    // MARK: Several panes

    func testSeveralPanesShareOneRunAndAnswerInOrder() async {
        let output = block(pane: paneA, session: nil) + block(pane: paneB, session: "s1", claude: "4242 pane - /c", toolLine)
        let runner = FakeRunner([.success(Data(output.utf8))])
        let poll = PollAgentActivityUseCase(runner: runner, files: FakeFiles(nil))
        let results = await poll(target: .local, panes: [
            .init(id: paneA, current: .none, claude: nil),
            .init(id: paneB, current: .none, claude: nil),
        ])
        XCTAssertEqual(results.map(\.outcome), [.noSession, .grew])
        XCTAssertEqual(results.map(\.claude), [nil, identified])
        XCTAssertEqual(results[1].activity.label, "Edit a.swift")
        let sent = await runner.invocations
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.arguments, ["-s", "--", paneA.uuidString, "-", "-1", paneB.uuidString, "-", "-1"])
    }

    func testAFailedRunFailsEveryPaneAndKeepsWhatTheyShowed() async {
        let runner = FakeRunner([.success(Data(block(session: "s1", claude: "4242 pane - /c", toolLine).utf8)),
                                 .failure(LaunchFailed())])
        let poll = PollAgentActivityUseCase(runner: runner, files: FakeFiles(nil))
        let first = await poll(target: .local, pane: paneA, current: .none)
        let results = await poll(target: .local, panes: [
            .init(id: paneA, current: first.activity, claude: claude),
            .init(id: paneB, current: .none, claude: nil),
        ])
        XCTAssertEqual(results.map(\.outcome), [.failed, .failed])
        XCTAssertEqual(results[0].activity, first.activity)
        XCTAssertEqual(results[0].claude, claude)
    }
}
