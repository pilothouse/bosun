import XCTest
@testable import Domain

/// Contract tests for how Owners writes item keys and ages: short keys relative to the repo group a
/// row sits in, and compact / spelled-out ages.
final class OwnersKeyFormatTests: XCTestCase {

    func testSameRepoShowsOnlyTheNumber() {
        XCTAssertEqual(OwnersKeyFormat.short("harborworks/atlas-api#468", inRepo: "harborworks/atlas-api"), "#468")
    }

    func testSameOwnerShowsRepoAndNumber() {
        XCTAssertEqual(OwnersKeyFormat.short("harborworks/atlas-api#468", inRepo: "harborworks/atlas-web"),
                       "atlas-api#468")
    }

    func testOtherOwnerShowsTheFullKey() {
        XCTAssertEqual(OwnersKeyFormat.short("harborworks/atlas-api#468", inRepo: "deckhand/dotfiles"),
                       "harborworks/atlas-api#468")
    }

    func testRepoComparisonIgnoresCase() {
        XCTAssertEqual(OwnersKeyFormat.short("Harborworks/Atlas-API#468", inRepo: "harborworks/atlas-api"), "#468")
    }

    func testKeyWithoutNumberIsLeftAlone() {
        XCTAssertEqual(OwnersKeyFormat.short("not-a-key", inRepo: "harborworks/atlas-api"), "not-a-key")
    }

    func testOwnerIsThePartBeforeTheSlash() {
        XCTAssertEqual(OwnersKeyFormat.owner(ofRepo: "lighthouse-labs/beacon"), "lighthouse-labs")
    }

    func testCompactAgeUsesMinutesHoursThenDays() {
        XCTAssertEqual(OwnersAge.compact(20), "1m")
        XCTAssertEqual(OwnersAge.compact(40 * 60), "40m")
        XCTAssertEqual(OwnersAge.compact(5 * 3_600), "5h")
        XCTAssertEqual(OwnersAge.compact(4 * 86_400 + 3_600), "4d")
        XCTAssertEqual(OwnersAge.compact(21 * 86_400), "21d")
    }

    func testSpelledOutAgeUsesSingularForOne() {
        XCTAssertEqual(OwnersAge.spelled(20), "under a minute")
        XCTAssertEqual(OwnersAge.spelled(60), "1 minute")
        XCTAssertEqual(OwnersAge.spelled(40 * 60), "40 minutes")
        XCTAssertEqual(OwnersAge.spelled(3_600), "1 hour")
        XCTAssertEqual(OwnersAge.spelled(86_400), "1 day")
        XCTAssertEqual(OwnersAge.spelled(4 * 86_400), "4 days")
    }
}
