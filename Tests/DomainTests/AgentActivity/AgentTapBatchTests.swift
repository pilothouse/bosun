import XCTest
@testable import Domain

/// The agent-tap poll with a known Claude Code process and over several panes (#156): the arguments a
/// poll passes, the `claude` line and multi-pane output it reads, and where an in-place read starts.
final class AgentTapBatchTests: XCTestCase {
    private let paneA = UUID(uuidString: "3F2A9C1E-7B44-4D0A-9E21-55AA66BB77CC")!
    private let paneB = UUID(uuidString: "0B1C2D3E-4F50-4617-8293-A4B5C6D7E8F9")!
    private let paneC = UUID(uuidString: "9A8B7C6D-5E4F-4321-ABCD-0123456789AB")!

    // MARK: Invocation

    func testAPollOfSeveralPanesPassesEachWithTheProcessItKnowsFirst() {
        let run = AgentTap.invocation(target: .local, queries: [
            AgentTapQuery(pane: paneA, sessionId: "s-1", offset: 4096, claudePid: 4242),
            AgentTapQuery(pane: paneB, sessionId: nil, offset: -1, claudePid: nil),
        ])
        XCTAssertEqual(run.executable, "/bin/sh")
        XCTAssertEqual(run.arguments, ["-s", "--", "pid=4242", paneA.uuidString, "s-1", "4096",
                                       paneB.uuidString, "-", "-1"])
        XCTAssertEqual(run.stdin, AgentTap.script)
    }

    func testTheKnownProcessRidesInTheRemoteCommand() {
        let run = AgentTap.invocation(target: .ssh(controlPath: "/tmp/s/x"), queries: [
            AgentTapQuery(pane: paneA, sessionId: "s-1", offset: 10, claudePid: 4242),
        ])
        XCTAssertEqual(run.arguments.last, "/bin/sh -s -- pid=4242 \(paneA.uuidString) s-1 10")
    }

    /// `kill 0` and `kill -1` signal whole process groups: such a pid never reaches the script.
    func testAPidOfOneOrLessIsNeverPassed() {
        for pid: Int32 in [-1, 0, 1] {
            let run = AgentTap.invocation(target: .local, queries: [
                AgentTapQuery(pane: paneA, sessionId: nil, offset: -1, claudePid: pid),
            ])
            XCTAssertEqual(run.arguments, ["-s", "--", paneA.uuidString, "-", "-1"], "pid \(pid)")
        }
    }

    func testAOnePaneQueryWithoutAProcessIsTheSinglePanePoll() {
        XCTAssertEqual(AgentTap.invocation(target: .local, queries: [
                           AgentTapQuery(pane: paneA, sessionId: "s-1", offset: 7, claudePid: nil)]),
                       AgentTap.invocation(target: .local, pane: paneA, sessionId: "s-1", offset: 7))
    }

    // MARK: Output

    private let session = #"session {"pid":4242,"sessionId":"s-1","cwd":"/w"}"#

    private func data(_ text: String) -> Data { Data(text.utf8) }

    private func header(_ pane: UUID) -> String { "BOSUN-TAP 1 \(pane.uuidString)\n" }

    func testReadsTheClaudeProcessLine() {
        let text = "\(header(paneA))\(session)\nclaude 4242 pane /Users/me/.claude\nBOSUN-TAP END\n"
        XCTAssertEqual(AgentTap.reports(data(text), panes: [paneA]),
                       [AgentTapReport(poll: AgentTapPoll(sessionId: "s-1", chunk: nil),
                                       claude: ClaudeProcess(pid: 4242, configDirectory: "/Users/me/.claude"))])
    }

    /// Found through tmux (#144): the client may show another pane soon, so the pane is searched again sooner.
    func testReadsAProcessFoundThroughTmux() {
        let text = "\(header(paneA))\(session)\nclaude 4242 tmux /c\nBOSUN-TAP END\n"
        XCTAssertEqual(AgentTap.reports(data(text), panes: [paneA]).first??.claude,
                       ClaudeProcess(pid: 4242, configDirectory: "/c", throughTmux: true))
    }

    /// The script checked a process it was told about: it doesn't know how that one was found.
    func testAKnownProcessIsReadAsFoundInThePane() {
        let text = "\(header(paneA))\(session)\nclaude 4242 known /c\nBOSUN-TAP END\n"
        XCTAssertEqual(AgentTap.reports(data(text), panes: [paneA]).first??.claude,
                       ClaudeProcess(pid: 4242, configDirectory: "/c", throughTmux: false))
    }

    func testAConfigFolderWithASpaceIsKeptWhole() {
        let text = "\(header(paneA))\(session)\nclaude 4242 pane /Volumes/My Disk/claude\nBOSUN-TAP END\n"
        XCTAssertEqual(AgentTap.reports(data(text), panes: [paneA]).first??.claude?.configDirectory, "/Volumes/My Disk/claude")
    }

    func testAClaudeLineWithoutAPidOrAnAbsoluteFolderNamesNoProcess() {
        for line in ["claude 1 pane /x", "claude abc pane /x", "claude 4242 pane relative", "claude 4242 pane",
                     "claude 4242 /x", "claude 4242 shell /x"] {
            let text = "\(header(paneA))\(session)\n\(line)\nBOSUN-TAP END\n"
            let report = AgentTap.reports(data(text), panes: [paneA]).first ?? nil
            XCTAssertEqual(report?.poll, AgentTapPoll(sessionId: "s-1", chunk: nil), line)
            XCTAssertNil(report?.claude, line)
        }
    }

