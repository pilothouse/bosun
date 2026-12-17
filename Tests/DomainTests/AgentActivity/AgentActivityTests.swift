import XCTest
@testable import Domain

/// Contract tests for folding polls into a tile's agent activity (#137).
final class AgentActivityTests: XCTestCase {
    private func tool(_ name: String, _ file: String) -> String {
        #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":""# + name
            + #"","input":{"file_path":"/w/"# + file + #""}}]}}"# + "\n"
    }

    private func usage(_ tokens: Int) -> String {
        #"{"type":"assistant","message":{"content":[],"usage":{"input_tokens":"# + "\(tokens)}}}\n"
    }

    private func poll(_ session: String?, start: Int, _ text: String, end: Int? = nil) -> AgentTapPoll {
        let bytes = Data(text.utf8)
        return AgentTapPoll(sessionId: session,
                            chunk: session == nil ? nil : .init(start: start, end: end ?? start + bytes.count, bytes: bytes))
    }

    func testFirstChunkFromTheFileStartIsReadWhole() {
        let text = tool("Read", "a.swift") + tool("Edit", "b.swift")
        let activity = AgentActivity.none.applying(poll("s", start: 0, text))
        XCTAssertEqual(activity.sessionId, "s")
        XCTAssertEqual(activity.recentTools.map(\.target), ["a.swift", "b.swift"])
        XCTAssertEqual(activity.toolCalls, 2)
        XCTAssertEqual(activity.offset, text.utf8.count)
        XCTAssertEqual(activity.label, "Edit b.swift")
    }

    func testATailReadDropsItsPartialFirstLine() {
        let text = "ial line\"}\n" + tool("Edit", "b.swift")
        let activity = AgentActivity.none.applying(poll("s", start: 5000, text))
        XCTAssertEqual(activity.recentTools.map(\.target), ["b.swift"])
        XCTAssertEqual(activity.offset, 5000 + text.utf8.count)
    }

    func testAResumedChunkIsReadFromItsFirstByte() {
        let first = AgentActivity.none.applying(poll("s", start: 0, tool("Read", "a.swift")))
        let second = first.applying(poll("s", start: first.offset, tool("Edit", "b.swift")))
        XCTAssertEqual(second.recentTools.map(\.target), ["a.swift", "b.swift"])
    }

    func testATrailingPartialLineWaitsForTheNextPoll() {
        let whole = tool("Read", "a.swift")
        let partial = String(tool("Edit", "b.swift").prefix(20))
        let activity = AgentActivity.none.applying(poll("s", start: 0, whole + partial))
        XCTAssertEqual(activity.toolCalls, 1)
        XCTAssertEqual(activity.offset, whole.utf8.count)
    }

    func testNothingNewKeepsEverything() {
        let first = AgentActivity.none.applying(poll("s", start: 0, tool("Read", "a.swift") + usage(900)))
        XCTAssertEqual(first.applying(poll("s", start: first.offset, "")), first)
        XCTAssertEqual(first.applying(AgentTapPoll(sessionId: "s", chunk: nil)), first)
    }

    func testOnlyTheLastFiveToolsAreKeptButAllAreCounted() {
        let text = (1...7).map { tool("Read", "f\($0)") }.joined()
        let activity = AgentActivity.none.applying(poll("s", start: 0, text))
        XCTAssertEqual(activity.recentTools.map(\.target), ["f3", "f4", "f5", "f6", "f7"])
        XCTAssertEqual(activity.toolCalls, 7)
    }

    func testANewSessionStartsOver() {
        let old = AgentActivity.none.applying(poll("s1", start: 0, tool("Read", "a.swift") + usage(5000)))
        let new = old.applying(poll("s2", start: 0, tool("Edit", "b.swift")))
        XCTAssertEqual(new.sessionId, "s2")
        XCTAssertEqual(new.recentTools.map(\.target), ["b.swift"])
        XCTAssertEqual(new.toolCalls, 1)
        XCTAssertNil(new.contextTokens)
    }

