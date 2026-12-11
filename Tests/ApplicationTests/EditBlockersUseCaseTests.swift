import XCTest
import Domain
@testable import Application

/// Contract tests for `EditBlockersUseCase`: an edit is checked again against the loaded items (a
/// refused one never reaches GitHub), sent, and both issues are re-read into the Owners list. A
/// GitHub failure leaves the list alone and says why, so the panel can roll back.
final class EditBlockersUseCaseTests: XCTestCase {

    // MARK: Fakes

    private enum Call: Equatable {
        case add(issue: String, blocking: String)
        case remove(issue: String, blocking: String)
    }

    private struct NotGitHub: Error {}

    private actor FakeEditing: GitHubBlockerEditing {
        private(set) var calls: [Call] = []
        private var failure: Error?
        private var held = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func fail(_ error: Error) { failure = error }
        func hold() { held = true }
        func release() {
            held = false
            waiting.forEach { $0.resume() }
            waiting = []
        }

        func addBlockedBy(issueID: String, blockingIssueID: String) async throws {
            calls.append(.add(issue: issueID, blocking: blockingIssueID))
            if held { await withCheckedContinuation { waiting.append($0) } }
            if let failure { throw failure }
        }

        func removeBlockedBy(issueID: String, blockingIssueID: String) async throws {
            calls.append(.remove(issue: issueID, blocking: blockingIssueID))
            if let failure { throw failure }
        }
    }

    /// Loads `loaded` as the authored-issues search; answers `items(ids:)` with `reread`.
    private actor FakeSearch: GitHubMineSearch {
        private let loaded: [OwnerItem]
        private var reread: Result<[OwnerItem], Error>
        private(set) var idRequests: [[String]] = []

        init(loaded: [OwnerItem], reread: [OwnerItem] = []) {
            self.loaded = loaded
            self.reread = .success(reread)
        }

        func failReread() { reread = .failure(GitHubAPIError.transport("offline")) }

        func search(_ search: MineSearch, after cursor: String?) async throws -> MineSearchPage {
            let items = search == .authoredIssues ? loaded : []
            return MineSearchPage(items: items, hasNextPage: false, endCursor: nil, total: items.count,
                                  rateLimit: nil, cost: nil)
        }

        func items(ids: [String]) async throws -> [OwnerItem] {
            idRequests.append(ids)
            return try reread.get()
        }
    }

    private static func ref(_ key: String) -> OwnerItemRef {
        let hash = key.lastIndex(of: "#")!
        return OwnerItemRef(nodeID: "node-\(key)", repo: String(key[..<hash]),
                            number: Int(key[key.index(after: hash)...])!, title: key, isOpen: true)
    }

