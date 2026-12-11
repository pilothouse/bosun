import XCTest
@testable import Domain

/// The small rules the Owners sidebar applies: which filter chip stays on when the user picks an item,
/// what kind of item a `closes` link points at, and which blocked items an item still holds up.
final class OwnersSelectionTests: XCTestCase {

    private func status(_ item: OwnerItem) -> OwnersItemStatus {
        OwnersStatus.status(of: item, viewer: "deckhand", sessions: [], now: OwnersClock.now)
    }

    // MARK: OwnersFilter.revealing

    func testAFilterThatShowsTheSelectionStaysOn() {
        let ready = status(ownerItem("harborworks/atlas-api#480"))
        XCTAssertEqual(OwnersFilter.ready.revealing(ready), .ready)
    }

    func testAFilterThatHidesTheSelectionFallsBackToAll() {
        let blocked = status(ownerItem("harborworks/atlas-api#468",
                                       blockedBy: [ref("harborworks/atlas-api#480")]))
        XCTAssertEqual(OwnersFilter.ready.revealing(blocked), .all)
    }

    func testSelectingAnEpicUnderAnyFilterButAllShowsAll() {
        let epic = status(ownerItem("lighthouse-labs/beacon#305",
                                    subIssues: OwnerSubIssueSummary(completed: 1, total: 3)))
        for filter in OwnersFilter.allCases {
            XCTAssertEqual(filter.revealing(epic), .all, "\(filter)")
        }
    }

    // MARK: OwnerItem.closesKind

    func testAPullRequestClosesIssues() {
        XCTAssertEqual(ownerItem("harborworks/atlas-api#482", kind: .pullRequest).closesKind, .issue)
    }

    func testAnIssueIsClosedByPullRequests() {
        XCTAssertEqual(ownerItem("harborworks/atlas-api#468").closesKind, .pullRequest)
    }

    // MARK: OwnerItem.openBlocking

    func testOpenBlockingListsOnlyTheOpenItemsItBlocksInGitHubsOrder() {
        let item = ownerItem("harborworks/atlas-api#480",
                             blocking: [ref("harborworks/atlas-api#468"),
                                        ref("harborworks/atlas-api#401", isOpen: false),
                                        ref("harborworks/atlas-web#91")])
        XCTAssertEqual(item.openBlocking.map(\.key), ["harborworks/atlas-api#468", "harborworks/atlas-web#91"])
    }

    func testOpenBlockingMatchesTheFreesCount() {
        let item = ownerItem("harborworks/atlas-api#480",
                             blocking: [ref("harborworks/atlas-api#468"),
                                        ref("harborworks/atlas-api#401", isOpen: false)])
        XCTAssertEqual(item.openBlocking.count, status(item).frees)
    }
}
