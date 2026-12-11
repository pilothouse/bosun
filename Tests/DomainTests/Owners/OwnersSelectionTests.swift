import XCTest
@testable import Domain

/// The two small rules the Owners sidebar applies when the user picks an item: which filter chip
/// stays on, and what kind of item a `closes` link points at.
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
}
