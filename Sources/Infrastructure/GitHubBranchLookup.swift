import Application
import Domain
import Foundation

/// The branch-link lookup on the live client: one GraphQL request per (repo, branch). Kept apart
/// from `GitHubAPIClient.swift` so that file stays within its length budget; reuses the client's
/// authorized `graphQL` transport, which already returns a partially-null `data` (a missing number)
/// instead of throwing on its `errors` entry.
extension GitHubAPIClient: GitHubBranchLookup {
    public func lookUpBranch(owner: String, repo: String, branch: String,
                             numbers: [Int]) async throws -> BranchLookup {
        var variables: [String: GraphQLValue] = ["owner": .string(owner), "repo": .string(repo),
                                                 "branch": .string(branch)]
        for (index, number) in numbers.enumerated() { variables["n\(index)"] = .int(number) }
        let payload: BranchLookupResponse = try await graphQL(
            query: GitHubGraphQLQueries.branchLookup(numberCount: numbers.count), variables: variables)
        guard let repository = payload.repository else { throw GitHubAPIError.notFound }

        var isOpenByNumber: [Int: Bool] = [:]
        for (index, number) in numbers.enumerated() {
            if let state = repository.stateByAlias["i\(index)"] { isOpenByNumber[number] = state == "OPEN" }
        }
        return BranchLookup(repo: repository.nameWithOwner,
                            defaultBranch: repository.defaultBranchName,
                            headPullRequests: repository.headPullRequests,
                            isOpenByNumber: isOpenByNumber)
    }
}

/// `{ repository { … } }` — null when the repo doesn't exist or the token can't see it.
private struct BranchLookupResponse: Decodable {
    let repository: BranchLookupRepository?
}

/// `nameWithOwner defaultBranchRef pullRequests i0 i1 …`. The `i{k}` aliases are dynamic keys, so the
/// repository decodes by key name; a null alias is a missing number and is left out of `stateByAlias`.
private struct BranchLookupRepository: Decodable {
    let nameWithOwner: String
    let defaultBranchName: String?
    let headPullRequests: [BranchHeadPullRequest]
    let stateByAlias: [String: String]

    private struct NamedRef: Decodable { let name: String }
    private struct PullRequestNode: Decodable { let number: Int; let isCrossRepository: Bool }
    private struct PullRequests: Decodable { let nodes: [PullRequestNode?] }
    private struct ItemState: Decodable { let state: String }

    private struct Key: CodingKey {
        let stringValue: String
        init(_ name: String) { stringValue = name }
        init?(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { return nil }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        nameWithOwner = try container.decode(String.self, forKey: Key("nameWithOwner"))
        defaultBranchName = try container.decodeIfPresent(NamedRef.self, forKey: Key("defaultBranchRef"))?.name
        headPullRequests = try container.decode(PullRequests.self, forKey: Key("pullRequests")).nodes
            .compactMap { $0 }
            .map { BranchHeadPullRequest(number: $0.number, isCrossRepository: $0.isCrossRepository) }
        var states: [String: String] = [:]
        for key in container.allKeys where Self.isNumberAlias(key.stringValue) {
            if let item = try container.decodeIfPresent(ItemState.self, forKey: key) {
                states[key.stringValue] = item.state
            }
        }
        stateByAlias = states
    }

    private static func isNumberAlias(_ key: String) -> Bool {
        key.hasPrefix("i") && Int(key.dropFirst()) != nil
    }
}
