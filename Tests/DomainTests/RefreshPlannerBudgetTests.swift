import XCTest
import Domain

/// The background refresh checks the rate-limit budget its own work spends. Both units refresh
/// lists over GraphQL, so only the GraphQL budget can pause them: a spent REST budget must not stop
/// them, and a healthy REST reading must not hide a spent GraphQL budget.
final class RefreshPlannerBudgetTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let interval: TimeInterval = 15 * 60
    private let both = RefreshPlanner.Unit.allCases

    private func budgets(_ readings: [(RateLimitResource, Int, TimeInterval)]) -> RateLimitBudgets {
        var result = RateLimitBudgets()
        for (resource, remaining, resetIn) in readings {
            result.record(RateLimit(limit: 5000, remaining: remaining, resetAt: now.addingTimeInterval(resetIn),
                                    resource: resource), fallback: resource)
        }
        return result
    }

    private func next(_ budgets: RateLimitBudgets) -> RefreshPlanner.Unit? {
        RefreshPlanner.next(now: now, interval: interval, lastRefreshed: [:], applicable: both, budgets: budgets)
    }

    func testBothUnitsSpendTheGraphQLBudget() {
        XCTAssertEqual(both.map(RefreshPlanner.budget(for:)), [.graphql, .graphql])
    }

    func testASpentRESTBudgetDoesNotPauseListRefreshes() {
        XCTAssertEqual(next(budgets([(.core, 0, 600), (.graphql, 4_000, 600)])), .orgList)
    }

    func testALowGraphQLBudgetPausesListRefreshes() {
        XCTAssertNil(next(budgets([(.graphql, RefreshPlanner.safetyFloor - 1, 600)])))
    }

    func testAHealthyRESTReadingDoesNotHideASpentGraphQLBudget() {
        // The REST reading is the most recent response; a single "last seen" snapshot let it win.
        XCTAssertNil(next(budgets([(.graphql, 10, 600), (.core, 4_900, 600)])))
    }

    func testALowGraphQLBudgetResumesAfterItsReset() {
        XCTAssertEqual(next(budgets([(.graphql, 10, -1)])), .orgList)
    }

    func testAnUnreportedGraphQLBudgetCountsAsAvailable() {
        XCTAssertEqual(next(budgets([(.search, 0, 600)])), .orgList)
        XCTAssertEqual(next(RateLimitBudgets()), .orgList)
    }

    func testABudgetPauseStillHonorsTheStalenessInterval() {
        // Healthy budgets don't make a fresh unit due.
        let recent = [RefreshPlanner.Unit.orgList: now, .currentItems: now]
        XCTAssertNil(RefreshPlanner.next(now: now, interval: interval, lastRefreshed: recent, applicable: both,
                                         budgets: budgets([(.graphql, 4_000, 600)])))
    }
}
