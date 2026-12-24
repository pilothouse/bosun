import XCTest
import Domain
@testable import Infrastructure

/// Runs the real poll script locally (#137) against a scratch Claude config directory and real
/// processes tagged the way a Bosun pane tags its children. This exercises the macOS branch of the
/// script (`ps -E`) end to end; the ssh transport differs only in how the same script is launched.
///
/// The tmux cases (#144) put a fake `tmux` first on the poll's PATH that answers `list-clients` and
/// `list-panes` from files, so they run without tmux installed; the process tree and Claude's session
/// files they point at are real.
final class ProcessAgentTapRunnerTests: XCTestCase {
    private var root: URL!
    private var config: URL!
    private var tmuxAnswers: URL!
    private var started: [Process] = []
    /// Processes a started shell launched; `Process` doesn't know them, so tearDown kills them by pid.
    private var startedByShell: [Int32] = []
    private let pane = UUID()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentTapTests-\(UUID().uuidString)")
        config = root.appendingPathComponent("claude")
        tmuxAnswers = root.appendingPathComponent("tmux-answers")
        for dir in [config.appendingPathComponent("sessions"), config.appendingPathComponent("projects/-w"),
                    tmuxAnswers!] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        for pid in startedByShell { kill(pid, SIGTERM) }
        for process in started where process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Fixtures

    /// Start a long-running stand-in carrying `environment`. It is an ad-hoc re-signed copy of `/bin/sleep`:
    /// macOS hides the environment of Apple platform binaries from `ps -E`, while a third-party binary
    /// like Claude Code's or tmux's shows it.
    @discardableResult
    private func startStandIn(environment: [String: String] = [:]) throws -> Process {
        let process = Process()
        process.executableURL = try standIn()
        process.arguments = ["30"]
        process.environment = environment
        try process.run()
        started.append(process)
        return process
    }

