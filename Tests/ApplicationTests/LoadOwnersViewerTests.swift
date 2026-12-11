import XCTest
import Domain
@testable import Application

/// Contract tests for `OwnersSnapshot.viewer`: the signed-in login read with the Owners search, so
/// the sidebar can tell your items from others' without waiting for the classic profile load.
final class LoadOwnersViewerTests: XCTestCase {

    func testTheSearchesTellWhoIsSignedIn() async {
        let search = FakeMineSearch([.authoredIssues: [OwnersStubs.page(["a/b#1"], viewer: "deckhand")]])
        let snapshot = await makeLoader(search).load()
        XCTAssertEqual(snapshot.viewer, "deckhand")
    }

    func testAnyPageThatNamesTheViewerIsEnough() async {
        let search = FakeMineSearch([.reviewRequests: [OwnersStubs.page([], viewer: "deckhand")]])
        let snapshot = await makeLoader(search).load()
        XCTAssertEqual(snapshot.viewer, "deckhand")
    }

    func testAFailedRefreshKeepsTheViewer() async {
        let search = FakeMineSearch([.authoredIssues: [OwnersStubs.page(["a/b#1"], viewer: "deckhand")]])
        let useCase = makeLoader(search)
        _ = await useCase.load()
        await search.fail(GitHubAPIError.transport("offline"))
        let failed = await useCase.load(force: true)
        XCTAssertEqual(failed.viewer, "deckhand")
    }

    func testSignOutForgetsTheViewer() async {
        let search = FakeMineSearch([.authoredIssues: [OwnersStubs.page(["a/b#1"], viewer: "deckhand")]])
        let useCase = makeLoader(search)
        _ = await useCase.load()
        await useCase.reset()
        let current = await useCase.current
        XCTAssertNil(current.viewer)
    }

    func testARecordedEditKeepsTheViewer() async {
        let search = FakeMineSearch([.authoredIssues: [OwnersStubs.page(["a/b#1", "a/b#2"], viewer: "deckhand")]])
        let useCase = makeLoader(search)
        _ = await useCase.load()
        let generation = await useCase.generation
        let edit = BlockerEdit(action: .add, target: OwnersStubs.item("a/b#1").ref,
                               blocker: OwnersStubs.item("a/b#2").ref)
        await useCase.record(edit, reread: [], generation: generation)
        let current = await useCase.current
        XCTAssertEqual(current.viewer, "deckhand")
    }
}
