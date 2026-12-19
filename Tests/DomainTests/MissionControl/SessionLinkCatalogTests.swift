import XCTest
@testable import Domain

/// Contract tests for `SessionLinkCatalog` (#154): the classic items and the Owners items prepared once,
/// then every pane linked against them — with exactly the answers `SessionItemLink.resolve(…fallback:)`
/// gives for one pane at a time.
final class SessionLinkCatalogTests: XCTestCase {
    private let classic = [MissionItemRef(repo: "harborworks/atlas-api", number: 123),
                           MissionItemRef(repo: "harborworks/atlas-api", number: 480),
                           MissionItemRef(repo: "harborworks/atlas-web", number: 7)]
    private let owners = [MissionItemRef(repo: "harborworks/atlas-api", number: 123),
                          MissionItemRef(repo: "lighthouse-labs/beacon", number: 306),
                          MissionItemRef(repo: "lighthouse-labs/beacon", number: 306),
                          MissionItemRef(repo: "lighthouse-labs/beacon", number: 7),
                          MissionItemRef(repo: "lighthouse-labs/beacon", number: 91),
                          MissionItemRef(repo: "deckhand/dotfiles", number: 91)]
    private let branch = BranchLink(item: MissionItemRef(repo: "harborworks/atlas-web", number: 7),
                                    branch: "fix-7-login", isPullRequestHead: true)

    private let titles = ["⠂ Fixing tests (job 4) — claude", "fix #123", "beacon: #306 quiet flag", "fix #7",
                          "review #91", "harborworks/atlas-web#7 and #480", "lighthouse-labs/beacon#7", "#", "#abc",
                          "", "issue ＃123", "#99999999999999999999 then #480"]

    func testEveryPaneLinksAsResolvingItAloneWould() {
        let catalog = SessionLinkCatalog(items: classic, fallback: owners)
        for title in titles {
            for (manual, branch) in [(nil, nil), ("deckhand/dotfiles#3", nil), (nil, branch)] as [(String?, BranchLink?)] {
                XCTAssertEqual(catalog.resolve(manual: manual, branch: branch, title: title),
                               SessionItemLink.resolve(manual: manual, branch: branch, title: title, items: classic,
                                                       fallback: owners),
                               "title \"\(title)\", pin \(manual ?? "none"), branch \(branch?.branch ?? "none")")
            }
        }
    }

    func testOwnersItemsAlreadyInTheClassicListAreLeftOutOnce() {
        let catalog = SessionLinkCatalog(items: classic, fallback: owners)
        XCTAssertEqual(catalog.extra.map(\.key), ["lighthouse-labs/beacon#306", "lighthouse-labs/beacon#7",
                                                  "lighthouse-labs/beacon#91", "deckhand/dotfiles#91"])
    }

    func testAClassicItemWinsABareNumberTheOwnersItemsShare() {
        let catalog = SessionLinkCatalog(items: classic, fallback: owners)
        XCTAssertEqual(catalog.resolve(manual: nil, branch: nil, title: "fix #7")?.key, "harborworks/atlas-web#7")
    }

    func testATitleWithoutANumberLinksNothingButAPinOrBranchStillWins() {
        let catalog = SessionLinkCatalog(items: classic, fallback: owners)
        XCTAssertNil(catalog.resolve(manual: nil, branch: nil, title: "⠂ Fixing tests — claude"))
        XCTAssertEqual(catalog.resolve(manual: "deckhand/dotfiles#3", branch: nil, title: "zsh"),
                       SessionLink(key: "deckhand/dotfiles#3", reason: .pinned))
        XCTAssertEqual(catalog.resolve(manual: nil, branch: branch, title: "zsh"),
                       SessionLink(key: "harborworks/atlas-web#7", reason: .branch("fix-7-login")))
    }
}
