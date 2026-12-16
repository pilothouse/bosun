import XCTest
@testable import Domain

/// Contract tests for the route chain: which addresses a connection is tried at, in which order, and
/// which name its host key is trusted under.
final class ConnectionRouteTests: XCTestCase {

    func testWithoutTailscaleTheChainIsTheMainHostAlone() {
        let chain = ConnectionRoutes.chain(host: "192.168.1.20", tailscaleHost: nil)

        XCTAssertEqual(chain, [ConnectionRoute(host: "192.168.1.20", via: .direct, hostKeyName: "192.168.1.20")])
    }

    func testTailscaleComesAfterTheMainHost() {
        let chain = ConnectionRoutes.chain(host: "192.168.1.20", tailscaleHost: "studio.tail1234.ts.net")

        XCTAssertEqual(chain.map(\.host), ["192.168.1.20", "studio.tail1234.ts.net"])
        XCTAssertEqual(chain.map(\.via), [.direct, .tailscale])
    }

    func testEveryRouteTrustsTheHostKeyUnderTheMainHost() {
        let chain = ConnectionRoutes.chain(host: "192.168.1.20", tailscaleHost: "studio.tail1234.ts.net")

        XCTAssertEqual(chain.map(\.hostKeyName), ["192.168.1.20", "192.168.1.20"])
    }

    func testBlankTailscaleHostAddsNoRoute() {
        XCTAssertEqual(ConnectionRoutes.chain(host: "h", tailscaleHost: "   ").count, 1)
    }

    func testTailscaleHostIsTrimmed() {
        let chain = ConnectionRoutes.chain(host: "h", tailscaleHost: "  studio.ts.net \n")

        XCTAssertEqual(chain.last?.host, "studio.ts.net")
    }

    func testTailscaleHostStartingWithADashAddsNoRoute() {
        // A synced record from another device skips validation; ssh must never get it as an option.
        XCTAssertEqual(ConnectionRoutes.chain(host: "h", tailscaleHost: " -oProxyCommand=touch /tmp/x").count, 1)
    }

    func testTailscaleHostSameAsMainHostAddsNoRoute() {
        XCTAssertEqual(ConnectionRoutes.chain(host: "Studio.ts.net", tailscaleHost: "studio.ts.net").count, 1)
    }

    func testDirectRouteNeedsNoHostKeyAlias() {
        let direct = ConnectionRoute(host: "192.168.1.20", via: .direct, hostKeyName: "192.168.1.20")

        XCTAssertNil(direct.hostKeyAlias)
    }

    func testTailscaleRouteChecksTheKeyUnderTheMainHost() {
        let tailscale = ConnectionRoute(host: "studio.ts.net", via: .tailscale, hostKeyName: "192.168.1.20")

        XCTAssertEqual(tailscale.hostKeyAlias, "192.168.1.20")
    }

    func testProbeTimeoutIsOneSecond() {
        XCTAssertEqual(ConnectionRoutes.probeTimeout, 1)
    }
}
