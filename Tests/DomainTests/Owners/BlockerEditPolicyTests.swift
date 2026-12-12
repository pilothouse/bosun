import XCTest
@testable import Domain

/// Contract tests for editing "blocked by": which items can be added as a blocker, which edits are
/// refused before any network call (with the sentence the panel shows), and the optimistic patch that
/// updates both sides of the dependency.
final class BlockerEditPolicyTests: XCTestCase {

    private let target = ownerItem("acme/api#468", blockedBy: [ref("acme/api#1")])
    private let candidate = ownerItem("acme/api#480")
    private let otherRepo = ownerItem("acme/web#91")
    private let existing = ownerItem("acme/api#1", blocking: [ref("acme/api#468")])
    private let pull = ownerItem("acme/api#482", kind: .pullRequest)
    private let epic = ownerItem("acme/api#305", subIssues: OwnerSubIssueSummary(completed: 0, total: 2))
    private let otherOwner = ownerItem("other/api#7")

    private var items: [OwnerItem] { [target, candidate, otherRepo, existing, pull, epic, otherOwner] }

    private func add(_ blocker: String, to target: String, in items: [OwnerItem]? = nil)
        -> Result<BlockerEdit, BlockerEditError> {
        BlockerEditPolicy.add(blocker: blocker, to: target, in: items ?? self.items)
    }

    private func error(_ result: Result<BlockerEdit, BlockerEditError>) -> BlockerEditError? {
        if case .failure(let error) = result { return error }
        return nil
    }

    // MARK: Candidates

    func testCandidatesAreOtherOpenIssuesOfTheSameOwnerNotYetBlockingIt() {
        XCTAssertEqual(BlockerEditPolicy.candidates(for: "acme/api#468", in: items), ["acme/api#480", "acme/web#91"])
    }

    func testPullRequestsAndEpicsGetNoCandidates() {
        XCTAssertEqual(BlockerEditPolicy.candidates(for: "acme/api#482", in: items), [])
        XCTAssertEqual(BlockerEditPolicy.candidates(for: "acme/api#305", in: items), [])
        XCTAssertEqual(BlockerEditPolicy.candidates(for: "acme/api#999", in: items), [])
    }

    // MARK: Adding

    func testAddingACandidateDescribesTheEdit() throws {
        let edit = try add("acme/api#480", to: "acme/api#468").get()
        XCTAssertEqual(edit, BlockerEdit(action: .add, target: target.ref, blocker: candidate.ref))
        XCTAssertEqual(edit.message(inRepo: "acme/api"), "#468 is now blocked by #480.")
    }

    func testAddingIsRefusedForWhatCandidatesLeaveOut() {
        XCTAssertEqual(error(add("acme/api#468", to: "acme/api#468")), .sameItem(key: "acme/api#468"))
        XCTAssertEqual(error(add("acme/api#1", to: "acme/api#468")),
                       .alreadyBlocks(blockerKey: "acme/api#1", targetKey: "acme/api#468"))
        XCTAssertEqual(error(add("acme/api#482", to: "acme/api#468")), .notAnIssue(key: "acme/api#482"))
        XCTAssertEqual(error(add("acme/api#305", to: "acme/api#468")), .epic(key: "acme/api#305"))
        XCTAssertEqual(error(add("other/api#7", to: "acme/api#468")),
                       .otherOwner(blockerKey: "other/api#7", targetKey: "acme/api#468"))
        XCTAssertEqual(error(add("acme/api#999", to: "acme/api#468")), .notOnBoard(key: "acme/api#999"))
        XCTAssertEqual(error(add("acme/api#480", to: "acme/api#482")), .notAnIssue(key: "acme/api#482"))
        XCTAssertEqual(error(add("acme/api#480", to: "acme/api#305")), .epic(key: "acme/api#305"))
    }

    // MARK: Loops

    func testABlockerThatAlreadyWaitsOnTheItemWouldMakeALoop() {
        let waiting = ownerItem("acme/api#480", blockedBy: [ref("acme/api#468")])
        let result = add("acme/api#480", to: "acme/api#468", in: [target, waiting])
        XCTAssertEqual(error(result), .wouldLoop(chain: ["acme/api#480", "acme/api#468"]))
        XCTAssertEqual(error(result)?.message(inRepo: "acme/api"),
                       "That would make a loop: #480 already waits on #468.")
    }

