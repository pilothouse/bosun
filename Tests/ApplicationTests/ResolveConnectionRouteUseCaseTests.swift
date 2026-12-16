import XCTest
import Domain
@testable import Application

/// Contract tests for the route chain walk, driven through the `ReachabilityProbe` port: the first
/// route that answers wins, the last route is taken without asking, and a connection with one route
/// never touches the network.
final class ResolveConnectionRouteUseCaseTests: XCTestCase {

    /// Answers for the hosts in `answering`; records every question it is asked.
    private actor FakeProbe: ReachabilityProbe {
        private let answering: Set<String>
        private(set) var asked: [(host: String, port: Int, timeout: TimeInterval)] = []
        init(answering: Set<String>) { self.answering = answering }
        func answers(host: String, port: Int, timeout: TimeInterval) -> Bool {
            asked.append((host, port, timeout))
            return answering.contains(host)
        }
    }

    func testMainHostThatAnswersIsUsedDirectly() async {
        let probe = FakeProbe(answering: ["192.168.1.20"])
        let resolve = ResolveConnectionRouteUseCase(probe: probe)

        let route = await resolve(host: "192.168.1.20", tailscaleHost: "studio.ts.net", port: 22)

        XCTAssertEqual(route, ConnectionRoute(host: "192.168.1.20", via: .direct, hostKeyName: "192.168.1.20"))
    }

    func testSilentMainHostFallsBackToTailscale() async {
        let probe = FakeProbe(answering: [])
        let resolve = ResolveConnectionRouteUseCase(probe: probe)

        let route = await resolve(host: "192.168.1.20", tailscaleHost: "studio.ts.net", port: 22)

        XCTAssertEqual(route, ConnectionRoute(host: "studio.ts.net", via: .tailscale, hostKeyName: "192.168.1.20"))
    }

    func testTheLastRouteIsNeverProbed() async {
        let probe = FakeProbe(answering: [])
        let resolve = ResolveConnectionRouteUseCase(probe: probe)

        _ = await resolve(host: "192.168.1.20", tailscaleHost: "studio.ts.net", port: 22)

        let asked = await probe.asked.map(\.host)
        XCTAssertEqual(asked, ["192.168.1.20"])
    }

    func testOneRouteMeansNoProbeAtAll() async {
        let probe = FakeProbe(answering: [])
        let resolve = ResolveConnectionRouteUseCase(probe: probe)

        let route = await resolve(host: "192.168.1.20", tailscaleHost: nil, port: 22)

        let asked = await probe.asked.count
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(route.host, "192.168.1.20")
    }

    func testProbeAsksOnTheConnectionPortWithTheOneSecondTimeout() async throws {
        let probe = FakeProbe(answering: [])
        let resolve = ResolveConnectionRouteUseCase(probe: probe)

        _ = await resolve(host: "192.168.1.20", tailscaleHost: "studio.ts.net", port: 2222)

        let asked = await probe.asked
        let question = try XCTUnwrap(asked.first)
        XCTAssertEqual(question.port, 2222)
        XCTAssertEqual(question.timeout, ConnectionRoutes.probeTimeout)
    }
}
