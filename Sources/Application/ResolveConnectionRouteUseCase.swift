import Domain
import Foundation

/// Walks a connection's route chain (`ConnectionRoutes.chain`) and returns the route to dial: the first
/// that accepts a TCP connection within `ConnectionRoutes.probeTimeout`, else the last one, taken
/// without asking. A connection with a single route never touches the network. Re-run on every
/// connect and reconnect, so a machine that moves between home and elsewhere follows on its own.
public struct ResolveConnectionRouteUseCase: Sendable {
    private let probe: ReachabilityProbe

    public init(probe: ReachabilityProbe) {
        self.probe = probe
    }

    /// `host` is the main address (on a phone, its own override of it); `port` is shared by every route.
    public func callAsFunction(host: String, tailscaleHost: String?, port: Int) async -> ConnectionRoute {
        let chain = ConnectionRoutes.chain(host: host, tailscaleHost: tailscaleHost)
        for route in chain.dropLast() {
            if await probe.answers(host: route.host, port: port, timeout: ConnectionRoutes.probeTimeout) {
                return route
            }
        }
        return chain[chain.count - 1]   // `chain` always holds the main host
    }
}