    func testLoopsAreFoundThroughTheBlockingSideAndAcrossSeveralSteps() {
        let host = ownerItem("acme/api#468", blocking: [ref("acme/web#91")])
        let middle = ownerItem("acme/web#91", blocking: [ref("acme/api#480")])
        let blocker = ownerItem("acme/api#480")
        let result = add("acme/api#480", to: "acme/api#468", in: [host, middle, blocker])
        XCTAssertEqual(error(result), .wouldLoop(chain: ["acme/api#480", "acme/web#91", "acme/api#468"]))
        XCTAssertEqual(error(result)?.message(inRepo: "acme/api"),
                       "That would make a loop: #480 already waits on #468 (via web#91).")
    }

    func testAnExistingLoopElsewhereDoesNotHangTheWalk() {
        let first = ownerItem("acme/api#1", blockedBy: [ref("acme/api#2")])
        let second = ownerItem("acme/api#2", blockedBy: [ref("acme/api#1")])
        let blocker = ownerItem("acme/api#480", blockedBy: [ref("acme/api#1")])
        let target = ownerItem("acme/api#468")
        XCTAssertNil(BlockerEditPolicy.loop(adding: "acme/api#480", to: "acme/api#468",
                                            in: [first, second, blocker, target]))
        XCTAssertNoThrow(try add("acme/api#480", to: "acme/api#468", in: [first, second, blocker, target]).get())
    }

    // MARK: Removing

    func testRemovingABlockerWorksEvenWhenTheBlockerIsNotOnTheBoard() throws {
        let item = ownerItem("acme/api#468", blockedBy: [ref("acme/api#77", title: "Off the board")])
        let edit = try BlockerEditPolicy.remove(blocker: "acme/api#77", from: "acme/api#468", in: [item]).get()
        XCTAssertEqual(edit.blocker, ref("acme/api#77", title: "Off the board"))
        XCTAssertEqual(edit.message(inRepo: "acme/api"), "#77 no longer blocks #468.")
    }

    func testRemovingSomethingThatDoesNotBlockIsRefused() {
        let result = BlockerEditPolicy.remove(blocker: "acme/api#480", from: "acme/api#468", in: items)
        XCTAssertEqual(error(result), .doesNotBlock(blockerKey: "acme/api#480", targetKey: "acme/api#468"))
        XCTAssertEqual(error(result)?.message(inRepo: "acme/api"), "#480 doesn't block #468.")
    }

    // MARK: Optimistic patch

    func testAddingPatchesBothSides() throws {
        let edit = try add("acme/api#480", to: "acme/api#468").get()
        let patched = BlockerEditPolicy.applying(edit, to: items)
        let board = OwnersBoard(items: patched, viewer: "deckhand", sessions: [], now: OwnersClock.now)
        XCTAssertEqual(board.item("acme/api#468")?.blockedBy.map(\.key), ["acme/api#1", "acme/api#480"])
        XCTAssertEqual(board.item("acme/api#480")?.blocking.map(\.key), ["acme/api#468"])
        XCTAssertEqual(board.status("acme/api#480")?.frees, 1)
        XCTAssertEqual(board.status("acme/api#468")?.openBlockers.map(\.key), ["acme/api#1", "acme/api#480"])
    }

    func testRemovingPatchesBothSides() throws {
        let edit = try BlockerEditPolicy.remove(blocker: "acme/api#1", from: "acme/api#468", in: items).get()
        let patched = BlockerEditPolicy.applying(edit, to: items)
        XCTAssertEqual(patched.first { $0.key == "acme/api#468" }?.blockedBy, [])
        XCTAssertEqual(patched.first { $0.key == "acme/api#1" }?.blocking, [])
    }

    func testPatchKeepsGitHubsOpenCountsInStep() throws {
        let counted = [ownerItem("acme/api#468", blockedBy: [ref("acme/api#1")], openBlockedByCount: 25),
                       ownerItem("acme/api#480", openBlockingCount: 0), existing]
        let added = BlockerEditPolicy.applying(try add("acme/api#480", to: "acme/api#468", in: counted).get(),
                                               to: counted)
        XCTAssertEqual(added[0].openBlockedByCount, 26)
        XCTAssertEqual(added[1].openBlockingCount, 1)
        let removed = BlockerEditPolicy.applying(
            try BlockerEditPolicy.remove(blocker: "acme/api#480", from: "acme/api#468", in: added).get(), to: added)
        XCTAssertEqual(removed[0].openBlockedByCount, 25)
        XCTAssertEqual(removed[1].openBlockingCount, 0)
        XCTAssertEqual(BlockerEditPolicy.applying(try add("acme/api#480", to: "acme/api#468", in: counted).get(),
                                                  to: added)[0].openBlockedByCount, 26, "applying twice counts once")
    }

