import XCTest
@testable import Domain

/// Contract tests for the agent-tap side channel (#137): the exact processes a poll launches, the
/// control-socket path rule, and how a poll's output is read.
final class AgentTapTests: XCTestCase {
    private let pane = UUID(uuidString: "3F2A9C1E-7B44-4D0A-9E21-55AA66BB77CC")!

    // MARK: Control path

    func testControlPathIsTheDirectoryPlusTwelveHexOfThePaneId() {
        XCTAssertEqual(AgentTap.controlPath(directory: "/Users/me/Library/Application Support/bosun/ssh", pane: pane),
                       "/Users/me/Library/Application Support/bosun/ssh/3f2a9c1e7b44")
    }

    func testControlPathIgnoresATrailingSlash() {
        XCTAssertEqual(AgentTap.controlPath(directory: "/tmp/s/", pane: pane), "/tmp/s/3f2a9c1e7b44")
    }

    func testControlPathOfExactly86BytesIsAllowed() {
        let directory = "/" + String(repeating: "d", count: 86 - 1 - 1 - 12)
        XCTAssertEqual(AgentTap.controlPath(directory: directory, pane: pane)?.utf8.count, 86)
    }

    func testControlPathLongerThan86BytesIsRefusedSoSshNeverExits255() {
        let directory = "/" + String(repeating: "d", count: 86 - 1 - 12)
        XCTAssertNil(AgentTap.controlPath(directory: directory, pane: pane))
    }

    func testControlPathInADirectoryWithAPercentIsRefused() {
        XCTAssertNil(AgentTap.controlPath(directory: "/tmp/100%", pane: pane))
    }

    func testControlPathInADirectoryWithSshQuoteCharactersIsRefused() {
        XCTAssertNil(AgentTap.controlPath(directory: "/tmp/a\"b", pane: pane))
        XCTAssertNil(AgentTap.controlPath(directory: "/tmp/a\\b", pane: pane))
        XCTAssertNil(AgentTap.controlPath(directory: "/tmp/a\nb", pane: pane))
    }

    /// ssh splits an `-o` value on whitespace itself, so `Application Support` must reach it quoted.
    func testSshOptionValueDoubleQuotesThePathForSshsOwnParser() {
        XCTAssertEqual(AgentTap.sshOptionValue("/Users/me/Library/Application Support/bosun/ssh/abc"),
                       "\"/Users/me/Library/Application Support/bosun/ssh/abc\"")
    }

    // MARK: Invocation

    func testLocalPollRunsTheScriptThroughShOnStdin() {
        let run = AgentTap.invocation(target: .local, pane: pane, sessionId: "abc-123", offset: 4096)
        XCTAssertEqual(run.executable, "/bin/sh")
        XCTAssertEqual(run.arguments, ["-s", "--", pane.uuidString, "abc-123", "4096"])
        XCTAssertEqual(run.environment, [:])
        XCTAssertEqual(run.stdin, AgentTap.script)
    }

    func testFirstPollAsksForTheTail() {
        let run = AgentTap.invocation(target: .local, pane: pane, sessionId: nil, offset: -1)
        XCTAssertEqual(run.arguments.suffix(2), ["-", "-1"])
    }

    func testSshPollRidesOnlyThePanesControlSocket() {
        let run = AgentTap.invocation(target: .ssh(controlPath: "/tmp/s/3f2a9c1e7b44"), pane: pane,
                                      sessionId: nil, offset: -1)
        XCTAssertEqual(run.executable, "/usr/bin/ssh")
        XCTAssertEqual(run.arguments, [
            "-F", "none",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=\"/tmp/s/3f2a9c1e7b44\"",
            "-o", "ProxyCommand=/usr/bin/false",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=5",
            "-T", "bosun-pane",
            "/bin/sh -s -- \(pane.uuidString) - -1",
        ])
        XCTAssertEqual(run.environment, ["SHELL": "/bin/sh"])
        XCTAssertEqual(run.stdin, AgentTap.script)
    }

    func testARemoteSessionIdOutsideTheUuidAlphabetNeverReachesTheRemoteShell() {
        let run = AgentTap.invocation(target: .ssh(controlPath: "/tmp/s/x"), pane: pane,
                                      sessionId: "x; rm -rf ~", offset: 10)
        XCTAssertEqual(run.arguments.last, "/bin/sh -s -- \(pane.uuidString) - 10")
    }

    /// macOS `/bin/sh` is bash 3.2 (it misparses `case … )` inside `$( … )`); Debian and Ubuntu's is dash.
    func testScriptParsesUnderBashAndDash() throws {
        for shell in ["/bin/sh", "/bin/dash"] where FileManager.default.isExecutableFile(atPath: shell) {
            let sh = Process()
            sh.executableURL = URL(fileURLWithPath: shell)
            sh.arguments = ["-n"]
            let input = Pipe()
            sh.standardInput = input
            try sh.run()
            input.fileHandleForWriting.write(Data(AgentTap.script.utf8))
            try input.fileHandleForWriting.close()
            sh.waitUntilExit()
            XCTAssertEqual(sh.terminationStatus, 0, shell)
        }
    }

    // MARK: Parse

    private func output(_ text: String) -> Data { Data(text.utf8) }

    func testParseNoSession() {
        XCTAssertEqual(AgentTap.parse(output("BOSUN-TAP 1\nsession -\nBOSUN-TAP END\n")),
                       AgentTapPoll(sessionId: nil, chunk: nil))
    }

    func testParseSessionWithoutTranscript() {
        let text = "BOSUN-TAP 1\nsession {\"pid\":42,\"sessionId\":\"s-1\",\"cwd\":\"/w\"}\nBOSUN-TAP END\n"
        XCTAssertEqual(AgentTap.parse(output(text)), AgentTapPoll(sessionId: "s-1", chunk: nil))
    }

    func testParseChunkTakesExactlyTheDeclaredBytes() {
        let body = "{\"a\":1}\n{\"b\":"
        let text = "BOSUN-TAP 1\nsession {\"sessionId\":\"s-1\"}\nchunk 100 \(100 + body.utf8.count)\n\(body)\nBOSUN-TAP END\n"
        XCTAssertEqual(AgentTap.parse(output(text)),
                       AgentTapPoll(sessionId: "s-1",
                                    chunk: .init(start: 100, end: 100 + body.utf8.count, bytes: Data(body.utf8))))
    }

    func testParseWithoutTheEndMarkerIsUnknownNotNoSession() {
        XCTAssertNil(AgentTap.parse(output("BOSUN-TAP 1\nsession -\n")))
        XCTAssertNil(AgentTap.parse(output("BOSUN-TAP 1\nsession {\"sessionId\":\"s\"}\nchunk 0 10\nshort")))
    }

    func testParseGarbageIsUnknown() {
        XCTAssertNil(AgentTap.parse(output("")))
        XCTAssertNil(AgentTap.parse(output("Permission denied (publickey).\n")))
        XCTAssertNil(AgentTap.parse(output("BOSUN-TAP 1\nsession not-json\nBOSUN-TAP END\n")))
    }
}
