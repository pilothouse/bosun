import XCTest
@testable import Domain

/// Contract tests for reading Claude Code transcript lines (#137).
final class ClaudeTranscriptTests: XCTestCase {
    private func events(_ json: String) -> [ClaudeTranscriptEvent] {
        ClaudeTranscript.events(inLine: Data(json.utf8))
    }

    private func toolLine(_ name: String, _ input: String) -> String {
        #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":""#
            + name + #"","input":"# + input + "}]}}"
    }

    func testFileToolsShowTheFileName() {
        for tool in ["Read", "Edit", "MultiEdit", "Write"] {
            XCTAssertEqual(events(toolLine(tool, #"{"file_path":"/srv/app/Sources/Domain/SSHCommand.swift"}"#)),
                           [.toolUse(AgentToolCall(name: tool, target: "SSHCommand.swift"))], tool)
        }
        XCTAssertEqual(events(toolLine("NotebookEdit", #"{"notebook_path":"/w/analysis.ipynb"}"#)),
                       [.toolUse(AgentToolCall(name: "NotebookEdit", target: "analysis.ipynb"))])
    }

    func testBashShowsTheFirstLineOfTheCommand() {
        XCTAssertEqual(events(toolLine("Bash", #"{"command":"swift test --filter SSH\necho done"}"#)),
                       [.toolUse(AgentToolCall(name: "Bash", target: "swift test --filter SSH"))])
    }

    func testSearchWebAndSubagentTools() {
        XCTAssertEqual(events(toolLine("Grep", #"{"pattern":"makeConnectionSession"}"#)),
                       [.toolUse(AgentToolCall(name: "Grep", target: "makeConnectionSession"))])
        XCTAssertEqual(events(toolLine("Glob", #"{"pattern":"**/*.swift"}"#)),
                       [.toolUse(AgentToolCall(name: "Glob", target: "**/*.swift"))])
        XCTAssertEqual(events(toolLine("WebFetch", #"{"url":"https://docs.example.com/a/b?c=1"}"#)),
                       [.toolUse(AgentToolCall(name: "WebFetch", target: "docs.example.com"))])
        XCTAssertEqual(events(toolLine("WebSearch", #"{"query":"openssh controlpersist"}"#)),
                       [.toolUse(AgentToolCall(name: "WebSearch", target: "openssh controlpersist"))])
        XCTAssertEqual(events(toolLine("Task", #"{"description":"Find callers","prompt":"…"}"#)),
                       [.toolUse(AgentToolCall(name: "Task", target: "Find callers"))])
    }

    func testUnknownToolHasNoTarget() {
        XCTAssertEqual(events(toolLine("mcp__github__create_issue", #"{"title":"x"}"#)),
                       [.toolUse(AgentToolCall(name: "mcp__github__create_issue", target: nil))])
    }

    func testLongTargetsAreClippedWithAnEllipsis() {
        let long = String(repeating: "a", count: 200)
        guard case let .toolUse(call) = events(toolLine("Grep", #"{"pattern":""# + long + #""}"#)).first else {
            return XCTFail("no tool call")
        }
        XCTAssertEqual(call.target?.count, ClaudeTranscript.maxTargetLength)
        XCTAssertEqual(call.target?.last, "…")
    }

    func testControlCharactersFromTheRemoteFileNeverReachTheUi() {
        guard case let .toolUse(call) = events(toolLine("Grep", #"{"pattern":"a\u001b[31mb\tc"}"#)).first else {
            return XCTFail("no tool call")
        }
        XCTAssertEqual(call.target, "a [31mb c")
    }

    func testUsageGivesContextTokens() {
        let line = #"{"type":"assistant","message":{"content":[{"type":"text","text":"hi"}],"#
            + #""usage":{"input_tokens":12,"cache_read_input_tokens":80000,"cache_creation_input_tokens":300,"output_tokens":900}}}"#
        XCTAssertEqual(events(line), [.contextTokens(80312)])
    }

    func testToolUseAndUsageInOneLineComeInOrder() {
        let line = #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"ls"}}],"#
            + #""usage":{"input_tokens":5}}}"#
        XCTAssertEqual(events(line), [.toolUse(AgentToolCall(name: "Bash", target: "ls")), .contextTokens(5)])
    }

    func testOtherLineTypesSubagentLinesAndNonJsonYieldNothing() {
        XCTAssertEqual(events(#"{"type":"user","message":{"content":"hello"}}"#), [])
        XCTAssertEqual(events(#"{"type":"ai-title","aiTitle":"x","sessionId":"s"}"#), [])
        XCTAssertEqual(events(#"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"tool_use","name":"Read","input":{}}]}}"#), [])
        XCTAssertEqual(events("not json"), [])
        XCTAssertEqual(events(""), [])
    }
}
