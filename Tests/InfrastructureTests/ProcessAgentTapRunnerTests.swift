import XCTest
import Domain
@testable import Infrastructure

/// Runs the real poll script locally (#137) against a scratch Claude config directory and a real
/// process tagged the way a Bosun pane tags its children. This exercises the macOS branch of the
/// script (`ps -E`) end to end; the ssh transport differs only in how the same script is launched.
final class ProcessAgentTapRunnerTests: XCTestCase {
    private var root: URL!
    private var config: URL!
    private var tagged: Process?
    private let pane = UUID()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentTapTests-\(UUID().uuidString)")
        config = root.appendingPathComponent("claude")
        try FileManager.default.createDirectory(at: config.appendingPathComponent("sessions"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: config.appendingPathComponent("projects/-w"),
                                                withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        tagged?.terminate()
        try? FileManager.default.removeItem(at: root)
    }

    /// Start a long `sleep` carrying `LC_BOSUN_PANE=<tag>` (plus `extraEnvironment`) and register it as a
    /// Claude session under `configDir` (default: the scratch config the poll is pointed at).
    ///
    /// The stand-in is an ad-hoc re-signed copy of `/bin/sleep`: macOS hides the environment of Apple
    /// platform binaries from `ps -E`, while a third-party binary like Claude Code's shows it.
    private func startClaude(tag: UUID, session: String, configDir: URL? = nil,
                             extraEnvironment: [String: String] = [:]) throws {
        let standIn = root.appendingPathComponent("claude-standin")
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: standIn.path)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", standIn.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        let sleep = Process()
        sleep.executableURL = standIn
        sleep.arguments = ["30"]
        sleep.environment = [AgentTap.paneTagVariable: AgentTap.paneTagValue(tag)].merging(extraEnvironment) { $1 }
        try sleep.run()
        tagged = sleep
        let file = (configDir ?? config).appendingPathComponent("sessions/\(sleep.processIdentifier).json")
        try Data(#"{"pid":\#(sleep.processIdentifier),"sessionId":"\#(session)","cwd":"/w","status":"busy"}"#.utf8)
            .write(to: file)
    }

    private func writeTranscript(_ session: String, _ text: String) throws {
        try Data(text.utf8).write(to: config.appendingPathComponent("projects/-w/\(session).jsonl"))
    }

    private func poll(pane: UUID, sessionId: String? = nil, offset: Int = -1,
                      pollerConfigDir: String? = nil) async throws -> AgentTapPoll? {
        let base = AgentTap.invocation(target: .local, pane: pane, sessionId: sessionId, offset: offset)
        let run = AgentTapInvocation(executable: base.executable, arguments: base.arguments,
                                     environment: ["CLAUDE_CONFIG_DIR": pollerConfigDir ?? config.path,
                                                   "HOME": root.path],
                                     stdin: base.stdin)
        return AgentTap.parse(try await ProcessAgentTapRunner().run(run))
    }

    private let line = #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit","input":{"file_path":"/w/a.swift"}}]}}"# + "\n"

    func testFindsTheTaggedProcessAndReadsItsTranscriptFromTheStart() async throws {
        try startClaude(tag: pane, session: "sess-1")
        try writeTranscript("sess-1", line + line)
        let result = try await poll(pane: pane)
        XCTAssertEqual(result?.sessionId, "sess-1")
        XCTAssertEqual(result?.chunk?.start, 0)
        XCTAssertEqual(result?.chunk.map { String(decoding: $0.bytes, as: UTF8.self) }, line + line)
    }

    func testResumesFromTheGivenOffset() async throws {
        try startClaude(tag: pane, session: "sess-1")
        try writeTranscript("sess-1", line + line)
        let result = try await poll(pane: pane, sessionId: "sess-1", offset: line.utf8.count)
        XCTAssertEqual(result?.chunk?.start, line.utf8.count)
        XCTAssertEqual(result?.chunk?.bytes.count, line.utf8.count)
    }

    func testAnotherPanesProcessIsNotThisPanesSession() async throws {
        try startClaude(tag: UUID(), session: "sess-1")
        try writeTranscript("sess-1", line)
        let result = try await poll(pane: pane)
        XCTAssertEqual(result, AgentTapPoll(sessionId: nil, chunk: nil))
    }

    func testABigTranscriptReturnsOnlyTheTailWithoutDeadlocking() async throws {
        try startClaude(tag: pane, session: "sess-1")
        let big = String(repeating: line, count: 300_000 / line.utf8.count + 1)
        try writeTranscript("sess-1", big)
        let result = try await poll(pane: pane)
        XCTAssertEqual(result?.chunk?.end, big.utf8.count)
        XCTAssertEqual(result?.chunk?.bytes.count, AgentTap.chunkCap)
    }

    /// A remote poll doesn't run the user's rc files, so a `CLAUDE_CONFIG_DIR` set there is only visible
    /// in the Claude process's own environment.
    func testFindsASessionUnderTheConfigDirSetOnlyInClaudesEnvironment() async throws {
        let custom = root.appendingPathComponent("custom-claude")
        try FileManager.default.createDirectory(at: custom.appendingPathComponent("sessions"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: custom.appendingPathComponent("projects/-w"),
                                                withIntermediateDirectories: true)
        try startClaude(tag: pane, session: "sess-c", configDir: custom,
                        extraEnvironment: ["CLAUDE_CONFIG_DIR": custom.path])
        try Data(line.utf8).write(to: custom.appendingPathComponent("projects/-w/sess-c.jsonl"))
        let result = try await poll(pane: pane, pollerConfigDir: root.appendingPathComponent("unset").path)
        XCTAssertEqual(result?.sessionId, "sess-c")
        XCTAssertEqual(result?.chunk?.bytes.count, line.utf8.count)
    }

    func testSessionWithoutTranscriptYet() async throws {
        try startClaude(tag: pane, session: "sess-new")
        let result = try await poll(pane: pane)
        XCTAssertEqual(result, AgentTapPoll(sessionId: "sess-new", chunk: nil))
    }
}
