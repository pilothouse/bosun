import Foundation

/// GitHub's rate-limit snapshot, parsed from the `x-ratelimit-*` response headers. Pure: the
/// adapter reads the headers off a response and asks this type whether the budget is spent —
/// the one branch that tells a 403-with-no-budget apart from a 403-forbidden.
public struct RateLimit: Sendable, Equatable {
    public let limit: Int
    public let remaining: Int
    public let resetAt: Date
    /// The budget this snapshot belongs to (`x-ratelimit-resource`: core, graphql, search…), or nil
    /// when the response didn't name one. See `RateLimitBudgets`.
    public let resource: RateLimitResource?

    public init(limit: Int, remaining: Int, resetAt: Date, resource: RateLimitResource? = nil) {
        self.limit = limit
        self.remaining = remaining
        self.resetAt = resetAt
        self.resource = resource
    }

    /// True once the window has no calls left — the signal to surface `.rateLimited(resetAt:)`.
    public var isExhausted: Bool { remaining <= 0 }

    /// Build a snapshot from response headers, or nil if any of the three count fields is missing.
    /// `x-ratelimit-resource` is optional: older servers don't send it. Lookup is case-insensitive
    /// because header casing varies across platforms.
    public static func parse(headers: [String: String]) -> RateLimit? {
        func value(_ name: String) -> String? {
            headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        guard let limit = value("x-ratelimit-limit").flatMap({ Int($0) }),
              let remaining = value("x-ratelimit-remaining").flatMap({ Int($0) }),
              let reset = value("x-ratelimit-reset").flatMap({ TimeInterval($0) }) else {
            return nil
        }
        return RateLimit(limit: limit, remaining: remaining,
                         resetAt: Date(timeIntervalSince1970: reset),
                         resource: value("x-ratelimit-resource").map(RateLimitResource.init))
    }
}

/// One of GitHub's separately metered rate-limit budgets, as `x-ratelimit-resource` names it. REST
/// calls spend `core`, GraphQL spends `graphql` (points, not calls), and the search endpoints spend
/// `search`; GitHub has a few rarer ones too, so any name is accepted. Lowercased so header casing
/// can't split one budget into two.
public struct RateLimitResource: Hashable, Sendable {
    public let name: String

    public init(_ name: String) {
        self.name = name.trimmingCharacters(in: .whitespaces).lowercased()
    }

    public static let core = RateLimitResource("core")
    public static let graphql = RateLimitResource("graphql")
    public static let search = RateLimitResource("search")
}

/// The last rate-limit snapshot seen for each budget. A REST, a GraphQL and a search response each
/// report only their own budget, so a single "last seen" snapshot let a healthy GraphQL reading
/// mask a spent REST budget (or the reverse). Keeping one per budget lets a caller check the budget
/// its own work spends. Pure value: the API client records into it, the refresh planner reads it.
public struct RateLimitBudgets: Sendable, Equatable {
    private var snapshots: [RateLimitResource: RateLimit] = [:]

    public init() {}

    /// Record `snapshot` under the budget it names, or under `fallback` (the budget the request's
    /// transport spends) when the response didn't name one. A newer snapshot replaces the older one.
    public mutating func record(_ snapshot: RateLimit, fallback: RateLimitResource) {
        snapshots[snapshot.resource ?? fallback] = snapshot
    }

    /// The last snapshot of `resource`, or nil while no response has reported that budget.
    public func snapshot(for resource: RateLimitResource) -> RateLimit? {
        snapshots[resource]
    }
}
