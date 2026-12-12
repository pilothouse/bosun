import XCTest
import Domain
@testable import Application

/// Contract tests for `LoadOwnersUseCase.record`: a written blocker edit swaps in its re-read items,
/// and every edit since the last full load is laid over the stored list, so concurrent edits and a
/// refresh read before them can't undo each other.
final class LoadOwnersRecordTests: XCTestCase {

    private func blocks(_ blocker: String, _ target: String) -> BlockerEdit {
        BlockerEdit(action: .add, target: OwnersStubs.item(target).ref, blocker: OwnersStubs.item(blocker).ref)
    }

    private func blockedBy(_ key: String, in useCase: LoadOwnersUseCase) async -> [String] {
        await useCase.current.items.first { $0.key == key }?.blockedBy.map(\.key) ?? []
    }

    func testRecordSwapsInTheReReadItemsWithTheEditAndKeepsWhichSearchesFoundThem() async {
        let search = FakeMineSearch([.assignedIssues: [OwnersStubs.page(["a/b#1", "a/b#2"])]])
        let useCase = makeLoader(search)
        _ = await useCase.load()
        let generation = await useCase.generation

        let reread = [OwnersStubs.item("a/b#1", title: "re-read"), OwnersStubs.item("x/y#9")]
        await useCase.record(blocks("a/b#2", "a/b#1"), reread: reread, generation: generation)

        let current = await useCase.current
        XCTAssertEqual(current.items.map(\.title), ["re-read", "a/b#2"])
        XCTAssertEqual(current.items[0].matches, [.assignedIssues])
        XCTAssertEqual(current.items[0].blockedBy.map(\.key), ["a/b#2"])
    }

    func testRecordFromBeforeASignOutIsIgnored() async {
        let search = FakeMineSearch([.authoredIssues: [OwnersStubs.page(["a/b#1", "a/b#2"])]])
        let useCase = makeLoader(search)
        _ = await useCase.load()
        let before = await useCase.generation
        await useCase.reset()
        _ = await useCase.load()

        await useCase.record(blocks("a/b#2", "a/b#1"), reread: [OwnersStubs.item("a/b#1", title: "old account")],
                             generation: before)

        let titles = await useCase.current.items.map(\.title)
        XCTAssertEqual(titles, ["a/b#1", "a/b#2"])
        let blockers = await blockedBy("a/b#1", in: useCase)
        XCTAssertEqual(blockers, [])
    }

    func testAnEditDuringARefreshOutlivesThatRefreshsOlderCopy() async {
        let search = FakeMineSearch([.authoredIssues: [OwnersStubs.page(["a/b#1", "a/b#2"])]])
        let useCase = makeLoader(search)
        _ = await useCase.load()
        let generation = await useCase.generation
        await search.hold()
        async let refreshing = useCase.load(force: true)
        while await search.calls.count <= MineSearch.allCases.count { await Task.yield() }

        await useCase.record(blocks("a/b#2", "a/b#1"), reread: [], generation: generation)
        await search.release()
        _ = await refreshing

        let blockers = await blockedBy("a/b#1", in: useCase)
        XCTAssertEqual(blockers, ["a/b#2"], "a refresh that started before the write must not undo it")
    }

    func testARefreshStartedAfterAnEditLetsGitHubsStateWin() async {
        let search = FakeMineSearch([.authoredIssues: [OwnersStubs.page(["a/b#1", "a/b#2", "a/b#3"])]])
        let useCase = makeLoader(search)
        _ = await useCase.load()
        let generation = await useCase.generation
        await useCase.record(blocks("a/b#2", "a/b#1"), reread: [], generation: generation)

        // GitHub no longer has the edge (someone removed it), and a later edit elsewhere is stored.
        _ = await useCase.load(force: true)
        await useCase.record(blocks("a/b#3", "a/b#2"), reread: [], generation: generation)

        let blockers = await blockedBy("a/b#1", in: useCase)
        XCTAssertEqual(blockers, [], "edits a full refresh has seen are not laid over again")
    }
}