    private static func issue(_ key: String, blockedBy: [String] = [], blocking: [String] = [],
                              title: String? = nil, openBlockedByCount: Int? = nil,
                              openBlockingCount: Int? = nil) -> OwnerItem {
        let base = ref(key)
        return OwnerItem(nodeID: base.nodeID, repo: base.repo, number: base.number, kind: .issue,
                         title: title ?? key,
                         url: URL(string: "https://github.com/\(base.repo)/issues/\(base.number)")!,
                         createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0),
                         blockedBy: blockedBy.map(ref), blocking: blocking.map(ref),
                         openBlockedByCount: openBlockedByCount, openBlockingCount: openBlockingCount)
    }

    private let target = issue("acme/api#468")
    private let candidate = issue("acme/api#480")

    private struct Harness {
        let useCase: EditBlockersUseCase
        let editing: FakeEditing
        let search: FakeSearch
        let owners: LoadOwnersUseCase
    }

    private func setUp(loaded: [OwnerItem], reread: [OwnerItem] = []) async -> Harness {
        let editing = FakeEditing()
        let search = FakeSearch(loaded: loaded, reread: reread)
        let owners = LoadOwnersUseCase(search: search)
        _ = await owners.load()
        return Harness(useCase: EditBlockersUseCase(editing: editing, search: search, owners: owners),
                       editing: editing, search: search, owners: owners)
    }

    private func addEdit(_ blocker: String, to target: String, in items: [OwnerItem]) throws -> BlockerEdit {
        try BlockerEditPolicy.add(blocker: blocker, to: target, in: items).get()
    }

    // MARK: Success

    func testAddingSendsTheEditAndStoresBothReReadIssues() async throws {
        let reread = [Self.issue("acme/api#468", blockedBy: ["acme/api#480"]),
                      Self.issue("acme/api#480", blocking: ["acme/api#468"])]
        let harness = await setUp(loaded: [target, candidate], reread: reread)
        let (useCase, editing, search, owners) = (harness.useCase, harness.editing, harness.search, harness.owners)
        let edit = try addEdit("acme/api#480", to: "acme/api#468", in: [target, candidate])

        let result = await useCase.apply(edit)

        XCTAssertEqual(try result.get().map(\.key), ["acme/api#468", "acme/api#480"])
        let calls = await editing.calls
        XCTAssertEqual(calls, [.add(issue: "node-acme/api#468", blocking: "node-acme/api#480")])
        let idRequests = await search.idRequests
        XCTAssertEqual(idRequests, [["node-acme/api#468", "node-acme/api#480"]])
        let stored = await owners.current.items
        XCTAssertEqual(stored.first { $0.key == "acme/api#468" }?.blockedBy.map(\.key), ["acme/api#480"])
        XCTAssertEqual(stored.first { $0.key == "acme/api#468" }?.matches, [.authoredIssues])
    }

    func testRemovingSendsTheRemoveMutation() async throws {
        let blocked = Self.issue("acme/api#468", blockedBy: ["acme/api#77"])
        let harness = await setUp(loaded: [blocked], reread: [Self.issue("acme/api#468")])
        let (useCase, editing) = (harness.useCase, harness.editing)
        let edit = try BlockerEditPolicy.remove(blocker: "acme/api#77", from: "acme/api#468", in: [blocked]).get()

        let result = await useCase.apply(edit)

        XCTAssertNoThrow(try result.get())
        let calls = await editing.calls
        XCTAssertEqual(calls, [.remove(issue: "node-acme/api#468", blocking: "node-acme/api#77")])
    }

    func testAStaleReReadStillShowsTheEdit() async throws {
        // A replica that hasn't seen the write yet answers the old state.
        let (useCase, owners) = await { () async -> (EditBlockersUseCase, LoadOwnersUseCase) in
            let harness = await setUp(loaded: [target, candidate], reread: [target, candidate])
            return (harness.useCase, harness.owners)
        }()
        let edit = try addEdit("acme/api#480", to: "acme/api#468", in: [target, candidate])

        let result = await useCase.apply(edit)

        XCTAssertEqual(try result.get().first { $0.key == "acme/api#468" }?.blockedBy.map(\.key), ["acme/api#480"])
        let stored = await owners.current.items
        XCTAssertEqual(stored.first { $0.key == "acme/api#468" }?.blockedBy.map(\.key), ["acme/api#480"])
        XCTAssertEqual(stored.first { $0.key == "acme/api#480" }?.blocking.map(\.key), ["acme/api#468"])
    }

    func testARemovedBlockerStaysGoneWhileGitHubsCountsCatchUp() async throws {
        // GitHub answers the links at once and its open counts a second or two later.
        let loaded = [Self.issue("acme/api#468", blockedBy: ["acme/api#480"], openBlockedByCount: 1),
                      Self.issue("acme/api#480", blocking: ["acme/api#468"], openBlockingCount: 1)]
        let lagging = [Self.issue("acme/api#468", openBlockedByCount: 1),
                       Self.issue("acme/api#480", openBlockingCount: 1)]
        let harness = await setUp(loaded: loaded, reread: lagging)
        let edit = try BlockerEditPolicy.remove(blocker: "acme/api#480", from: "acme/api#468", in: loaded).get()

        _ = await harness.useCase.apply(edit)

        let stored = await harness.owners.current.items
        XCTAssertEqual(stored.first { $0.key == "acme/api#468" }?.openBlockedByCount, 0)
        XCTAssertEqual(stored.first { $0.key == "acme/api#480" }?.openBlockingCount, 0)
    }

    func testTwoEditsSharingABlockerBothStay() async throws {
        // Each re-read is from before the other edit landed, so each knows only its own edge.
        let other = Self.issue("acme/api#469")
        let loaded = [target, other, candidate]
        let harness = await setUp(loaded: loaded, reread: loaded)
        let first = try addEdit("acme/api#480", to: "acme/api#468", in: loaded)
        let second = try addEdit("acme/api#480", to: "acme/api#469", in: loaded)

        _ = await harness.useCase.apply(first)
        _ = await harness.useCase.apply(second)

        let stored = await harness.owners.current.items
        let blocking = stored.first { $0.key == "acme/api#480" }?.blocking.map(\.key) ?? []
        XCTAssertEqual(Set(blocking), ["acme/api#468", "acme/api#469"])
    }

    func testAFailedReReadFallsBackToTheOptimisticPatch() async throws {
        let harness = await setUp(loaded: [target, candidate])
        let (useCase, search, owners) = (harness.useCase, harness.search, harness.owners)
        await search.failReread()
        let edit = try addEdit("acme/api#480", to: "acme/api#468", in: [target, candidate])

        let result = await useCase.apply(edit)

        XCTAssertEqual(try result.get().first { $0.key == "acme/api#480" }?.blocking.map(\.key), ["acme/api#468"])
        let stored = await owners.current.items
        XCTAssertEqual(stored.first { $0.key == "acme/api#468" }?.blockedBy.map(\.key), ["acme/api#480"],
                       "the write went through, so the list shows it until the next refresh")
    }

    // MARK: Refused before GitHub

    func testALoopNeverReachesGitHub() async {
        let waiting = Self.issue("acme/api#480", blockedBy: ["acme/api#468"])
        let harness = await setUp(loaded: [target, waiting])
        let (useCase, editing, search) = (harness.useCase, harness.editing, harness.search)
        let edit = BlockerEdit(action: .add, target: target.ref, blocker: waiting.ref)

        let result = await useCase.apply(edit)

        XCTAssertEqual(result, .failure(.refused(.wouldLoop(chain: ["acme/api#480", "acme/api#468"]))))
        let calls = await editing.calls
        let idRequests = await search.idRequests
        XCTAssertEqual(calls, [])
        XCTAssertEqual(idRequests, [])
    }

    func testAnEditTheLoadedItemsNoLongerAllowIsRefused() async {
        let harness = await setUp(loaded: [target])
        let (useCase, editing) = (harness.useCase, harness.editing)
        let edit = BlockerEdit(action: .remove, target: target.ref, blocker: Self.ref("acme/api#77"))

        let result = await useCase.apply(edit)

        XCTAssertEqual(result, .failure(.refused(.doesNotBlock(blockerKey: "acme/api#77", targetKey: "acme/api#468"))))
        let calls = await editing.calls
        XCTAssertEqual(calls, [])
    }

    // MARK: GitHub failures

    func testGitHubRefusingTheEditLeavesTheListAloneAndSaysWhy() async throws {
        let harness = await setUp(loaded: [target, candidate])
        let (useCase, editing, search, owners) = (harness.useCase, harness.editing, harness.search, harness.owners)
        await editing.fail(GitHubAPIError.graphQL("Resource not accessible by integration"))
        let before = await owners.current
        let edit = try addEdit("acme/api#480", to: "acme/api#468", in: [target, candidate])

        let result = await useCase.apply(edit)

        XCTAssertEqual(result, .failure(.failed(.graphQL("Resource not accessible by integration"))))
        let after = await owners.current
        let idRequests = await search.idRequests
        XCTAssertEqual(after, before)
        XCTAssertEqual(idRequests, [])
    }

    func testOtherErrorsReadAsTransportFailures() async throws {
        let harness = await setUp(loaded: [target, candidate])
        let (useCase, editing) = (harness.useCase, harness.editing)
        await editing.fail(NotGitHub())
        let edit = try addEdit("acme/api#480", to: "acme/api#468", in: [target, candidate])

        let result = await useCase.apply(edit)

        guard case .failure(.failed(.transport)) = result else { return XCTFail("got \(result)") }
    }

    func testSignOutDuringTheWriteKeepsTheResultOutOfTheNewList() async throws {
        let reread = [Self.issue("acme/api#468", blockedBy: ["acme/api#480"])]
        let harness = await setUp(loaded: [target, candidate], reread: reread)
        let (useCase, editing, owners) = (harness.useCase, harness.editing, harness.owners)
        await editing.hold()
        let edit = try addEdit("acme/api#480", to: "acme/api#468", in: [target, candidate])

        async let applying = useCase.apply(edit)
        while await editing.calls.isEmpty { await Task.yield() }
        await owners.reset()
        _ = await owners.load()
        await editing.release()
        _ = await applying

        let stored = await owners.current.items
        XCTAssertEqual(stored.first { $0.key == "acme/api#468" }?.blockedBy, [],
                       "the next account's list must not take a write read with the old one")
    }
}
