import XCTest
import Domain
@testable import Application

/// Contract tests for `PollAgentActivityUseCase` (#137): what one poll does to a pane's activity, with a
/// fake runner standing in for `sh`/`ssh`.
final class PollAgentActivityUseCaseTests: XCTestCase {
    private let pane = UUID()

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

    private func toolLine(_ file: String) -> String {
        #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit","input":{"file_path":"/w/"#
            + file + #""}}]}}"# + "\n"
    }

    private func output(session: String, start: Int, _ body: String) -> Data {
        Data(("BOSUN-TAP 1\nsession {\"sessionId\":\"\(session)\"}\n"
              + "chunk \(start) \(start + body.utf8.count)\n\(body)\nBOSUN-TAP END\n").utf8)
    }

    func testFirstPollAsksForTheTailAndShowsTheLatestTool() async {
        let runner = FakeRunner([.success(output(session: "s1", start: 0, toolLine("a.swift")))])
        let poll = PollAgentActivityUseCase(runner: runner)
        let result = await poll(target: .local, pane: pane, current: .none)
        XCTAssertEqual(result.activity.label, "Edit a.swift")
        XCTAssertEqual(result.outcome, .grew)
        let sent = await runner.invocations
        XCTAssertEqual(sent.first?.arguments.suffix(2), ["-", "-1"])
    }

    func testNextPollResumesFromTheSessionAndOffsetItReached() async {
        let first = toolLine("a.swift")
        let runner = FakeRunner([.success(output(session: "s1", start: 0, first)),
                                 .success(output(session: "s1", start: first.utf8.count, toolLine("b.swift")))])
        let poll = PollAgentActivityUseCase(runner: runner)
        let one = await poll(target: .local, pane: pane, current: .none)
        let two = await poll(target: .local, pane: pane, current: one.activity)
        XCTAssertEqual(two.activity.recentTools.map(\.target), ["a.swift", "b.swift"])
        let sent = await runner.invocations
        XCTAssertEqual(sent.last?.arguments.suffix(2), ["s1", "\(first.utf8.count)"])
    }

    func testUnchangedTranscriptIsIdle() async {
        let first = toolLine("a.swift")
        let runner = FakeRunner([.success(output(session: "s1", start: 0, first)),
                                 .success(output(session: "s1", start: first.utf8.count, ""))])
        let poll = PollAgentActivityUseCase(runner: runner)
        let one = await poll(target: .local, pane: pane, current: .none)
        let two = await poll(target: .local, pane: pane, current: one.activity)
        XCTAssertEqual(two.outcome, .idle)
        XCTAssertEqual(two.activity, one.activity)
    }

    func testNoTaggedClaudeClearsTheActivity() async {
        let first = toolLine("a.swift")
        let runner = FakeRunner([.success(output(session: "s1", start: 0, first)),
                                 .success(Data("BOSUN-TAP 1\nsession -\nBOSUN-TAP END\n".utf8))])
        let poll = PollAgentActivityUseCase(runner: runner)
        let one = await poll(target: .local, pane: pane, current: .none)
        let two = await poll(target: .local, pane: pane, current: one.activity)
        XCTAssertEqual(two.activity, .none)
        XCTAssertEqual(two.outcome, .noSession)
    }

    func testAFailedOrGarbledPollKeepsWhatTheTileShows() async {
        let runner = FakeRunner([.success(output(session: "s1", start: 0, toolLine("a.swift"))),
                                 .failure(LaunchFailed()),
                                 .success(Data("Control socket connect: Connection refused\n".utf8))])
        let poll = PollAgentActivityUseCase(runner: runner)
        let one = await poll(target: .ssh(controlPath: "/tmp/s/x"), pane: pane, current: .none)
        let two = await poll(target: .ssh(controlPath: "/tmp/s/x"), pane: pane, current: one.activity)
        let three = await poll(target: .ssh(controlPath: "/tmp/s/x"), pane: pane, current: two.activity)
        XCTAssertEqual(two.outcome, .failed)
        XCTAssertEqual(three.outcome, .failed)
        XCTAssertEqual(three.activity, one.activity)
    }
}
