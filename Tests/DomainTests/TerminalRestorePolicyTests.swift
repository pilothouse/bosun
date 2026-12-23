import XCTest
@testable import Domain

/// Which restored panes wait for their first showing before they start (#158).
final class TerminalRestorePolicyTests: XCTestCase {
    func testLocalShellInTheClassicLayoutWaits() {
        // A restored local shell starts fresh anyway; a tab never visited costs no surface or shell.
        XCTAssertTrue(TerminalRestorePolicy.defersSurface(kind: .local, missionControl: false))
    }

    func testConnectionStartsAtLaunch() {
        // Reconnecting every saved connection at launch is the feature.
        XCTAssertFalse(TerminalRestorePolicy.defersSurface(kind: .connection(id: "c1"), missionControl: false))
    }

    func testMissionControlStartsEveryPane() {
        // Every pane is a tile there, on screen or a page flip away.
        XCTAssertFalse(TerminalRestorePolicy.defersSurface(kind: .local, missionControl: true))
        XCTAssertFalse(TerminalRestorePolicy.defersSurface(kind: .connection(id: "c1"), missionControl: true))
    }

    // Which tabs' waiting panes start now: the ones on screen.

    func testClassicLayoutStartsOnlyTheActiveTab() {
        var tabs = TerminalTabs<String>()
        ["a", "b", "c"].forEach { tabs.open($0) }
        tabs.select("b")
        XCTAssertEqual(TerminalRestorePolicy.tabsToStart(in: tabs, missionControl: false), ["b"])
    }

    func testClassicLayoutWithoutTabsStartsNothing() {
        XCTAssertEqual(TerminalRestorePolicy.tabsToStart(in: TerminalTabs<String>(), missionControl: false), [])
    }

    func testMissionControlStartsEveryTabInOrder() {
        // Every pane is a tile there, so no pane may stay without a surface.
        var tabs = TerminalTabs<String>()
        ["a", "b", "c"].forEach { tabs.open($0) }
        tabs.select("a")
        XCTAssertEqual(TerminalRestorePolicy.tabsToStart(in: tabs, missionControl: true), ["a", "b", "c"])
    }
}
