import Network
import XCTest
@testable import Infrastructure

/// Integration tests for the TCP probe against real sockets on loopback: a listening port answers, a
/// closed one doesn't, and an address that never replies gives up at the timeout instead of hanging.
final class TCPReachabilityProbeTests: XCTestCase {

    private let probe = TCPReachabilityProbe()

    /// A loopback listener on a free port; returns once it is ready, with the port it got.
    private func startListener() async throws -> (NWListener, Int) {
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in connection.cancel() }
        let queue = DispatchQueue(label: "probe-tests.listener")
        let ready = expectation(description: "listener ready")
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        listener.start(queue: queue)
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port?.rawValue)
        return (listener, Int(port))
    }

    func testListeningPortAnswers() async throws {
        let (listener, port) = try await startListener()
        defer { listener.cancel() }

        let answered = await probe.answers(host: "127.0.0.1", port: port, timeout: 2)

        XCTAssertTrue(answered)
    }

    func testClosedPortDoesNotAnswer() async throws {
        let (listener, port) = try await startListener()
        listener.cancel()
        try await Task.sleep(nanoseconds: 100_000_000)   // let the socket close

        let started = Date()
        let answered = await probe.answers(host: "127.0.0.1", port: port, timeout: 2)

        XCTAssertFalse(answered)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5, "a refused connection fails fast")
    }

    func testSilentAddressGivesUpAtTheTimeout() async {
        // 192.0.2.0/24 is TEST-NET-1: never routed, so nothing ever answers there.
        let started = Date()
        let answered = await probe.answers(host: "192.0.2.1", port: 22, timeout: 0.3)

        XCTAssertFalse(answered)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
    }

    func testOutOfRangePortDoesNotAnswer() async {
        let answered = await probe.answers(host: "127.0.0.1", port: 70_000, timeout: 1)

        XCTAssertFalse(answered)
    }
}
