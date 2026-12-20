import XCTest
import Domain

/// GitHub meters REST (`core`), GraphQL and search separately and names the budget a response
/// spent in `x-ratelimit-resource`. `RateLimit.parse` reads that name; `RateLimitBudgets` keeps one
/// snapshot per budget so one budget's reading never overwrites another's.
final class RateLimitBudgetsTests: XCTestCase {
    private let reset = Date(timeIntervalSince1970: 1_700_000_000)

    private func headers(remaining: Int, resource: String? = nil) -> [String: String] {
        var result = ["x-ratelimit-limit": "5000", "x-ratelimit-remaining": "\(remaining)",
                      "x-ratelimit-reset": "1700000000"]
        result["x-ratelimit-resource"] = resource
        return result
    }

    private func snapshot(remaining: Int, resource: RateLimitResource? = nil) -> RateLimit {
        RateLimit(limit: 5000, remaining: remaining, resetAt: reset, resource: resource)
    }

    // MARK: Parsing

    func testParseReadsTheResourceHeader() {
        XCTAssertEqual(RateLimit.parse(headers: headers(remaining: 10, resource: "graphql"))?.resource, .graphql)
    }

    func testResourceNameAndHeaderIgnoreCase() {
        let limit = RateLimit.parse(headers: ["X-RateLimit-Limit": "5000", "X-RateLimit-Remaining": "1",
                                              "X-RateLimit-Reset": "1", "X-RateLimit-Resource": "GraphQL"])
        XCTAssertEqual(limit?.resource, .graphql)
    }

    func testParseWithoutTheResourceHeaderLeavesItUnnamed() {
        XCTAssertNil(RateLimit.parse(headers: headers(remaining: 10))?.resource)
    }

    func testAnyResourceNameIsKept() {
        XCTAssertEqual(RateLimit.parse(headers: headers(remaining: 10, resource: "code_search"))?.resource,
                       RateLimitResource("code_search"))
    }

    // MARK: One snapshot per budget

    func testEachBudgetKeepsItsOwnSnapshot() {
        var budgets = RateLimitBudgets()
        budgets.record(snapshot(remaining: 40, resource: .core), fallback: .core)
        budgets.record(snapshot(remaining: 4_900, resource: .graphql), fallback: .core)

        XCTAssertEqual(budgets.snapshot(for: .core)?.remaining, 40,
                       "a later GraphQL reading must not overwrite the REST one")
        XCTAssertEqual(budgets.snapshot(for: .graphql)?.remaining, 4_900)
    }

    func testANewerSnapshotReplacesTheSameBudget() {
        var budgets = RateLimitBudgets()
        budgets.record(snapshot(remaining: 4_000, resource: .graphql), fallback: .graphql)
        budgets.record(snapshot(remaining: 3_990, resource: .graphql), fallback: .graphql)

        XCTAssertEqual(budgets.snapshot(for: .graphql)?.remaining, 3_990)
    }

    func testAnUnnamedSnapshotIsFiledUnderTheFallback() {
        var budgets = RateLimitBudgets()
        budgets.record(snapshot(remaining: 70), fallback: .search)

        XCTAssertEqual(budgets.snapshot(for: .search)?.remaining, 70)
        XCTAssertNil(budgets.snapshot(for: .core))
    }

    func testAnUnreportedBudgetHasNoSnapshot() {
        XCTAssertNil(RateLimitBudgets().snapshot(for: .graphql))
    }
}
