import Foundation

/// GraphQL for the Owners "Mine" searches and the by-id re-read. Both select the same Issue / PR
/// fragments, so a re-read item decodes exactly like a searched one.
///
/// Cost, measured live (2026-12-11): 4 points per 50-item search page, 1 point for a `nodes(ids:)`
/// read. Each connection on an item costs about a point per page whatever its `first`/`last`, so
/// add one only when a rule reads it (that is why there is no `assignees`).
enum GitHubMineQueries {
    /// `nodes(ids:)` takes at most 100 ids per request.
    static let maxIDsPerRequest = 100

    /// One page of a search, with the signed-in login. Variables: `q` (the `MineSearch.query`), `first`,
    /// `after` (cursor or null).
    static let search = """
        query($q: String!, $first: Int!, $after: String) {
          rateLimit { cost limit remaining resetAt }
          viewer { login }
          search(query: $q, type: ISSUE, first: $first, after: $after) {
            issueCount
            pageInfo { hasNextPage endCursor }
            nodes { __typename ...MineIssue ...MinePull }
          }
        }
        """ + fragments

    /// Items by node id. Variable: `ids`. Ids that resolve to nothing come back null; ids of another
    /// type come back with only `__typename`.
    static let nodes = """
        query($ids: [ID!]!) {
          rateLimit { cost limit remaining resetAt }
          nodes(ids: $ids) { __typename ...MineIssue ...MinePull }
        }
        """ + fragments

    /// The fields `MineNode` decodes. `blockedBy`/`blocking`/`parent`/`subIssuesSummary` need the
    /// `sub_issues` GraphQL feature header, which the client's transport always sends. The
    /// `blockedBy`/`blocking` lists are capped and include closed items; `issueDependenciesSummary`
    /// counts the OPEN ones (a plain object, so it adds no cost), which is what still says "blocked"
    /// when the open blockers didn't fit in the list.
    private static let fragments = """

        fragment MineIssueRef on Issue { id number title state repository { nameWithOwner } }
        fragment MinePullRef on PullRequest { id number title state repository { nameWithOwner } }
        fragment MineIssue on Issue {
          id number title url state createdAt updatedAt
          repository { nameWithOwner }
          author { __typename login }
          comments(last: 10) { nodes { createdAt author { __typename login } } }
          parent { ...MineIssueRef }
          subIssuesSummary { total completed }
          issueDependenciesSummary { blockedBy blocking }
          blockedBy(first: 20) { nodes { ...MineIssueRef } }
          blocking(first: 20) { nodes { ...MineIssueRef } }
          closedByPullRequestsReferences(first: 5) { nodes { ...MinePullRef } }
        }
        fragment MinePull on PullRequest {
          id number title url state createdAt updatedAt isDraft reviewDecision
          repository { nameWithOwner }
          author { __typename login }
          comments(last: 10) { nodes { createdAt author { __typename login } } }
          reviewRequests(first: 10) {
            nodes { requestedReviewer { __typename ... on User { login } ... on Team { slug } } }
          }
          commits(last: 1) { nodes { commit { committedDate statusCheckRollup { state } } } }
          closingIssuesReferences(first: 5) { nodes { ...MineIssueRef } }
        }
        """
}