    func testPatchingTwiceChangesNothingMore() throws {
        let edit = try add("acme/api#480", to: "acme/api#468").get()
        let once = BlockerEditPolicy.applying(edit, to: items)
        XCTAssertEqual(BlockerEditPolicy.applying(edit, to: once), once)
    }

    // MARK: Re-read right after the write

    /// GitHub answers the links at once but its open counts a second or two later (seen live,
    /// 2026-12-11), so the re-read can pair "no blockers" with "1 open blocker".
    func testARemovedBlockerStaysGoneWhenTheReReadsCountsLag() throws {
        let loaded = [ownerItem("acme/api#468", blockedBy: [ref("acme/api#480")], openBlockedByCount: 1),
                      ownerItem("acme/api#480", blocking: [ref("acme/api#468")], openBlockingCount: 1)]
        let lagging = [ownerItem("acme/api#468", openBlockedByCount: 1),
                       ownerItem("acme/api#480", openBlockingCount: 1)]
        let edit = try BlockerEditPolicy.remove(blocker: "acme/api#480", from: "acme/api#468", in: loaded).get()

        let settled = BlockerEditPolicy.settled(edit, reread: lagging, loaded: loaded)

        let board = OwnersBoard(items: settled, viewer: "deckhand", sessions: [], now: OwnersClock.now)
        XCTAssertEqual(board.status("acme/api#468")?.state, .ready)
        XCTAssertEqual(board.status("acme/api#480")?.frees, 0)
    }

    func testAnAddedBlockerCountsOnceWhenTheReReadsCountsLag() throws {
        let loaded = [ownerItem("acme/api#468", blockedBy: [ref("acme/api#1")], openBlockedByCount: 25),
                      ownerItem("acme/api#480", openBlockingCount: 0)]
        let lagging = [ownerItem("acme/api#468", blockedBy: [ref("acme/api#1"), ref("acme/api#480")],
                                 openBlockedByCount: 25),
                       ownerItem("acme/api#480", blocking: [ref("acme/api#468")], openBlockingCount: 0)]
        let edit = try add("acme/api#480", to: "acme/api#468", in: loaded).get()

        let settled = BlockerEditPolicy.settled(edit, reread: lagging, loaded: loaded)

        let board = OwnersBoard(items: settled, viewer: "deckhand", sessions: [], now: OwnersClock.now)
        XCTAssertEqual(board.status("acme/api#468")?.openBlockerCount, 26)
        XCTAssertEqual(board.item("acme/api#468")?.blockedBy.map(\.key), ["acme/api#1", "acme/api#480"])
    }

    func testAReReadThatAlreadyCountsTheEditIsNotCountedTwice() throws {
        let loaded = [ownerItem("acme/api#468", openBlockedByCount: 0), ownerItem("acme/api#480")]
        let fresh = [ownerItem("acme/api#468", blockedBy: [ref("acme/api#480")], openBlockedByCount: 1),
                     ownerItem("acme/api#480", blocking: [ref("acme/api#468")], openBlockingCount: 1)]
        let edit = try add("acme/api#480", to: "acme/api#468", in: loaded).get()

        let settled = BlockerEditPolicy.settled(edit, reread: fresh, loaded: loaded)

        let board = OwnersBoard(items: settled, viewer: "deckhand", sessions: [], now: OwnersClock.now)
        XCTAssertEqual(board.status("acme/api#468")?.openBlockerCount, 1)
        XCTAssertEqual(board.status("acme/api#480")?.frees, 1)
    }

    func testPatchKeepsEveryOtherFieldAndTheOrder() throws {
        let edit = try add("acme/api#480", to: "acme/api#468").get()
        let patched = BlockerEditPolicy.applying(edit, to: items)
        XCTAssertEqual(patched.map(\.key), items.map(\.key))
        XCTAssertEqual(patched[2], otherRepo)
        XCTAssertEqual(patched[0].title, target.title)
        XCTAssertEqual(patched[0].matches, target.matches)
    }
}
