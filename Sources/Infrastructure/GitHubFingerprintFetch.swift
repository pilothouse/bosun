import Application
import Domain
import Foundation

/// The refresh's two GraphQL passes on the live client: `itemFingerprints` lists many repos' items
/// as id + `updatedAt` in aliased requests, and `itemsByID` fetches the new or changed ones in full.
/// Kept apart from `GitHubAPIClient.swift` so that file stays within its length budget; reuses the
/// client's authorized `graphQL` transport (which also sends the `sub_issues` feature header and
/// records every response's rate-limit snapshot).
extension GitHubAPIClient {
    /// Repos per aliased fingerprint request, from any owners. Fifteen pages of 100 fingerprints cost
    /// one GraphQL point, so the size bounds how long one request runs, not what it costs.
    static let fingerprintChunkSize = 15
    /// Requests one call keeps in flight. The PR and issue refreshes run side by side, so a refresh
    /// has at most twice this many open.
    static let maxConcurrentRequests = 3

    public func itemFingerprints(repos: [(owner: String, name: String)], kind: GitHubItemKind,
                                 states: Set<GitHubItemState>) async throws -> [GitHubRepoFingerprints] {
        guard !repos.isEmpty else { return [] }
        let requested = GitHubItemStates.requested(for: kind, selected: states)
        let tokens = requested.map(GitHubItemStates.graphQLToken).sorted()  // stable variable content
        let bounded = GitHubItemStates.bounded(requested)
        var listings = repos.map { FingerprintListing(owner: $0.owner, name: $0.name) }

        // Every repo's first page goes out in round one; a repo whose list continues goes into the
        // next round's requests with its cursor, so overflow pages batch together too.
        var paging = Array(listings.indices)
        while !paging.isEmpty {
            let requests = paging.chunked(into: Self.fingerprintChunkSize).map { indices in
                indices.map { FingerprintRequest(index: $0, listing: listings[$0]) }
            }
            let pages = try await concurrentMap(requests, limit: Self.maxConcurrentRequests) { request in
                try await self.fingerprintPage(request, kind: kind, states: tokens)
            }
            var next: [Int] = []
            for (index, connection) in pages.flatMap({ $0 }) {
                guard let connection else {
                    // Inaccessible now (null alias). Leave the repo out rather than report a partial
                    // list, which would read as items having vanished.
                    listings[index].failed = true
                    continue
                }
                listings[index].fingerprints += connection.nodes.map { $0.toDomain() }
                let step = GitHubItemStates.continuation(fetched: listings[index].fingerprints.count,
                                                         nextCursor: connection.pageInfo.next, bounded: bounded)
                listings[index].reachedHistoryCap = step.reachedHistoryCap
                listings[index].cursor = step.cursor
                if step.cursor != nil { next.append(index) }
            }
            paging = next.sorted()
        }
        return listings.filter { !$0.failed }.map {
            GitHubRepoFingerprints(repositoryNameWithOwner: "\($0.owner)/\($0.name)",
                                   fingerprints: $0.fingerprints, reachedHistoryCap: $0.reachedHistoryCap)
        }
    }

    public func itemsByID(_ requests: [(id: String, repository: String)]) async throws -> [GitHubItem] {
        guard !requests.isEmpty else { return [] }
        let repoByID = Dictionary(requests.map { ($0.id, $0.repository) }, uniquingKeysWith: { first, _ in first })
        let chunks = requests.map(\.id).chunked(into: GitHubMineQueries.maxIDsPerRequest)
        let pages = try await concurrentMap(chunks, limit: Self.maxConcurrentRequests) { chunk in
            let payload: ItemNodesResponse = try await self.graphQL(
                query: GitHubGraphQLQueries.itemsByID, variables: ["ids": .stringArray(chunk)])
            return payload.nodes.compactMap { node in
                node.flatMap { node in repoByID[node.id].map { node.toDomainByID(repository: $0) } }
            }
        }
        return pages.flatMap { $0 }
    }

