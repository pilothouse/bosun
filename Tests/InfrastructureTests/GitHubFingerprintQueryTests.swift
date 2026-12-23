import XCTest
import Domain
@testable import Infrastructure

/// Drives the pure builder behind the refresh's fingerprint pass:
/// `GitHubGraphQLQueries.fingerprintBatch(repoCount:kind:)` aliases N repos of any owners into one
/// GraphQL document. These describe the document's shape — one `r{i}` alias per repo, per-repo
/// `$o{i}/$n{i}/$c{i}` variables (owner, name, cursor), a shared `$states`, and only the fingerprint
/// fields, never a body.
final class GitHubFingerprintQueryTests: XCTestCase {

    func testIssuesQueryAliasesEachRepoWithPerRepoVariables() {
        let query = GitHubGraphQLQueries.fingerprintBatch(repoCount: 2, kind: .issue)

        // One typed states variable, plus an owner/name/cursor variable triple per repo.
        XCTAssertTrue(query.contains("$states: [IssueState!]"), "issues filter is typed IssueState")
        for index in 0..<2 {
            XCTAssertTrue(query.contains("$o\(index): String!"))
            XCTAssertTrue(query.contains("$n\(index): String!"))
            XCTAssertTrue(query.contains("$c\(index): String"), "a nullable cursor: null = first page")
        }

        // One aliased repository selection per repo, wired to that repo's variables.
        XCTAssertTrue(query.contains("r0: repository(owner: $o0, name: $n0)"))
        XCTAssertTrue(query.contains("r1: repository(owner: $o1, name: $n1)"))
        XCTAssertTrue(query.contains("after: $c1"), "each repo pages from its own cursor")

        XCTAssertTrue(query.contains("issues(first: 100"))
        XCTAssertTrue(query.contains("states: $states"))
        XCTAssertTrue(query.contains("pageInfo { hasNextPage endCursor }"))
        XCTAssertFalse(query.contains("pullRequests("), "an issues batch must not query PRs")
    }

    func testIssueFingerprintsCarryWhatUpdatedAtMisses() {
        let query = GitHubGraphQLQueries.fingerprintBatch(repoCount: 1, kind: .issue)
        XCTAssertTrue(query.contains("id updatedAt"))
        XCTAssertTrue(query.contains("parent { number }"), "adding a parent doesn't move updatedAt")
        XCTAssertTrue(query.contains("issueDependenciesSummary { totalBlockedBy }"),
                      "adding a blocker doesn't move updatedAt")
        XCTAssertFalse(query.contains("blockedBy("), "a blocker connection would cost a point per repo")
        XCTAssertFalse(query.contains("body"), "fingerprints never carry a body")
    }

    func testPullRequestsQuerySelectsOnlyIdAndUpdatedAt() {
        let query = GitHubGraphQLQueries.fingerprintBatch(repoCount: 1, kind: .pullRequest)

        XCTAssertTrue(query.contains("$states: [PullRequestState!]"), "PR filter is typed PullRequestState")
        XCTAssertTrue(query.contains("pullRequests(first: 100"))
        XCTAssertTrue(query.contains("nodes { id updatedAt }"))
        XCTAssertFalse(query.contains("issueDependenciesSummary"), "PullRequest has no blockers")
    }

    func testRepoCountControlsAliasCount() {
        let query = GitHubGraphQLQueries.fingerprintBatch(repoCount: 3, kind: .issue)
        XCTAssertTrue(query.contains("r2: repository(owner: $o2, name: $n2)"))
        XCTAssertFalse(query.contains("r3:"), "exactly repoCount aliases, no more")
    }

    func testListsAndByIDQueriesCarryTheFingerprintFields() {
        // Items the full lists or the by-id pass return must compare against fingerprints, or every
        // refresh would fetch them again.
        for query in [GitHubGraphQLQueries.issues, GitHubGraphQLQueries.pullRequests, GitHubGraphQLQueries.itemsByID] {
            XCTAssertTrue(query.contains("updatedAt"))
        }
        XCTAssertTrue(GitHubGraphQLQueries.issues.contains("issueDependenciesSummary { totalBlockedBy }"))
        XCTAssertTrue(GitHubGraphQLQueries.itemsByID.contains("issueDependenciesSummary { totalBlockedBy }"))
        XCTAssertTrue(GitHubGraphQLQueries.itemsByID.contains("repository { nameWithOwner }"),
                      "by-id nodes come from many repos")
    }
}
