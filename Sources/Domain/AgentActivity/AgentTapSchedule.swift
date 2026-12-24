import Foundation

/// How soon a pane is polled again (#137): quickly while its transcript grows, slower when it's idle,
/// slowest when no Claude session runs there or the poll failed. An SSH pane whose control socket isn't
/// up yet (still authenticating, or reconnecting) is looked at again soon, without running anything.
///
/// Nobody watching, nothing polled (#156): no poll runs while the window can't be seen, polls run three
/// times slower while another app is frontmost, and a tile off the page (another page, filtered out,
/// not the Focus hero) is polled no faster than an idle one.
public enum AgentTapSchedule {
    public enum Outcome: Equatable, Sendable {
        case grew, idle, noSession, failed, notConnected
    }

    /// How much slower polls run while Bosun isn't the frontmost app but its window is still in view.
    public static let inactiveFactor: Double = 3

    /// How long a found Claude process is trusted before the pane is searched from scratch again: tmux
    /// may show another pane by now, or a newer Claude may run in the same pane.
    public static let rescanInterval: TimeInterval = 30

    /// The same for a process found through tmux (#144): the tile follows what the tab's tmux client
    /// shows, which changes with every window switch: the pane is searched as soon as this runs out
    /// (`AgentTapPaneState.wantsSearch`), so a switch shows within about 6 s.
    public static let tmuxRescanInterval: TimeInterval = 5

    /// How much early a local pane's search may run to share another pane's: searches line up, and one
    /// `ps` serves them all.
    public static let searchSlack: TimeInterval = 5

    /// The most panes one search run takes: a run's work grows with its panes, and a run that reaches its
    /// deadline fails every pane in it.
    public static let maxPanesPerRun = 8

    /// How panes due for a search are split into script runs: in order, at most `maxPanesPerRun` per run,
    /// and a pane whose last poll failed in a run of its own, so a pane that keeps hanging (a stuck tmux
    /// server, a dead mount) fails no other pane with it.
    public static func searchRuns(_ panes: [UUID], failed: Set<UUID>) -> [[UUID]] {
        let healthy = panes.filter { !failed.contains($0) }
        let batches = stride(from: 0, to: healthy.count, by: maxPanesPerRun).map {
            Array(healthy[$0..<min($0 + maxPanesPerRun, healthy.count)])
        }
        return batches + panes.filter(failed.contains).map { [$0] }
    }

    public static func delay(after outcome: Outcome) -> TimeInterval {
        switch outcome {
        case .notConnected: return 3
        case .grew: return 2
        case .idle: return 5
        case .noSession, .failed: return 15
        }
    }

    /// The delay before a pane's next poll, given where its tile is and whether Bosun is frontmost.
    public static func delay(after outcome: Outcome, tileShown: Bool, appActive: Bool) -> TimeInterval {
        let base = delay(after: outcome)
        let paced = tileShown ? base : max(base, delay(after: .idle))
        return appActive ? paced : paced * inactiveFactor
    }

    /// Whether panes are polled at all: the setting is on, Mission Control shows, and someone can see
    /// the window (`WindowPresence.isSeen`).
    public static func polls(enabled: Bool, missionControl: Bool, windowSeen: Bool) -> Bool {
        enabled && missionControl && windowSeen
    }

    /// Classify a poll by comparing the activity before and after it.
    public static func outcome(before: AgentActivity, after: AgentActivity) -> Outcome {
        guard after.sessionId != nil else { return .noSession }
        return after.sessionId != before.sessionId || after.offset != before.offset ? .grew : .idle
    }
}

/// The poller's bookkeeping for one pane (#156): when it was last polled and what that found, the Claude
/// Code process found there, and when the pane was last searched from scratch.
public struct AgentTapPaneState: Equatable, Sendable {
    public private(set) var polledAt: Date?
    public private(set) var outcome: AgentTapSchedule.Outcome?
    public private(set) var claude: ClaudeProcess?
    public private(set) var searchedAt: Date?

    public init() {}

    /// Whether the pane is due for a poll at `now`. A pane never polled is due at once.
    public func isDue(at now: Date, tileShown: Bool, appActive: Bool) -> Bool {
        guard let polledAt, let outcome else { return true }
        return now >= polledAt + AgentTapSchedule.delay(after: outcome, tileShown: tileShown, appActive: appActive)
    }

    /// The Claude process the next poll checks first, or nil when the pane must be searched from
    /// scratch: none was found, it has no start to check, or the last search is `rescanInterval`
    /// (`tmuxRescanInterval`) old.
    public func knownClaude(at now: Date) -> ClaudeProcess? {
        guard let claude, let trustEnds else { return nil }
        return now < trustEnds ? claude : nil
    }

    /// Whether the pane wants a search from scratch at `now`: it is due and has no process to check —
    /// or its last poll went well through a process whose trust has run out since, which is searched at
    /// once rather than a whole cadence later (a tmux window switch shows within about 6 s). A failed
    /// poll keeps its slow retry.
    public func wantsSearch(at now: Date, tileShown: Bool, appActive: Bool) -> Bool {
        guard knownClaude(at: now) == nil else { return false }
        if isDue(at: now, tileShown: tileShown, appActive: appActive) { return true }
        guard let trustEnds, let polledAt, outcome == .grew || outcome == .idle else { return false }
        return polledAt < trustEnds && now >= trustEnds
    }

    /// When the found process stops being trusted (`rescanInterval`, `tmuxRescanInterval`). One without a
    /// start (a host that can't tell it) is never trusted: it can't be told from a later one with its pid,
    /// so the pane keeps the cadence of a search rather than a failed check before every poll.
    private var trustEnds: Date? {
        guard let claude, claude.started != nil, let searchedAt else { return nil }
        return searchedAt + (claude.throughTmux ? AgentTapSchedule.tmuxRescanInterval : AgentTapSchedule.rescanInterval)
    }

    /// Record a poll that finished at `now`: its outcome, the process it found, and whether it searched
    /// from scratch. A failed poll keeps what was known — a flaky link never forgets the process.
    public mutating func record(_ outcome: AgentTapSchedule.Outcome, claude: ClaudeProcess?, searched: Bool,
                                at now: Date) {
        polledAt = now
        self.outcome = outcome
        guard outcome != .failed else { return }
        self.claude = claude
        if searched { searchedAt = now }
    }

    /// The known process turned out gone (a miss reading it in place): the pane wants a search at once.
    public mutating func forgetClaude() {
        claude = nil
        searchedAt = nil
        polledAt = nil
        outcome = nil
    }

    /// An SSH pane whose control socket isn't up yet: nothing ran; it is looked at again soon.
    public mutating func recordNotConnected(at now: Date) {
        polledAt = now
        outcome = .notConnected
    }
}
