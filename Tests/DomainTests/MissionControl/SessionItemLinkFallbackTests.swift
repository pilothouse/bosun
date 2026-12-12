import XCTest
@testable import Domain

/// A tab title links to the classic panel's items first and to the Owners items only when those give
/// nothing, so the Owners list never makes a bare "#n" ambiguous that linked before.
final class SessionItemLinkFallbackTests: XCTestCase {
    private let classic = [MissionItemRef(repo: "harborworks/atlas-api", number: 123),
                           MissionItemRef(repo: "harborworks/atlas-api", number: 480)]

    private func link(_ title: String, owners: [MissionItemRef], manual: String? = nil) -> SessionLink? {
        SessionItemLink.resolve(manual: manual, branch: nil, title: title, items: classic, fallback: owners)
    }

    func testTheSameItemInBothListsStillLinksABareNumber() {
        let owners = [MissionItemRef(repo: "harborworks/atlas-api", number: 123)]
        XCTAssertEqual(link("fix #123", owners: owners), SessionLink(key: "harborworks/atlas-api#123", reason: .title))
    }

    func testTheClassicItemWinsOverAnOwnersItemWithTheSameNumber() {
        let owners = [MissionItemRef(repo: "lighthouse-labs/beacon", number: 123)]
        XCTAssertEqual(link("fix #123", owners: owners)?.key, "harborworks/atlas-api#123")
    }

    func testAnOwnersItemLinksWhenTheClassicItemsDont() {
        let owners = [MissionItemRef(repo: "lighthouse-labs/beacon", number: 306)]
        XCTAssertEqual(link("beacon: #306 quiet flag", owners: owners),
                       SessionLink(key: "lighthouse-labs/beacon#306", reason: .title))
    }

    func testAFullKeyLinksAnOwnersItem() {
        let owners = [MissionItemRef(repo: "harborworks/atlas-web", number: 91)]
        XCTAssertEqual(link("harborworks/atlas-web#91", owners: owners)?.key, "harborworks/atlas-web#91")
    }

    func testABareNumberTwoOwnersItemsShareStaysUnlinked() {
        let owners = [MissionItemRef(repo: "harborworks/atlas-web", number: 7),
                      MissionItemRef(repo: "lighthouse-labs/beacon", number: 7)]
        XCTAssertNil(link("fix #7", owners: owners))
    }

    func testAPinStillWins() {
        let owners = [MissionItemRef(repo: "lighthouse-labs/beacon", number: 306)]
        XCTAssertEqual(link("#306", owners: owners, manual: "deckhand/dotfiles#3"),
                       SessionLink(key: "deckhand/dotfiles#3", reason: .pinned))
    }
}
