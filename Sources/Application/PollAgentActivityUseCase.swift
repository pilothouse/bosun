import Domain
import Foundation

/// One poll of a pane's Claude Code session (#137): build the invocation from where the last poll
/// stopped, run it, parse it, and fold it into the pane's activity. The caller keeps the activity and
/// schedules the next poll from the outcome (`AgentTapSchedule.delay`). A poll that can't start, times
/// out or prints garbage keeps the current activity and reports `.failed` — a flaky link never blanks
/// a tile. One collaborator: the runner.
public struct PollAgentActivityUseCase: Sendable {
    public struct Result: Equatable, Sendable {
        public let activity: AgentActivity
        public let outcome: AgentTapSchedule.Outcome
    }

    private let runner: AgentTapRunner

    public init(runner: AgentTapRunner) {
        self.runner = runner
    }

    public func callAsFunction(target: AgentTapTarget, pane: UUID, current: AgentActivity) async -> Result {
        let invocation = AgentTap.invocation(target: target, pane: pane, sessionId: current.sessionId,
                                             offset: current.offset)
        guard let output = try? await runner.run(invocation), let poll = AgentTap.parse(output) else {
            return Result(activity: current, outcome: .failed)
        }
        let next = current.applying(poll)
        return Result(activity: next, outcome: AgentTapSchedule.outcome(before: current, after: next))
    }
}
