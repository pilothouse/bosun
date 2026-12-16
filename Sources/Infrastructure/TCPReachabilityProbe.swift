import Application
import Foundation
import Network

/// `ReachabilityProbe` over Network.framework: opens a TCP connection to `host:port` and reports
/// whether it became ready before `timeout`. Nothing is sent; the connection is cancelled the moment
/// the answer is known. Builds for macOS and iOS alike (it is part of `BosunCore`).
///
/// `.waiting` counts as "no": Network.framework parks a refused or unroutable connection there to
/// retry later, and a probe has no later — the next route is the retry.
public struct TCPReachabilityProbe: ReachabilityProbe {
    public init() {}

    public func answers(host: String, port: Int, timeout: TimeInterval) async -> Bool {
        guard let rawPort = UInt16(exactly: port), rawPort > 0,
              let endpointPort = NWEndpoint.Port(rawValue: rawPort) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: .tcp)
        let queue = DispatchQueue(label: "bosun.reachability-probe")
        return await withCheckedContinuation { continuation in
            let attempt = ProbeAttempt(connection: connection, continuation: continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: attempt.finish(answered: true)
                case .waiting, .failed, .cancelled: attempt.finish(answered: false)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { attempt.finish(answered: false) }
        }
    }
}

/// Resumes the probe's continuation exactly once — whichever of the state handler and the timeout
/// comes first — and tears the connection down. Every call arrives on the probe's one serial queue,
/// so the plain `var` needs no lock.
private final class ProbeAttempt: @unchecked Sendable {
    private let connection: NWConnection
    private var continuation: CheckedContinuation<Bool, Never>?

    init(connection: NWConnection, continuation: CheckedContinuation<Bool, Never>) {
        self.connection = connection
        self.continuation = continuation
    }

    func finish(answered: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(returning: answered)
    }
}
