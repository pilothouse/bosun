import XCTest
@testable import Infrastructure

/// A git read returns as soon as the command exits, even when another process still holds its stdout
/// open. It used to wait for end of file, which parked a dispatch thread for as long as that process
/// lived (a terminal shell that inherited the pipe, a background child of the command).
final class GitCLIReaderPipeTests: XCTestCase {

    func testAReadReturnsWhenTheCommandExitsWhileABackgroundChildHoldsStdout() async {
        let started = Date()
        let line = await GitCLIReader(timeout: 5).run(URL(fileURLWithPath: "/bin/sh"),
                                                      ["-c", "sleep 10 & echo main"])
        XCTAssertEqual(line, "main")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testAFailingCommandStillReadsAsNil() async {
        let line = await GitCLIReader(timeout: 5).run(URL(fileURLWithPath: "/bin/sh"), ["-c", "echo nope; exit 1"])
        XCTAssertNil(line)
    }
}