    /// One aliased fingerprint request: alias `r{k}` is the k-th repo of `request`. Returns each repo's
    /// connection by its listing index, nil for a repo that came back null (inaccessible).
    private func fingerprintPage(_ request: [FingerprintRequest], kind: GitHubItemKind,
                                 states: [String]) async throws -> [(Int, FingerprintConnection?)] {
        var variables: [String: GraphQLValue] = ["states": .stringArray(states)]
        for (alias, repo) in request.enumerated() {
            variables["o\(alias)"] = .string(repo.owner)
            variables["n\(alias)"] = .string(repo.name)
            variables["c\(alias)"] = repo.cursor.map(GraphQLValue.string) ?? .null
        }
        let payload: FingerprintBatchResponse = try await graphQL(
            query: GitHubGraphQLQueries.fingerprintBatch(repoCount: request.count, kind: kind),
            variables: variables)
        return request.enumerated().map { alias, repo in (repo.index, payload.reposByAlias["r\(alias)"]?.connection) }
    }
}

/// One repo's fingerprint list while it pages in.
private struct FingerprintListing {
    let owner: String
    let name: String
    var fingerprints: [GitHubItemFingerprint] = []
    /// Where the repo's next page starts; nil before the first page and after the last.
    var cursor: String?
    var reachedHistoryCap = false
    /// A page came back null, so the list is left out (the caller keeps its cache).
    var failed = false
}

/// One repo's slot in an aliased request: which listing it fills, and the page to ask for.
private struct FingerprintRequest: Sendable {
    let index: Int
    let owner: String
    let name: String
    let cursor: String?

    init(index: Int, listing: FingerprintListing) {
        self.index = index
        self.owner = listing.owner
        self.name = listing.name
        self.cursor = listing.cursor
    }
}

/// A fingerprint node: the scalars `GitHubItemFingerprint` holds. `parent` and
/// `issueDependenciesSummary` are issue-only, so they decode as nil for pull requests.
private struct FingerprintNode: Decodable {
    let id: String
    let updatedAt: Date
    let parent: ItemNode.ParentRef?
    let issueDependenciesSummary: ItemNode.DependencySummary?

    func toDomain() -> GitHubItemFingerprint {
        GitHubItemFingerprint(id: id, updatedAt: updatedAt, parentNumber: parent?.number,
                              blockedByTotal: issueDependenciesSummary?.totalBlockedBy)
    }
}

private struct FingerprintConnection: Decodable {
    let pageInfo: PageInfo
    let nodes: [FingerprintNode]
}

/// The aliased fingerprint response: each dynamic key (`r0`, `r1`, …) is one repo's `repository`
/// selection, or `null` when that repo is inaccessible.
private struct FingerprintBatchResponse: Decodable {
    let reposByAlias: [String: RepoNode]

    struct RepoNode: Decodable {
        let issues: FingerprintConnection?
        let pullRequests: FingerprintConnection?
        /// The connection for whichever kind this batch queried (only one field is ever present).
        var connection: FingerprintConnection? { issues ?? pullRequests }
    }

    private struct AliasKey: CodingKey {
        let stringValue: String
        init?(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { return nil }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AliasKey.self)
        var result: [String: RepoNode] = [:]
        for key in container.allKeys {
            // A null alias decodes to nil — left out, so the lookup misses and the repo is dropped.
            if let node = try container.decodeIfPresent(RepoNode.self, forKey: key) {
                result[key.stringValue] = node
            }
        }
        reposByAlias = result
    }
}

/// The by-id response: one node per requested id, null when the id no longer resolves.
private struct ItemNodesResponse: Decodable {
    let nodes: [ItemNode?]
}

/// Run `body` over `inputs` with at most `limit` running at once; results keep the input order. The
/// first error cancels the rest and is rethrown (an auth or rate-limit failure affects every request).
private func concurrentMap<Input: Sendable, Output: Sendable>(
    _ inputs: [Input], limit: Int, _ body: @escaping @Sendable (Input) async throws -> Output
) async throws -> [Output] {
    try await withThrowingTaskGroup(of: (Int, Output).self) { group in
        var results = [Output?](repeating: nil, count: inputs.count)
        var nextIndex = 0
        func startNext() {
            guard nextIndex < inputs.count else { return }
            let index = nextIndex
            let input = inputs[index]
            group.addTask { (index, try await body(input)) }
            nextIndex += 1
        }
        for _ in 0..<max(1, limit) { startNext() }
        while let (index, output) = try await group.next() {
            results[index] = output
            startNext()
        }
        return results.compactMap { $0 }
    }
}

private extension Array {
    /// Split into consecutive slices of at most `size` — one request per slice.
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return isEmpty ? [] : [self] }
        return stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
