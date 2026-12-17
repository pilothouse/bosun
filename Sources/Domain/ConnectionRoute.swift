import Foundation

/// One address an SSH connection can be dialed at, and the name its host key is trusted under.
public struct ConnectionRoute: Sendable, Equatable {
    public enum Via: String, Sendable, Equatable {
        /// The connection's main host (usually its LAN address).
        case direct
        /// The connection's Tailscale address.
        case tailscale
    }

    /// The address to dial.
    public let host: String
    public let via: Via
    /// The one name every route of a connection trusts the host key under: its main host. Dialing the
    /// same machine by another address must not need a second "trust this key?" — and an impostor
    /// answering on the main address somewhere else must fail the check, not be trusted.
    public let hostKeyName: String

    public init(host: String, via: Via, hostKeyName: String) {
        self.host = host
        self.via = via
        self.hostKeyName = hostKeyName
    }

    /// ssh's `HostKeyAlias` for this route: `nil` when dialing `hostKeyName` itself (the command stays
    /// as it always was), else `hostKeyName`.
    public var hostKeyAlias: String? {
        host == hostKeyName ? nil : hostKeyName
    }
}

/// The route chain for an SSH connection: the main host first, then the Tailscale address. Each link
/// gets its chance in order; the first that answers carries the connection, and the last is used
/// without asking (its failure is the connection's error). Walking it needs the network, so that part
/// is `ResolveConnectionRouteUseCase` in Application; the order and the trust name are this rule.
public enum ConnectionRoutes {
    /// How long a link gets to accept a TCP connection before the next one is tried. A LAN host
    /// answers in milliseconds; away from home the main address never answers at all.
    public static let probeTimeout: TimeInterval = 1

    /// The routes to try, in order. A blank Tailscale address, one equal to the main host, or one starting
    /// with "-" adds none. The last is `ConnectionPolicy`'s rule too, repeated here because a record
    /// synced from another device never passed this device's validation. `SSHCommand` already keeps such a
    /// value from being read as an ssh option; ssh refuses it as a host name, so it is no route to fall back to.
    public static func chain(host: String, tailscaleHost: String?) -> [ConnectionRoute] {
        let direct = ConnectionRoute(host: host, via: .direct, hostKeyName: host)
        let tailscale = tailscaleHost?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !tailscale.isEmpty, !tailscale.hasPrefix("-"),
              tailscale.lowercased() != host.lowercased() else { return [direct] }
        return [direct, ConnectionRoute(host: tailscale, via: .tailscale, hostKeyName: host)]
    }
}
