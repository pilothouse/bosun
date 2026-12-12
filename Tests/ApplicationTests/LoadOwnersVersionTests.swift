import XCTest
import Domain
@testable import Application

/// Contract tests for `OwnersSnapshot.version`: every change to the stored list (a load, a failed
/// load, a recorded edit, a reset) gets a higher version, so a caller holding several snapshots
/// (a refresh that returns late, an edit that landed meanwhile) keeps the newest.
final class LoadOwnersVersionTests: XCTestCase {

    private func blocks(_ blocker: String, _ target: String) -> BlockerEdit {
        BlockerEdit(action: .add, target: OwnersStubs.item(target).ref, blocker: OwnersStubs.item(blocker).ref)
    }

    func testTheEmptyListIsVersionZero() {
        XCTAssertEqual(OwnersSnapshot.empty.version, 0)
    }

    func testEveryLoadThatChangesTheListIsNewer() async {
        let search = FakeMineSearch([.authoredIssues: [OwnersStubs.page(["a/b#1"])]])
        let useCase = makeLoader(search)

        let first = await useCase.load()
        let second = await useCase.load(force: true)
        await search.fail(GitHubAPIError.transport("offline"))
        let failed = await useCase.load(force: true)

        XCTAssertGreaterThan(first.version, OwnersSnapshot.empty.version)
        XCTAssertGreaterThan(second.version, first.version)
        XCTAssertGreaterThan(failed.version, second.version)
    }

    func testALoadWithNothingDueKeepsTheVersion() async {
        let useCase = makeLoader(FakeMineSearch([.authoredIssues: [OwnersStubs.page(["a/b#1"])]]))
        let fetched = await useCase.load()
        let notDue = await useCase.load()
        XCTAssertEqual(notDue.version, fetched.version)
    }

    func testARecordedEditAfterALoadIsNewer() async {
        let useCase = makeLoader(FakeMineSearch([.authoredIssues: [OwnersStubs.page(["a/b#1", "a/b#2"])]]))
        let loaded = await useCase.load()
        let generation = await useCase.generation

        await useCase.record(blocks("a/b#2", "a/b#1"), reread: [], generation: generation)

        let afterEdit = await useCase.current.version
        XCTAssertGreaterThan(afterEdit, loaded.version)
    }

    func testAnIgnoredRecordKeepsTheVersion() async {
        let useCase = makeLoader(FakeMineSearch([.authoredIssues: [OwnersStubs.page(["a/b#1", "a/b#2"])]]))
        _ = await useCase.load()
        let stale = await useCase.generation
        await useCase.reset()
        let afterReset = await useCase.current.version

        await useCase.record(blocks("a/b#2", "a/b#1"), reread: [], generation: stale)

        let afterRecord = await useCase.current.version
        XCTAssertEqual(afterRecord, afterReset)
    }

    func testResetAndTheNextLoadKeepGoingUp() async {
        let useCase = makeLoader(FakeMineSearch([.authoredIssues: [OwnersStubs.page(["a/b#1"])]]))
        let before = await useCase.load()
        await useCase.reset()
        let reset = await useCase.current
        let next = await useCase.load()

        XCTAssertGreaterThan(reset.version, before.version, "a sign-out is a change too, not a step back")
        XCTAssertEqual(reset.items, [])
        XCTAssertGreaterThan(next.version, reset.version)
    }
}