    func testTheSinglePaneParseReadsAroundTheClaudeLine() {
        let body = "{\"a\":1}\n"
        let text = "\(header(paneA))\(session)\nclaude 4242 pane /c\nchunk 0 \(body.utf8.count)\n\(body)\nBOSUN-TAP END\n"
        XCTAssertEqual(AgentTap.parse(data(text)),
                       AgentTapPoll(sessionId: "s-1", chunk: .init(start: 0, end: body.utf8.count, bytes: data(body))))
    }

    func testAPollOfSeveralPanesIsReadInOrder() {
        let body = "{\"a\":1}\n"
        let text = "\(header(paneA))session -\nBOSUN-TAP END\n"
            + "\(header(paneB))\(session)\nclaude 4242 pane /c\nchunk 5 \(5 + body.utf8.count)\n\(body)\nBOSUN-TAP END\n"
        let reports = AgentTap.reports(data(text), panes: [paneA, paneB])
        XCTAssertEqual(reports.count, 2)
        XCTAssertEqual(reports[0], AgentTapReport(poll: AgentTapPoll(sessionId: nil, chunk: nil), claude: nil))
        XCTAssertEqual(reports[1]?.poll.chunk?.start, 5)
        XCTAssertEqual(reports[1]?.claude?.pid, 4242)
    }

    /// A poll cut off midway (its deadline) answers for the panes it finished and fails the rest.
    func testAPollCutOffMidwayFailsThePanesItDidNotFinish() {
        let text = "\(header(paneA))session -\nBOSUN-TAP END\n\(header(paneB))\(session)\nchunk 0 10\nshort"
        let reports = AgentTap.reports(data(text), panes: [paneA, paneB, paneC])
        XCTAssertEqual(reports.count, 3)
        XCTAssertNotNil(reports[0])
        XCTAssertNil(reports[1])
        XCTAssertNil(reports[2])
    }

    /// One broken block — a session file caught mid-write, a transcript cut between `wc` and `tail` —
    /// fails its own pane only; the panes after it still get their answers.
    func testABrokenBlockFailsOnlyItsOwnPane() {
        let good = "\(header(paneC))\(session)\nBOSUN-TAP END\n"
        for broken in ["\(header(paneA))session {\"sessionId\":\"s-\nBOSUN-TAP END\n",
                       "\(header(paneA))\(session)\nchunk 0 900\n{\"a\":1}\n\nBOSUN-TAP END\n",
                       "\(header(paneA))\(session)\nnot a chunk line\nBOSUN-TAP END\n"] {
            let reports = AgentTap.reports(data(broken + "\(header(paneB))session -\nBOSUN-TAP END\n" + good),
                                           panes: [paneA, paneB, paneC])
            XCTAssertNil(reports[0], broken)
            XCTAssertEqual(reports[1], AgentTapReport(poll: AgentTapPoll(sessionId: nil, chunk: nil), claude: nil), broken)
            XCTAssertEqual(reports[2]?.poll.sessionId, "s-1", broken)
        }
    }

    /// Each block names its pane: an answer is never handed to the wrong tile.
    func testABlockGoesOnlyToThePaneItNames() {
        let text = "\(header(paneB))\(session)\nBOSUN-TAP END\n"
        let reports = AgentTap.reports(data(text), panes: [paneA, paneB])
        XCTAssertNil(reports[0])
        XCTAssertEqual(reports[1]?.poll.sessionId, "s-1")
    }

    /// A block without a pane id is taken for the pane whose turn it is.
    func testABlockWithoutAPaneIdIsReadInOrder() {
        let text = "BOSUN-TAP 1\nsession -\nBOSUN-TAP END\nBOSUN-TAP 1\n\(session)\nBOSUN-TAP END\n"
        XCTAssertEqual(AgentTap.reports(data(text), panes: [paneA, paneB]).map { $0?.poll.sessionId }, [nil, "s-1"])
    }

    // MARK: Reading in place

    func testSessionIdInASessionFile() {
        XCTAssertEqual(AgentTap.sessionId(inSessionFile: data(#"{"pid":1,"sessionId":"ab-12","cwd":"/w"}"#)), "ab-12")
        XCTAssertNil(AgentTap.sessionId(inSessionFile: data(#"{"sessionId":"x; rm -rf ~"}"#)))
        XCTAssertNil(AgentTap.sessionId(inSessionFile: data("not json")))
    }

    func testAReadContinuesFromTheOffsetOfTheSameSession() {
        XCTAssertEqual(AgentTap.chunkStart(size: 5000, offset: 4000, sameSession: true), 4000)
        XCTAssertEqual(AgentTap.chunkStart(size: 5000, offset: 5000, sameSession: true), 5000)
    }

    func testAReadOfAnotherSessionOrAnUnknownOffsetStartsAtTheTail() {
        XCTAssertEqual(AgentTap.chunkStart(size: 5000, offset: 4000, sameSession: false), 0)
        XCTAssertEqual(AgentTap.chunkStart(size: 5000, offset: -1, sameSession: true), 0)
        let big = AgentTap.chunkCap * 3
        XCTAssertEqual(AgentTap.chunkStart(size: big, offset: -1, sameSession: true), big - AgentTap.chunkCap)
    }

    func testAReadNeverReturnsMoreThanTheCap() {
        let big = AgentTap.chunkCap * 3
        XCTAssertEqual(AgentTap.chunkStart(size: big, offset: 10, sameSession: true), big - AgentTap.chunkCap)
    }

    /// A transcript that shrank (rewritten) is read from its tail again.
    func testAnOffsetPastTheEndReadsTheTail() {
        XCTAssertEqual(AgentTap.chunkStart(size: 100, offset: 5000, sameSession: true), 0)
    }
}
