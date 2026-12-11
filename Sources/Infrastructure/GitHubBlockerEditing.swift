import Application
import Foundation

/// GitHub's issue-dependency writes on the live client: one GraphQL mutation per edit, by node id.
/// Input and payload shapes were checked by introspection (2026-12-11): `{ issueId, blockingIssueId,
/// clientMutationId }` in, `{ issue, blockingIssue, clientMutationId }` out. Kept apart from
/// `GitHubAPIClient.swift` for its length budget; reuses the client's authorized `graphQL` transport.
///
/// The payload field is decoded as non-optional on purpose: when GitHub refuses an edit it nulls the
/// field and explains in `errors`, the decode fails, and the transport rethrows GitHub's message as
/// `GitHubAPIError.graphQL`.
extension GitHubAPIClient: GitHubBlockerEditing {
    public func addBlockedBy(issueID: String, blockingIssueID: String) async throws {
        let _: AddBlockedByResponse = try await graphQL(
            query: GitHubBlockerMutations.addBlockedBy,
            variables: ["issueId": .string(issueID), "blockingIssueId": .string(blockingIssueID)])
    }

    public func removeBlockedBy(issueID: String, blockingIssueID: String) async throws {
        let _: RemoveBlockedByResponse = try await graphQL(
            query: GitHubBlockerMutations.removeBlockedBy,
            variables: ["issueId": .string(issueID), "blockingIssueId": .string(blockingIssueID)])
    }
}

enum GitHubBlockerMutations {
    static let addBlockedBy = """
        mutation($issueId: ID!, $blockingIssueId: ID!) {
          addBlockedBy(input: { issueId: $issueId, blockingIssueId: $blockingIssueId }) {
            issue { id }
            blockingIssue { id }
          }
        }
        """

    static let removeBlockedBy = """
        mutation($issueId: ID!, $blockingIssueId: ID!) {
          removeBlockedBy(input: { issueId: $issueId, blockingIssueId: $blockingIssueId }) {
            issue { id }
            blockingIssue { id }
          }
        }
        """
}

private struct BlockerEditPayload: Decodable {
    struct NodeID: Decodable { let id: String }
    let issue: NodeID
    let blockingIssue: NodeID
}

private struct AddBlockedByResponse: Decodable {
    let addBlockedBy: BlockerEditPayload
}

private struct RemoveBlockedByResponse: Decodable {
    let removeBlockedBy: BlockerEditPayload
}
