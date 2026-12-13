import XCTest
@testable import Domain

/// Contract tests for `MissionAttentionPolicy`: how many waiting-session chips the control bar shows in
/// the space it has, and which waiting session ⌃⌘J jumps to (#135).
final class MissionAttentionPolicyTests: XCTestCase {

    // MARK: Chips that fit

    private func fit(_ widths: [Double], available: Double) -> MissionChipFit {
        MissionAttentionPolicy.chipsThatFit(widths: widths, available: available, gap: 6, moreWidth: 30)
    }

    func testNoWaitingSessionsShowNothing() {
        XCTAssertEqual(fit([], available: 500), MissionChipFit(shown: 0, showsMore: false))
    }

    func testEveryChipShowsWhenTheyAllFit() {
        // 100 + 6 + 100 = 206: exactly the room there is, with no "+N" needed.
        XCTAssertEqual(fit([100, 100], available: 206), MissionChipFit(shown: 2, showsMore: false))
    }

    func testChipsThatDontFitFoldIntoMoreAndLeaveRoomForIt() {
        // Three chips need 312. One chip + gap + "+N" is 136; two chips + gaps + "+N" is 242.
        XCTAssertEqual(fit([100, 100, 100], available: 250), MissionChipFit(shown: 2, showsMore: true))
        XCTAssertEqual(fit([100, 100, 100], available: 241), MissionChipFit(shown: 1, showsMore: true),
                       "the second chip would leave no room for +N")
    }

    func testOnlyMoreShowsWhenNoChipFits() {
        XCTAssertEqual(fit([100, 100], available: 60), MissionChipFit(shown: 0, showsMore: true))
    }

    func testNothingShowsWhenNotEvenMoreFits() {
        XCTAssertEqual(fit([100], available: 20), MissionChipFit(shown: 0, showsMore: false))
        XCTAssertEqual(fit([100], available: -40), MissionChipFit(shown: 0, showsMore: false),
                       "a negative gap (bar groups already touching) shows nothing")
    }

    func testChipsKeepTheirOrderSoALongTitleFoldsTheRestAfterIt() {
        // The first chip fits; the long second one doesn't, so it and everything after it fold.
        XCTAssertEqual(fit([80, 400, 40], available: 300), MissionChipFit(shown: 1, showsMore: true))
    }

    // MARK: Next waiting session (⌃⌘J)

    private func tiles(_ spec: String) -> [MissionTile] {
        // One letter per tile; uppercase = waiting (attention), lowercase = idle.
        spec.map { letter in
            MissionTile(id: String(letter).lowercased(), title: String(letter).lowercased(),
                        activity: letter.isUppercase ? .attention : .idle)
        }
    }

    func testNothingWaitingGoesNowhere() {
        XCTAssertNil(MissionAttentionPolicy.nextWaiting(after: "a", in: tiles("abc")))
    }

    func testGoesToTheNextWaitingSessionAfterTheFocusedOne() {
        XCTAssertEqual(MissionAttentionPolicy.nextWaiting(after: "a", in: tiles("aBcD")), "b")
        XCTAssertEqual(MissionAttentionPolicy.nextWaiting(after: "c", in: tiles("aBcD")), "d",
                       "the focused session need not be waiting itself")
    }

    func testWrapsAroundToTheFirstWaitingSession() {
        XCTAssertEqual(MissionAttentionPolicy.nextWaiting(after: "d", in: tiles("aBcDe")), "b")
    }

    func testStartsFromTheFirstWaitingSessionWithoutFocus() {
        XCTAssertEqual(MissionAttentionPolicy.nextWaiting(after: nil, in: tiles("aBcD")), "b")
        XCTAssertEqual(MissionAttentionPolicy.nextWaiting(after: "gone", in: tiles("aBcD")), "b",
                       "a focused session that closed counts as no focus")
    }

    func testStaysOnTheOnlyWaitingSessionWhenItHasFocus() {
        XCTAssertEqual(MissionAttentionPolicy.nextWaiting(after: "b", in: tiles("aBc")), "b")
    }
}