    private func standIn() throws -> URL {
        let url = root.appendingPathComponent("standin")
        guard !FileManager.default.fileExists(atPath: url.path) else { return url }
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: url.path)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", url.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        return url
    }

    /// Register `pid` as a Claude Code session under `configDir` (default: the scratch config the poll is
    /// pointed at), the way Claude Code writes `sessions/<pid>.json`.
    private func register(_ pid: Int32, session: String, configDir: URL? = nil) throws {
        let file = (configDir ?? config).appendingPathComponent("sessions/\(pid).json")
        try Data(#"{"pid":\#(pid),"sessionId":"\#(session)","cwd":"/w","status":"busy"}"#.utf8).write(to: file)
    }

    /// A Claude Code session started in this pane: the process carries the pane's tag.
    private func startClaude(tag: UUID, session: String, configDir: URL? = nil,
                             extraEnvironment: [String: String] = [:]) throws {
        let claude = try startStandIn(environment: [AgentTap.paneTagVariable: AgentTap.paneTagValue(tag)]
                                          .merging(extraEnvironment) { $1 })
        try register(claude.processIdentifier, session: session, configDir: configDir)
    }

    private func writeTranscript(_ session: String, _ text: String) throws {
        try Data(text.utf8).write(to: config.appendingPathComponent("projects/-w/\(session).jsonl"))
    }

    /// A tmux client started in this pane: it carries the pane's tag; the session it shows does not.
    private func startTmuxClient(tag: UUID) throws -> Int32 {
        try startStandIn(environment: [AgentTap.paneTagVariable: AgentTap.paneTagValue(tag)]).processIdentifier
    }

    /// What the fake tmux answers: `clients` is `(client pid, session id, active pane pid)`, `panes` maps a
    /// session id to its panes' pids.
    private func tmuxServer(clients: [(Int32, String, Int32)], panes: [String: [Int32]]) throws {
        let fake = root.appendingPathComponent("bin/tmux")
        try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        #!/bin/sh
        # list-clients → clients; list-panes … -t <session> … → panes-<session>
        while [ $# -gt 0 ]; do
          [ "$1" = list-clients ] && exec cat "\(tmuxAnswers.path)/clients"
          [ "$1" = -t ] && exec cat "\(tmuxAnswers.path)/panes-$2"
          shift
        done

        """.utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        try Data(clients.map { "\($0.0) \($0.1) \($0.2)\n" }.joined().utf8)
            .write(to: tmuxAnswers.appendingPathComponent("clients"))
        for (session, pids) in panes {
            try Data(pids.map { "\($0)\n" }.joined().utf8)
                .write(to: tmuxAnswers.appendingPathComponent("panes-\(session)"))
        }
        // tmux's socket directory; the script asks the server behind each entry.
        let sockets = root.appendingPathComponent("tmux-\(getuid())")
        try FileManager.default.createDirectory(at: sockets, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: sockets.appendingPathComponent("default").path, contents: nil)
    }

    private func poll(pane: UUID, sessionId: String? = nil, offset: Int = -1,
                      pollerConfigDir: String? = nil) async throws -> AgentTapPoll? {
        let base = AgentTap.invocation(target: .local, pane: pane, sessionId: sessionId, offset: offset)
        let path = root.appendingPathComponent("bin").path + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? "")
        let run = AgentTapInvocation(executable: base.executable, arguments: base.arguments,
                                     environment: ["CLAUDE_CONFIG_DIR": pollerConfigDir ?? config.path,
                                                   "HOME": root.path, "TMUX_TMPDIR": root.path, "PATH": path],
                                     stdin: base.stdin)
        return AgentTap.parse(try await ProcessAgentTapRunner().run(run))
    }

    private let line = #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit","input":{"file_path":"/w/a.swift"}}]}}"# + "\n"

    // MARK: Claude started in the pane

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

    // MARK: Claude inside tmux (#144)

    func testFindsClaudeInTheActivePaneOfTheTaggedTmuxClient() async throws {
        let client = try startTmuxClient(tag: pane)
        let claude = try startStandIn().processIdentifier
        try register(claude, session: "sess-t")
        try writeTranscript("sess-t", line)
        try tmuxServer(clients: [(client, "$1", claude)], panes: ["$1": [claude]])
        let result = try await poll(pane: pane)
        XCTAssertEqual(result?.sessionId, "sess-t")
        XCTAssertEqual(result?.chunk?.bytes.count, line.utf8.count)
    }

    /// The usual case: the pane runs a shell and Claude is the shell's child.
    func testFindsClaudeStartedFromThePanesShell() async throws {
        let client = try startTmuxClient(tag: pane)
        let pidFile = root.appendingPathComponent("claude.pid")
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "'\(try standIn().path)' 30 & echo $! > '\(pidFile.path)'; wait"]
        shell.environment = [:]
        try shell.run()
        started.append(shell)
        var claude: Int32?
        for _ in 0..<100 where claude == nil {
            claude = (try? String(contentsOf: pidFile, encoding: .utf8))
                .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            if claude == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        startedByShell += claude.map { [$0] } ?? []
        try register(try XCTUnwrap(claude), session: "sess-sh")
        try tmuxServer(clients: [(client, "$1", shell.processIdentifier)], panes: ["$1": [shell.processIdentifier]])
        let result = try await poll(pane: pane)
        XCTAssertEqual(result?.sessionId, "sess-sh")
    }

    func testFindsClaudeInAnotherPaneOfTheClientsSession() async throws {
        let client = try startTmuxClient(tag: pane)
        let idleShell = try startStandIn().processIdentifier
        let claude = try startStandIn().processIdentifier
        try register(claude, session: "sess-other-pane")
        try tmuxServer(clients: [(client, "$2", idleShell)], panes: ["$2": [idleShell, claude]])
        let result = try await poll(pane: pane)
        XCTAssertEqual(result?.sessionId, "sess-other-pane")
    }

    /// The tile follows what the tab shows: the active pane's Claude, even when another pane's is newer.
    func testTheActivePanesClaudeWinsOverANewerOneInTheSameSession() async throws {
        let client = try startTmuxClient(tag: pane)
        let active = try startStandIn().processIdentifier
        let other = try startStandIn().processIdentifier
        try register(active, session: "sess-active")
        try register(other, session: "sess-newer")
        let activeFile = config.appendingPathComponent("sessions/\(active).json").path
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)],
                                              ofItemAtPath: activeFile)
        try tmuxServer(clients: [(client, "$1", active)], panes: ["$1": [other, active]])
        let result = try await poll(pane: pane)
        XCTAssertEqual(result?.sessionId, "sess-active")
    }

    func testAnotherTabsTmuxClientIsNotThisPanesSession() async throws {
        let otherClient = try startTmuxClient(tag: UUID())
        let claude = try startStandIn().processIdentifier
        try register(claude, session: "sess-theirs")
        try tmuxServer(clients: [(otherClient, "$1", claude)], panes: ["$1": [claude]])
        let result = try await poll(pane: pane)
        XCTAssertEqual(result, AgentTapPoll(sessionId: nil, chunk: nil))
    }

    /// A tmux server started by this tab's client copies the tab's tag into its global environment, so
    /// Claude in *other* tabs' sessions carries it too. Once the tag is on a tmux client, only tmux says
    /// which session is this tab's.
    func testATaggedTmuxClientNeverFallsBackToProcessesThatInheritedTheTag() async throws {
        let client = try startTmuxClient(tag: pane)
        let idleShell = try startStandIn().processIdentifier
        try startClaude(tag: pane, session: "sess-in-another-tabs-tmux-session")
        try tmuxServer(clients: [(client, "$1", idleShell)], panes: ["$1": [idleShell]])
        let result = try await poll(pane: pane)
        XCTAssertEqual(result, AgentTapPoll(sessionId: nil, chunk: nil))
    }

    func testATabWithoutTmuxStillFindsItsClaudeWhileATmuxServerRuns() async throws {
        let otherClient = try startTmuxClient(tag: UUID())
        let otherClaude = try startStandIn().processIdentifier
        try tmuxServer(clients: [(otherClient, "$1", otherClaude)], panes: ["$1": [otherClaude]])
        try startClaude(tag: pane, session: "sess-plain")
        let result = try await poll(pane: pane)
        XCTAssertEqual(result?.sessionId, "sess-plain")
    }

    // MARK: A known process and several panes (#156)

    private func reports(_ queries: [AgentTapQuery], pollerConfigDir: String? = nil) async throws -> [AgentTapReport?] {
        AgentTap.reports(try await output(queries, pollerConfigDir: pollerConfigDir), panes: queries.map(\.pane))
    }

    private func output(_ queries: [AgentTapQuery], pollerConfigDir: String? = nil) async throws -> Data {
        try await output(arguments: AgentTap.invocation(target: .local, queries: queries).arguments,
                         pollerConfigDir: pollerConfigDir)
    }

    /// The local poll script run with `arguments` exactly (`-s -- …`).
    private func output(arguments: [String], pollerConfigDir: String? = nil) async throws -> Data {
        let base = AgentTap.invocation(target: .local, queries: [])
        let path = root.appendingPathComponent("bin").path + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? "")
        let run = AgentTapInvocation(executable: base.executable, arguments: arguments,
                                     environment: ["CLAUDE_CONFIG_DIR": pollerConfigDir ?? config.path,
                                                   "HOME": root.path, "TMUX_TMPDIR": root.path, "PATH": path],
                                     stdin: base.stdin)
        return try await ProcessAgentTapRunner().run(run)
    }

    private func query(_ pane: UUID, claude: ClaudeProcess? = nil, session: String? = nil, offset: Int = -1) -> AgentTapQuery {
        AgentTapQuery(pane: pane, sessionId: session, offset: offset, claude: claude)
    }

    func testReportsTheProcessItFoundAndItsConfigFolder() async throws {
        try startClaude(tag: pane, session: "sess-1")
        let pid = try XCTUnwrap(started.last?.processIdentifier)
        let result = try await reports([query(pane)])
        XCTAssertEqual(result.first??.claude?.pid, pid)
        XCTAssertEqual(result.first??.claude?.configDirectory, config.path)
        XCTAssertNotNil(result.first??.claude?.started, "the process's start time, to tell it from a later one with its pid")
    }

    func testAProcessFoundThroughTmuxSaysSo() async throws {
        let client = try startTmuxClient(tag: pane)
        let claude = try startStandIn().processIdentifier
        try register(claude, session: "sess-t")
        try tmuxServer(clients: [(client, "$1", claude)], panes: ["$1": [claude]])
        let result = try await reports([query(pane)])
        XCTAssertEqual(result.first??.claude?.pid, claude)
        XCTAssertEqual(result.first??.claude?.throughTmux, true)
    }

    /// The Claude a search finds for `pane`, start time and all: what the next poll names.
    private func found(in pane: UUID, pollerConfigDir: String? = nil) async throws -> ClaudeProcess {
        let first = try await reports([query(pane)], pollerConfigDir: pollerConfigDir)
        return try XCTUnwrap(first.first??.claude)
    }

    /// The process found is the one checked next time, start time and all — before any search: asked for
    /// another pane, only that check can find it.
    func testAKnownProcessWithTheStartTimeFoundIsTheAnswer() async throws {
        try startClaude(tag: pane, session: "sess-known")
        try writeTranscript("sess-known", line)
        let known = try await found(in: pane)
        let result = try await reports([query(UUID(), claude: known)])
        XCTAssertEqual(result.first??.poll.sessionId, "sess-known")
        XCTAssertEqual(result.first??.poll.chunk?.bytes.count, line.utf8.count)
        XCTAssertEqual(result.first??.claude, known)
    }

    /// A hint without a start can't tell the process from a later one given its pid: the pane is searched.
    /// (The app never sends one; the script refuses it all the same.) Here the process carries no tag, so
    /// only an accepted hint could find it.
    func testAHintWithoutAStartIsSearchedFor() async throws {
        let untagged = try startStandIn().processIdentifier
        try register(untagged, session: "sess-known")
        for hint in ["pid=\(untagged)", "pid=\(untagged)@", "pid=\(untagged)@-"] {
            let output = try await output(arguments: ["-s", "--", hint, pane.uuidString, "-", "-1"])
            XCTAssertEqual(AgentTap.reports(output, panes: [pane]).first??.poll, AgentTapPoll(sessionId: nil, chunk: nil), hint)
        }
    }

    /// A pid that now belongs to another process — reused, with the old Claude's session file left behind —
    /// is not the known process: its start time differs, so the pane is searched.
    func testAKnownPidThatStartedAtAnotherTimeIsSearchedFor() async throws {
        let untagged = try startStandIn().processIdentifier
        try register(untagged, session: "sess-stale")
        let result = try await reports([query(pane, claude: ClaudeProcess(pid: untagged, configDirectory: config.path,
                                                                           started: "1"))])
        XCTAssertEqual(result.first??.poll, AgentTapPoll(sessionId: nil, chunk: nil))
    }

    func testAKnownProcessThatExitedIsSearchedFor() async throws {
        let gone = try startStandIn()
        try register(gone.processIdentifier, session: "sess-gone")
        gone.terminate()
        let reaped = Date() + 3
        while gone.isRunning, Date() < reaped { try await Task.sleep(for: .milliseconds(20)) }
        try startClaude(tag: pane, session: "sess-now")
        let known = ClaudeProcess(pid: gone.processIdentifier, configDirectory: config.path, started: "Wed_Dec_23_20:54:10_2026")
        let result = try await reports([query(pane, claude: known, session: "sess-gone", offset: 0)])
        XCTAssertEqual(result.first??.poll.sessionId, "sess-now")
    }

    func testAKnownProcessNoLongerRegisteredIsSearchedFor() async throws {
        try startClaude(tag: pane, session: "sess-ended")
        let known = try await found(in: pane)
        try FileManager.default.removeItem(at: config.appendingPathComponent("sessions/\(known.pid).json"))
        let result = try await reports([query(UUID(), claude: known)])
        XCTAssertEqual(result.first??.poll, AgentTapPoll(sessionId: nil, chunk: nil))
    }

    /// A remote poll doesn't run the user's rc files: the known process's own environment names its folder.
    func testAKnownProcessUnderAConfigDirSetOnlyInItsEnvironment() async throws {
        let custom = root.appendingPathComponent("custom-claude")
        try FileManager.default.createDirectory(at: custom.appendingPathComponent("sessions"),
                                                withIntermediateDirectories: true)
        try startClaude(tag: pane, session: "sess-c", configDir: custom, extraEnvironment: ["CLAUDE_CONFIG_DIR": custom.path])
        let unset = root.appendingPathComponent("unset").path
        let known = try await found(in: pane, pollerConfigDir: unset)
        let result = try await reports([query(UUID(), claude: known)], pollerConfigDir: unset)
        XCTAssertEqual(result.first??.poll.sessionId, "sess-c")
        XCTAssertEqual(result.first??.claude?.configDirectory, custom.path)
    }

    /// Put a logging wrapper named `tool` first on the poll's PATH, in front of `real`.
    private func logCalls(of tool: String, real: String) throws {
        let wrapper = root.appendingPathComponent("bin/\(tool)")
        try FileManager.default.createDirectory(at: wrapper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho \"$*\" >> '\(root.path)/\(tool).calls'\nexec '\(real)' \"$@\"\n".utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
    }

    private func calls(of tool: String, containing text: String) -> Int {
        let log = (try? String(contentsOf: root.appendingPathComponent("\(tool).calls"), encoding: .utf8)) ?? ""
        return log.split(separator: "\n").filter { $0.contains(text) }.count
    }

    /// A run's search cost doesn't grow with its panes (#156): tmux is asked for its clients, and the
    /// process table is read, once per run however many panes it searches.
    func testTmuxAndTheProcessTableAreReadOncePerRun() async throws {
        let other = UUID()
        let client = try startTmuxClient(tag: pane)
        let otherClient = try startTmuxClient(tag: other)
        let claude = try startStandIn().processIdentifier
        let otherClaude = try startStandIn().processIdentifier
        try register(claude, session: "sess-a")
        try register(otherClaude, session: "sess-b")
        try tmuxServer(clients: [(client, "$1", claude), (otherClient, "$2", otherClaude)],
                       panes: ["$1": [claude], "$2": [otherClaude]])
        let fakeTmux = root.appendingPathComponent("bin/tmux-answers")
        try FileManager.default.moveItem(at: root.appendingPathComponent("bin/tmux"), to: fakeTmux)
        try logCalls(of: "tmux", real: fakeTmux.path)
        try logCalls(of: "ps", real: "/bin/ps")
        let result = try await reports([query(pane), query(UUID()), query(other)])
        XCTAssertEqual(result.map { $0?.poll.sessionId }, ["sess-a", nil, "sess-b"])
        XCTAssertEqual(calls(of: "tmux", containing: "list-clients"), 1)
        XCTAssertEqual(calls(of: "ps", containing: "ppid="), 1)
    }

    /// Each block names its pane, so an answer can only land on the tile it belongs to.
    func testEachBlockNamesItsPane() async throws {
        let other = UUID()
        let text = String(decoding: try await output([query(pane), query(other)]), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("BOSUN-TAP 1 \(pane.uuidString)\n"), text)
        XCTAssertTrue(text.contains("\nBOSUN-TAP 1 \(other.uuidString)\n"), text)
    }

    func testOnePollAnswersSeveralPanesInOrder() async throws {
        let other = UUID(), idle = UUID()
        try startClaude(tag: pane, session: "sess-a")
        try startClaude(tag: other, session: "sess-b")
        try writeTranscript("sess-b", line)
        let result = try await reports([query(pane), query(idle), query(other)])
        XCTAssertEqual(result.map { $0?.poll.sessionId }, ["sess-a", nil, "sess-b"])
        XCTAssertEqual(result[1]?.poll, AgentTapPoll(sessionId: nil, chunk: nil))
        XCTAssertEqual(result[2]?.poll.chunk?.bytes.count, line.utf8.count)
    }
}
