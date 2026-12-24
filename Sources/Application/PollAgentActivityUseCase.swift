import Domain
import Foundation

/// One poll of a pane's Claude Code session (#137): build the invocation from where the last poll
/// stopped, run it, parse it, and fold it into the pane's activity. The caller keeps the activity and
/// schedules the next poll from the outcome (`AgentTapSchedule`). A poll that can't start, times out or
/// prints garbage keeps the current activity and reports `.failed` — a flaky link never blanks a tile.
///
/// The process a poll found is checked first next time (#156): a local pane's is read in place through
/// `files` (`readKnown`), launching nothing; an SSH pane names it to the remote script, which then skips
/// its search. Several local panes are polled in one run, so one search serves them all. Two
/// collaborators: the runner and the files.
public struct PollAgentActivityUseCase: Sendable {
    public struct Result: Equatable, Sendable {
        public let activity: AgentActivity
        public let outcome: AgentTapSchedule.Outcome
        /// The Claude Code process the poll found, for the next poll to check first; nil when there is
        /// none. A failed poll hands back the one it was given.
        public let claude: ClaudeProcess?
        /// Whether the pane was searched from scratch rather than through a known process.
        public let searched: Bool
    }

    /// One pane of a poll: its id, its activity so far and the process the last poll found there.
    public struct Pane: Sendable {
        public let id: UUID
        public let current: AgentActivity
        public let claude: ClaudeProcess?

        public init(id: UUID, current: AgentActivity, claude: ClaudeProcess?) {
            self.id = id
            self.current = current
            self.claude = claude
        }
    }

    private let runner: AgentTapRunner
    private let files: AgentTapFiles?

    public init(runner: AgentTapRunner, files: AgentTapFiles? = nil) {
        self.runner = runner
        self.files = files
    }

    public func callAsFunction(target: AgentTapTarget, pane: UUID, current: AgentActivity) async -> Result {
        await callAsFunction(target: target, pane: pane, current: current, claude: nil)
    }

    /// One pane, with the process the last poll found there: the script checks that one first.
    public func callAsFunction(target: AgentTapTarget, pane: UUID, current: AgentActivity,
                               claude: ClaudeProcess?) async -> Result {
        await callAsFunction(target: target, panes: [Pane(id: pane, current: current, claude: claude)])[0]
    }

    /// A local pane's known process, read in place; nil when it no longer runs or is no longer registered.
    /// Nothing is launched then: the caller puts the pane in its next search run, with the other panes due.
    /// Without `files`, the script checks the process instead.
    public func readKnown(_ claude: ClaudeProcess, pane: UUID, current: AgentActivity) async -> Result? {
        guard let files else { return await callAsFunction(target: .local, pane: pane, current: current, claude: claude) }
        guard let poll = await files.read(claude, sessionId: current.sessionId, offset: current.offset) else { return nil }
        return fold(poll, into: current, claude: claude, searched: false)
    }

    /// Several panes of one host in a single run; one result per pane, in order.
    public func callAsFunction(target: AgentTapTarget, panes: [Pane]) async -> [Result] {
        guard !panes.isEmpty else { return [] }
        let queries = panes.map {
            AgentTapQuery(pane: $0.id, sessionId: $0.current.sessionId, offset: $0.current.offset, claude: $0.claude)
        }
        let output = try? await runner.run(AgentTap.invocation(target: target, queries: queries))
        let reports = output.map { AgentTap.reports($0, panes: panes.map(\.id)) } ?? Array(repeating: nil, count: panes.count)
        var results: [Result] = []
        for (pane, report) in zip(panes, reports) {
            guard let report else {
                results.append(Result(activity: pane.current, outcome: .failed, claude: pane.claude, searched: false))
                continue
            }
            // Told about a process and answered with the same one: the script checked it, no search ran,
            // and the process is still the one found before (how it was found included). One without a
            // start is never checked (the script can't tell it from a later one with its pid).
            let searched = pane.claude?.started == nil || report.claude?.pid != pane.claude?.pid
                || report.claude?.started != pane.claude?.started
            let claude = searched ? await identified(report, target: target) : pane.claude
            results.append(fold(report.poll, into: pane.current, claude: claude, searched: searched))
        }
        return results
    }

    /// The process a local search found, tied to this run of its pid (`AgentTapFiles.identify`): reading
    /// it in place later must not mistake a later process given the same pid for it. Nil when it is gone
    /// already or its pid is registered with another session by now. An SSH pane's keeps the start its
    /// host told: a remote pid means nothing on this Mac.
    private func identified(_ report: AgentTapReport, target: AgentTapTarget) async -> ClaudeProcess? {
        guard let claude = report.claude, target == .local, let files else { return report.claude }
        guard let session = report.poll.sessionId else { return nil }
        return await files.identify(claude, sessionId: session)
    }

    private func fold(_ poll: AgentTapPoll, into current: AgentActivity, claude: ClaudeProcess?,
                      searched: Bool) -> Result {
        let next = current.applying(poll)
        return Result(activity: next, outcome: AgentTapSchedule.outcome(before: current, after: next),
                      claude: poll.sessionId == nil ? nil : claude, searched: searched)
    }
}
