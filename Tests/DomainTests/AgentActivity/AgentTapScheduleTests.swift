import XCTest
@testable import Domain

/// When panes are polled (#156): not at all while nobody can see the tiles, slower while Bosun isn't
/// frontmost or a tile is off the page, and when a known Claude process is searched for again.
final class AgentTapScheduleTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)
    private let claude = ClaudeProcess(pid: 4242, configDirectory: "/c", started: "8812345")

    // MARK: Whether anything polls

    func testPollingRunsOnlyWhileTheTilesCanBeSeen() {
        XCTAssertTrue(AgentTapSchedule.polls(enabled: true, missionControl: true, windowSeen: true))
        XCTAssertFalse(AgentTapSchedule.polls(enabled: true, missionControl: true, windowSeen: false))
        XCTAssertFalse(AgentTapSchedule.polls(enabled: true, missionControl: false, windowSeen: true))
        XCTAssertFalse(AgentTapSchedule.polls(enabled: false, missionControl: true, windowSeen: true))
    }

    // MARK: Cadence

    func testAShownTileOfTheFrontmostAppKeepsTheOutcomesDelay() {
        for outcome in [AgentTapSchedule.Outcome.grew, .idle, .noSession, .failed, .notConnected] {
            XCTAssertEqual(AgentTapSchedule.delay(after: outcome, tileShown: true, appActive: true),
                           AgentTapSchedule.delay(after: outcome), "\(outcome)")
        }
    }

    func testAnOffPageTileIsPolledNoFasterThanAnIdleOne() {
        let idle = AgentTapSchedule.delay(after: .idle)
        XCTAssertEqual(AgentTapSchedule.delay(after: .grew, tileShown: false, appActive: true), idle)
        XCTAssertEqual(AgentTapSchedule.delay(after: .noSession, tileShown: false, appActive: true),
                       AgentTapSchedule.delay(after: .noSession))
    }

    func testPollsRunThreeTimesSlowerWhileAnotherAppIsFrontmost() {
        XCTAssertEqual(AgentTapSchedule.delay(after: .grew, tileShown: true, appActive: false),
                       3 * AgentTapSchedule.delay(after: .grew))
        XCTAssertEqual(AgentTapSchedule.delay(after: .grew, tileShown: false, appActive: false),
                       3 * AgentTapSchedule.delay(after: .idle))
    }

    // MARK: A pane's state

    func testANewPaneIsDueAtOnce() {
        XCTAssertTrue(AgentTapPaneState().isDue(at: t0, tileShown: false, appActive: false))
    }

    func testAPaneIsDueAgainAfterItsDelay() {
        var state = AgentTapPaneState()
        state.record(.grew, claude: claude, searched: true, at: t0)
        XCTAssertFalse(state.isDue(at: t0 + 1, tileShown: true, appActive: true))
        XCTAssertTrue(state.isDue(at: t0 + 2, tileShown: true, appActive: true))
        // The same pane off the page waits for the idle delay.
        XCTAssertFalse(state.isDue(at: t0 + 2, tileShown: false, appActive: true))
        XCTAssertTrue(state.isDue(at: t0 + 5, tileShown: false, appActive: true))
    }

    func testTheProcessASearchFoundIsCheckedFirstUntilTheRescanInterval() {
        var state = AgentTapPaneState()
        state.record(.grew, claude: claude, searched: true, at: t0)
        XCTAssertEqual(state.knownClaude(at: t0 + 29), claude)
        XCTAssertNil(state.knownClaude(at: t0 + AgentTapSchedule.rescanInterval))
    }

    /// A process found through tmux is trusted for less: the client may show another pane any time.
    func testAProcessFoundThroughTmuxIsSearchedForAgainSooner() {
        var state = AgentTapPaneState()
        let viaTmux = ClaudeProcess(pid: 4242, configDirectory: "/c", throughTmux: true, started: "8812345")
        state.record(.grew, claude: viaTmux, searched: true, at: t0)
        XCTAssertEqual(state.knownClaude(at: t0 + AgentTapSchedule.tmuxRescanInterval - 1), viaTmux)
        XCTAssertNil(state.knownClaude(at: t0 + AgentTapSchedule.tmuxRescanInterval))
        XCTAssertLessThan(AgentTapSchedule.tmuxRescanInterval, AgentTapSchedule.rescanInterval)
    }

    /// A process whose start its host can't tell can't be told from a later one with its pid, so it is
    /// never checked first: the pane is searched at its normal cadence, not at once every poll.
    func testAProcessWithoutAStartIsNeverCheckedFirst() {
        for found in [ClaudeProcess(pid: 4242, configDirectory: "/c"),
                      ClaudeProcess(pid: 4242, configDirectory: "/c", throughTmux: true)] {
            var state = AgentTapPaneState()
            state.record(.grew, claude: found, searched: true, at: t0)
            XCTAssertNil(state.knownClaude(at: t0 + 1))
            let due = AgentTapSchedule.delay(after: .grew, tileShown: true, appActive: true)
            XCTAssertFalse(state.wantsSearch(at: t0 + due - 0.5, tileShown: true, appActive: true))
            XCTAssertTrue(state.wantsSearch(at: t0 + due, tileShown: true, appActive: true))
        }
    }

    /// Checking the known process isn't a search: it doesn't put off the next one.
    func testAPollOfTheKnownProcessKeepsTheSearchsAge() {
        var state = AgentTapPaneState()
        state.record(.grew, claude: claude, searched: true, at: t0)
        state.record(.idle, claude: claude, searched: false, at: t0 + 20)
        XCTAssertNil(state.knownClaude(at: t0 + AgentTapSchedule.rescanInterval))
    }

    func testNoSessionForgetsTheProcess() {
        var state = AgentTapPaneState()
        state.record(.grew, claude: claude, searched: true, at: t0)
        state.record(.noSession, claude: nil, searched: true, at: t0 + 2)
        XCTAssertNil(state.knownClaude(at: t0 + 3))
    }

    /// A flaky link never forgets what was found.
    func testAFailedPollKeepsTheKnownProcess() {
        var state = AgentTapPaneState()
        state.record(.grew, claude: claude, searched: true, at: t0)
        state.record(.failed, claude: nil, searched: false, at: t0 + 2)
        XCTAssertEqual(state.knownClaude(at: t0 + 3), claude)
        XCTAssertFalse(state.isDue(at: t0 + 3, tileShown: true, appActive: true))
    }

    func testAPaneWithoutAKnownProcessWantsASearchWhenDue() {
        var state = AgentTapPaneState()
        XCTAssertTrue(state.wantsSearch(at: t0, tileShown: true, appActive: true))
        state.record(.noSession, claude: nil, searched: true, at: t0)
        XCTAssertFalse(state.wantsSearch(at: t0 + 10, tileShown: true, appActive: true))
        XCTAssertTrue(state.wantsSearch(at: t0 + 15, tileShown: true, appActive: true))
        state.record(.grew, claude: claude, searched: true, at: t0 + 15)
        XCTAssertFalse(state.wantsSearch(at: t0 + 17, tileShown: true, appActive: true))
        XCTAssertTrue(state.wantsSearch(at: t0 + 45, tileShown: true, appActive: true))
    }

    func testAnSSHPaneNotConnectedYetIsLookedAtAgainSoon() {
        var state = AgentTapPaneState()
        state.recordNotConnected(at: t0)
        XCTAssertFalse(state.isDue(at: t0 + 2, tileShown: true, appActive: true))
        XCTAssertTrue(state.isDue(at: t0 + 3, tileShown: true, appActive: true))
    }

    /// The known process is gone (a miss reading it in place): the pane wants a search at once, so it
    /// joins the next search run instead of starting one of its own.
    func testAPaneWhoseKnownProcessIsGoneWantsASearchAtOnce() {
        var state = AgentTapPaneState()
        state.record(.grew, claude: claude, searched: true, at: t0)
        state.forgetClaude()
        XCTAssertNil(state.knownClaude(at: t0 + 1))
        XCTAssertTrue(state.wantsSearch(at: t0 + 1, tileShown: true, appActive: true))
    }

    /// A tmux window switch shows at the first search after the trust ends: within 6 s of the last search
    /// whatever the polls in between found (the monitor's 1 s tick aside) — a quiet poll's 5 s cadence
    /// doesn't hold the search back.
    func testATmuxWindowSwitchShowsWithinSixSeconds() {
        let viaTmux = ClaudeProcess(pid: 4242, configDirectory: "/c", throughTmux: true, started: "8812345")
        let found: [[AgentTapSchedule.Outcome]] = [[.grew], [.idle], [.grew, .idle]]
        for outcomes in found {
            var state = AgentTapPaneState()
            state.record(outcomes[0], claude: viaTmux, searched: true, at: t0)
            var now = t0, polls = 0
            while !state.wantsSearch(at: now, tileShown: true, appActive: true), now < t0 + 60 {
                now += 1
                if state.isDue(at: now, tileShown: true, appActive: true), state.knownClaude(at: now) != nil {
                    polls += 1
                    state.record(outcomes[min(polls, outcomes.count - 1)], claude: viaTmux, searched: false, at: now)
                }
            }
            XCTAssertLessThanOrEqual(now.timeIntervalSince(t0), 6, "\(outcomes)")
        }
    }

    /// A failed poll keeps its slow retry when the process's trust runs out meanwhile.
    func testAFailedPollIsNotRetriedEarlyWhenTheTrustRunsOut() {
        var state = AgentTapPaneState()
        let viaTmux = ClaudeProcess(pid: 4242, configDirectory: "/c", throughTmux: true, started: "8812345")
        state.record(.grew, claude: viaTmux, searched: true, at: t0)
        state.record(.failed, claude: nil, searched: false, at: t0 + 2)
        XCTAssertFalse(state.wantsSearch(at: t0 + AgentTapSchedule.tmuxRescanInterval + 1, tileShown: true, appActive: true))
        XCTAssertTrue(state.wantsSearch(at: t0 + 2 + AgentTapSchedule.delay(after: .failed), tileShown: true, appActive: true))
    }

    // MARK: Search runs

    /// A run's work grows with its panes, and a run past its deadline fails them all: runs stay small.
    func testPanesDueForASearchAreSplitIntoSmallRuns() {
        let panes = (0..<20).map { _ in UUID() }
        let runs = AgentTapSchedule.searchRuns(panes, failed: [])
        XCTAssertEqual(runs.map(\.count), [8, 8, 4])
        XCTAssertEqual(runs.flatMap { $0 }, panes)
    }

    /// A pane whose last poll failed (it may hang again) is searched alone, so it can't fail the others.
    func testAPaneWhoseLastPollFailedIsSearchedAlone() {
        let panes = (0..<4).map { _ in UUID() }
        let runs = AgentTapSchedule.searchRuns(panes, failed: [panes[1], panes[3]])
        XCTAssertEqual(runs, [[panes[0], panes[2]], [panes[1]], [panes[3]]])
    }
}