    func testNoSessionClearsTheActivity() {
        let busy = AgentActivity.none.applying(poll("s", start: 0, tool("Read", "a.swift")))
        XCTAssertEqual(busy.applying(AgentTapPoll(sessionId: nil, chunk: nil)), .none)
        XCTAssertNil(AgentActivity.none.label)
        XCTAssertNil(AgentActivity.none.tooltip)
    }

    func testALineBiggerThanTheCapIsSkippedInsteadOfStickingTheOffset() {
        let giant = String(repeating: "x", count: 64)
        let full = AgentTapPoll(sessionId: "s", chunk: .init(start: 0, end: AgentTap.chunkCap, bytes: Data(giant.utf8)))
        let skipped = AgentActivity.none.applying(full)
        XCTAssertEqual(skipped.offset, AgentTap.chunkCap)
        // The giant line ends early in the next chunk, which is then read from the line after it.
        let rest = "tail of giant\"}\n" + tool("Edit", "b.swift")
        let next = skipped.applying(poll("s", start: skipped.offset, rest))
        XCTAssertEqual(next.recentTools.map(\.target), ["b.swift"])
        XCTAssertEqual(next.offset, AgentTap.chunkCap + rest.utf8.count)
    }

    func testTooltipListsNewestFirstThenTotals() {
        let text = tool("Read", "a.swift") + tool("Edit", "b.swift") + usage(84_312)
        let activity = AgentActivity.none.applying(poll("s", start: 0, text))
        XCTAssertEqual(activity.tooltip, "Edit b.swift\nRead a.swift\ncontext 84k tokens · 2 tool calls")
    }

    func testATailReadMakesTheCountALowerBound() {
        let text = "ial\"}\n" + tool("Read", "a.swift") + tool("Edit", "b.swift")
        let activity = AgentActivity.none.applying(poll("s", start: 9000, text))
        XCTAssertTrue(activity.countIsPartial)
        XCTAssertEqual(activity.tooltip, "Edit b.swift\nRead a.swift\n2+ tool calls")
    }

    func testReadsResumedFromTheFileStartKeepAnExactCount() {
        let first = AgentActivity.none.applying(poll("s", start: 0, tool("Read", "a.swift")))
        let second = first.applying(poll("s", start: first.offset, tool("Edit", "b.swift")))
        XCTAssertFalse(second.countIsPartial)
        XCTAssertEqual(second.tooltip, "Edit b.swift\nRead a.swift\n2 tool calls")
    }

    func testAGapBetweenPollsMakesTheCountALowerBound() {
        let first = AgentActivity.none.applying(poll("s", start: 0, tool("Read", "a.swift")))
        let later = first.applying(poll("s", start: first.offset + 500_000, "x\"}\n" + tool("Edit", "b.swift")))
        XCTAssertTrue(later.countIsPartial)
        XCTAssertEqual(later.toolCalls, 2)
    }

    func testCompactTokenCounts() {
        XCTAssertEqual(AgentActivity.compact(950), "950")
        XCTAssertEqual(AgentActivity.compact(84_312), "84k")
        XCTAssertEqual(AgentActivity.compact(1_250_000), "1.3M")
    }

    // MARK: Schedule

    func testScheduleIsFastWhileGrowingSlowWhenIdleSlowestWithoutSession() {
        XCTAssertLessThan(AgentTapSchedule.delay(after: .grew), AgentTapSchedule.delay(after: .idle))
        XCTAssertLessThan(AgentTapSchedule.delay(after: .idle), AgentTapSchedule.delay(after: .noSession))
        XCTAssertEqual(AgentTapSchedule.delay(after: .failed), AgentTapSchedule.delay(after: .noSession))
    }

    func testOutcomeComparesBeforeAndAfter() {
        let first = AgentActivity.none.applying(poll("s", start: 0, tool("Read", "a.swift")))
        XCTAssertEqual(AgentTapSchedule.outcome(before: .none, after: first), .grew)
        XCTAssertEqual(AgentTapSchedule.outcome(before: first, after: first), .idle)
        XCTAssertEqual(AgentTapSchedule.outcome(before: first, after: .none), .noSession)
    }
}
