import Application
import Domain
import Foundation

/// The Owners "Mine" reads on the live client: one GraphQL request per search page, and by-id
/// re-reads in chunks of `GitHubMineQueries.maxIDsPerRequest`. Kept apart from
/// `GitHubAPIClient.swift` so that file stays within its length budget; reuses the client's
/// authorized `graphQL` transport (which also sends the `sub_issues` feature header).
extension GitHubAPIClient: GitHubMineSearch {
    public func search(_ search: MineSearch, after cursor: String?) async throws -> MineSearchPage {
        let payload: MineSearchResponse = try await graphQL(
            query: GitHubMineQueries.search,
            variables: ["q": .string(search.query), "first": .int(MineSearch.pageSize),
                        "after": cursor.map(GraphQLValue.string) ?? .null])
        let page = payload.search
        return MineSearchPage(items: page.nodes.compactMap { $0?.toDomain() },
                              hasNextPage: page.pageInfo.hasNextPage, endCursor: page.pageInfo.endCursor,
                              total: page.issueCount, rateLimit: payload.rateLimit?.toDomain(),
                              cost: payload.rateLimit?.cost, viewer: payload.viewer?.login)
    }

    public func items(ids: [String]) async throws -> [OwnerItem] {
        var items: [OwnerItem] = []
        for start in stride(from: 0, to: ids.count, by: GitHubMineQueries.maxIDsPerRequest) {
            let chunk = Array(ids[start..<min(start + GitHubMineQueries.maxIDsPerRequest, ids.count)])
            let payload: MineNodesResponse = try await graphQL(query: GitHubMineQueries.nodes,
                                                               variables: ["ids": .stringArray(chunk)])
            items += payload.nodes.compactMap { $0?.toDomain() }
        }
        return items
    }
}
