import Application
import Domain
import Foundation

/// The GraphQL wire envelope — the request body, the `{ data, errors }` response wrapper, and the
/// page cursor — shared by `GitHubAPIClient`'s transport and the batched-items adapter that reuses
/// it. Split out of `GitHubAPIClient.swift` to keep that file under the lint's length cap; these are
/// transport shapes with no behaviour, so they read better away from the client's endpoint methods.

struct GraphQLRequest: Encodable {
    let query: String
    let variables: [String: GraphQLValue]
}

struct GraphQLResponse<T: Decodable>: Decodable {
    let data: T?
    let errors: [GraphQLError]?
}

struct GraphQLError: Decodable {
    let message: String
    /// GitHub's error kind, e.g. `RATE_LIMITED`, `FORBIDDEN`, `NOT_FOUND`; absent on some errors.
    let type: String?
}

struct PageInfo: Decodable {
    let hasNextPage: Bool
    let endCursor: String?
    /// The cursor to fetch after, or nil when this was the last page.
    var next: String? { hasNextPage ? endCursor : nil }
}

/// Namespace for reading a GraphQL body without committing to its `data` shape.
enum GraphQLEnvelope {
    /// The `GitHubAPIError` a GraphQL body's `errors` stand for, or nil when it has none. It reads the
    /// raw bytes, so it still works when the typed decode of `data` was the thing that failed.
    ///
    /// GitHub reports a spent GraphQL budget as HTTP 200 with a `RATE_LIMITED` error rather than the
    /// REST 403, so that (or any error while this response's headers say the budget is spent) reads
    /// as `.rateLimited` with the reset time. Anything else keeps GitHub's own wording as `.graphQL`:
    /// it is user-actionable ("Resource protected by organization SAML enforcement. You must grant
    /// your OAuth token access to this organization."), so it must not be flattened.
    static func apiError(in data: Data, rateLimit: RateLimit?) -> GitHubAPIError? {
        struct ErrorsOnly: Decodable { let errors: [GraphQLError]? }
        guard let envelope = try? JSONDecoder().decode(ErrorsOnly.self, from: data),
              let errors = envelope.errors, !errors.isEmpty else { return nil }
        if errors.contains(where: { $0.type == "RATE_LIMITED" }) || rateLimit?.isExhausted == true {
            return .rateLimited(resetAt: rateLimit?.resetAt)
        }
        return .graphQL(errors.map(\.message).joined(separator: "; "))
    }
}
