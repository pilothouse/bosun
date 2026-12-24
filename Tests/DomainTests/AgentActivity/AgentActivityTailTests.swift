import XCTest
@testable import Domain

/// Folding a full 256 KB transcript tail (#156): what a first poll, or a poll after a long gap, reads.
/// Real tails are mostly `user` lines carrying tool results (file contents, command output); only the
/// `assistant` lines between them matter to a tile.
final class AgentActivityTailTests: XCTestCase {
    /// A line shaped like Claude Code's: metadata, then `message`, then the line's `type`.
    private func line(type: String, message: String) -> String {
        #"{"parentUuid":"p","isSidechain":false,"userType":"external","cwd":"/w","sessionId":"s","#
            + #""version":"2.0.0","gitBranch":"main","message":"# + message + #","type":""# + type
            + #"","uuid":"u","timestamp":"2026-12-01T10:00:00.000Z"}"# + "\n"
    }

    private func assistant(_ tool: String, _ file: String, tokens: Int) -> String {
        line(type: "assistant", message: #"{"role":"assistant","content":[{"type":"tool_use","id":"t","name":""#
                + tool + #"","input":{"file_path":"/w/"# + file + #""}}],"usage":{"input_tokens":"#
                + "\(tokens)}}")
    }

    /// A tool result as big as a file read, with the escaped quotes and newlines real output has.
    private func toolResult(bytes: Int) -> String {
        let text = String(repeating: #"let x = \"assistant\" // type: \"tool_use\"\n"#, count: bytes / 44)
        return line(type: "user", message: #"{"role":"user","content":[{"type":"tool_result","tool_use_id":"t","content":""#
                        + text + #""}]}"#)
    }

    /// About 256 KB: four big tool results, each followed by ten assistant tool calls; the last call
    /// edits `last.swift`.
    private lazy var tail: String = {
        var text = ""
        for round in 0..<4 {
            text += toolResult(bytes: 56_000)
            for call in 0..<10 { text += assistant("Read", "f\(round)-\(call).swift", tokens: 1000 + call) }
        }
        return text + assistant("Edit", "last.swift", tokens: 84_000)
    }()

    private var tailPoll: AgentTapPoll {
        let bytes = Data(tail.utf8)
        return AgentTapPoll(sessionId: "s", chunk: .init(start: 0, end: bytes.count, bytes: bytes))
    }

    func testATailOfMostlyToolResultsYieldsItsAssistantCalls() {
        let activity = AgentActivity.none.applying(tailPoll)
        XCTAssertEqual(activity.toolCalls, 41)
        XCTAssertEqual(activity.label, "Edit last.swift")
        XCTAssertEqual(activity.contextTokens, 84_000)
    }

    /// A tool result that quotes an assistant line's text is still a user line.
    func testAUserLineQuotingTheAssistantTypeYieldsNothing() {
        let quoted = line(type: "user", message: #"{"role":"user","content":"{\"type\":\"assistant\"}"}"#)
        let activity = AgentActivity.none.applying(poll(quoted))
        XCTAssertEqual(activity.toolCalls, 0)
    }

    /// The type key spaced out the way a pretty-printing writer would still counts.
    func testAnAssistantLineWithASpacedTypeKeyStillCounts() {
        let spaced = #"{"message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"ls"}}]},"type": "assistant"}"#
            + "\n"
        let activity = AgentActivity.none.applying(poll(spaced))
        XCTAssertEqual(activity.label, "Bash ls")
    }

    /// Any JSON spacing counts, e.g. a space on both sides of the colon: JSON decides, not the byte pattern.
    func testAnAssistantLineSpacedAroundTheColonStillCounts() {
        let spaced = #"{"message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"ls"}}]},"type" : "assistant"}"#
            + "\n"
        let activity = AgentActivity.none.applying(poll(spaced))
        XCTAssertEqual(activity.label, "Bash ls")
    }

    func testFoldingA256KBTailIsFast() {
        let poll = tailPoll
        XCTAssertGreaterThan(poll.chunk?.bytes.count ?? 0, 230_000)
        measure {
            _ = AgentActivity.none.applying(poll)
        }
    }

    private func poll(_ text: String) -> AgentTapPoll {
        let bytes = Data(text.utf8)
        return AgentTapPoll(sessionId: "s", chunk: .init(start: 0, end: bytes.count, bytes: bytes))
    }
}
