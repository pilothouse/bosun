import Foundation
import Domain
@testable import Application

// Test doubles for the Owners loader tests (`LoadOwnersUseCaseTests`, `LoadOwnersRecordTests`).

enum OwnersStubs {
    /// An open issue `owner/repo#n` with node id `node-<key>`.
    static func item(_ key: String, title: String? = nil) -> OwnerItem {
        let hash = key.lastIndex(of: "#")!
        let repo = String(key[..<hash])
        let number = Int(key[key.index(after: hash)...])!
        return OwnerItem(nodeID: "node-\(key)", repo: repo, number: number, kind: .issue, title: title ?? key,
                         url: URL(string: "https://github.com/\(repo)/issues/\(number)")!,
                         createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0))
    }

    /// One search page; `next` is its end cursor ("c2", "c3", …) when there is more.
    static func page(_ keys: [String], next: String? = nil, total: Int? = nil,
                     rateLimit: RateLimit? = nil, cost: Int? = 4, viewer: String? = nil) -> MineSearchPage {
        MineSearchPage(items: keys.map { item($0) }, hasNextPage: next != nil, endCursor: next,
                       total: total ?? keys.count, rateLimit: rateLimit, cost: cost, viewer: viewer)
    }
}

struct SearchCall: Equatable {
    let search: MineSearch
    let cursor: String?
}

struct SearchFailed: Error {}

/// Answers each search from `pages[search]`: the first page for a nil cursor, page k for cursor
/// "c{k}". A search without pages answers one empty page.
actor FakeMineSearch: GitHubMineSearch {
    private(set) var calls: [SearchCall] = []
    private var pages: [MineSearch: [MineSearchPage]]
    private var failure: Error?
    private var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(_ pages: [MineSearch: [MineSearchPage]] = [:]) { self.pages = pages }
    func answer(_ pages: [MineSearch: [MineSearchPage]]) { self.pages = pages; failure = nil }
    func fail(_ error: Error) { failure = error }
    func hold() { held = true }
    func release() {
        held = false
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func search(_ search: MineSearch, after cursor: String?) async throws -> MineSearchPage {
        calls.append(SearchCall(search: search, cursor: cursor))
        if held { await withCheckedContinuation { waiting.append($0) } }
        if let failure { throw failure }
        let list = pages[search] ?? [OwnersStubs.page([])]
        let index = cursor.flatMap { Int($0.dropFirst()) }.map { $0 - 1 } ?? 0
        return list[min(index, list.count - 1)]
    }

    func items(ids: [String]) async throws -> [OwnerItem] { [] }
}

final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000_000)
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current += seconds; lock.unlock() }
}

func makeLoader(_ search: FakeMineSearch, clock: ManualClock = ManualClock()) -> LoadOwnersUseCase {
    LoadOwnersUseCase(search: search, now: { clock.now() })
}
