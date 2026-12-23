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

    private actor FakeFiles: AgentTapFiles {
        private let reply: AgentTapPoll?
        private(set) var reads: [(ClaudeProcess, String?, Int)] = []
        init(_ reply: AgentTapPoll?) { self.reply = reply }
        func read(_ claude: ClaudeProcess, sessionId: String?, offset: Int) async -> AgentTapPoll? {
            reads.append((claude, sessionId, offset))
            return reply
        }
    }

    private let toolLine = #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit","input":{"file_path":"/w/a.swift"}}]}}"#
        + "\n"

    private func block(session: String?, claude: String? = nil, start: Int = 0, _ body: String? = nil) -> String {
        guard let session else { return "BOSUN-TAP 1\nsession -\nBOSUN-TAP END\n" }
        var text = "BOSUN-TAP 1\nsession {\"sessionId\":\"\(session)\"}\n"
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
        let runner = FakeRunner([.success(Data(block(session: "s1", claude: "4242 known - /c", toolLine).utf8))])
        let poll = PollAgentActivityUseCase(runner: runner)
        let result = await poll.readKnown(claude, pane: paneA, current: .none)
        XCTAssertEqual(result?.activity.sessionId, "s1")
        let sent = await runner.invocations
        XCTAssertEqual(sent.first?.arguments, ["-s", "--", "pid=4242", paneA.uuidString, "-", "-1"])
    }

    func testAnSSHPaneNamesItsKnownProcessToTheRemoteScript() async {
        let runner = FakeRunner([.success(Data(block(session: "s1", claude: "4242 pane - /c", toolLine).utf8))])
        let files = FakeFiles(nil)
        let poll = PollAgentActivityUseCase(runner: runner, files: files)
        let result = await poll(target: .ssh(controlPath: "/tmp/s/x"), pane: paneA, current: .none, claude: claude)
        let sent = await runner.invocations
        XCTAssertEqual(sent.first?.arguments.last, "/bin/sh -s -- pid=4242 \(paneA.uuidString) - -1")
        XCTAssertFalse(result.searched, "the remote script found the process it was told about")
        let reads = await files.reads
        XCTAssertTrue(reads.isEmpty, "a remote transcript is never read from this Mac's disk")
    }

    /// The script answers `known` for a process it was told about; how it was first found is kept.
    func testAKnownProcessKeepsHowItWasFirstFound() async {
        let viaTmux = ClaudeProcess(pid: 4242, configDirectory: "/c", throughTmux: true)
        let runner = FakeRunner([.success(Data(block(session: "s1", claude: "4242 known - /c", toolLine).utf8))])
        let poll = PollAgentActivityUseCase(runner: runner, files: FakeFiles(nil))
        let result = await poll(target: .ssh(controlPath: "/tmp/s/x"), pane: paneA, current: .none, claude: viaTmux)
        XCTAssertEqual(result.claude, viaTmux)
        XCTAssertFalse(result.searched)
    }

    func testTheProcessASearchFoundComesBackForTheNextPoll() async {
        let runner = FakeRunner([.success(Data(block(session: "s1", claude: "4242 pane - /c", toolLine).utf8))])
        let poll = PollAgentActivityUseCase(runner: runner, files: FakeFiles(nil))
        let result = await poll(target: .local, pane: paneA, current: .none)
        XCTAssertEqual(result.claude, claude)
        XCTAssertTrue(result.searched)
    }

    // MARK: Several panes

    func testSeveralPanesShareOneRunAndAnswerInOrder() async {
        let output = block(session: nil) + block(session: "s1", claude: "4242 pane - /c", toolLine)
        let runner = FakeRunner([.success(Data(output.utf8))])
        let poll = PollAgentActivityUseCase(runner: runner, files: FakeFiles(nil))
        let results = await poll(target: .local, panes: [
            .init(id: paneA, current: .none, claude: nil),
            .init(id: paneB, current: .none, claude: nil),
        ])
        XCTAssertEqual(results.map(\.outcome), [.noSession, .grew])
        XCTAssertEqual(results.map(\.claude), [nil, claude])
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
