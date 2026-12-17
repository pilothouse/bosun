import Application
import Domain
import Foundation

/// Keeps each pane's Claude Code activity fresh while Mission Control shows (#137). A 1 s timer looks
/// at every pane and polls the ones that are due through `PollAgentActivityUseCase` — at most one poll
/// in flight per pane, the next one scheduled from the outcome (`AgentTapSchedule.delay`). The result
/// lands on the pane through `TerminalContainerView.setAgentActivity`, which repaints the tile only when
/// what it shows changed.
///
/// Only panes opened with the pane tag (`agentTapTarget` non-nil) are polled; an SSH pane is skipped
/// while its control socket file is missing, so a poll never runs against a connection that isn't up.
/// `@MainActor` like `GitHubRefreshScheduler`: `sync()` runs from a `store.observe` hook and is
/// idempotent; turning the setting off also clears what the tiles show.
@MainActor
final class AgentActivityMonitor {
    weak var terminals: TerminalContainerView?
    private let poll: PollAgentActivityUseCase
    private let store: Store
    private var timer: DispatchSourceTimer?
    private var nextPollAt: [UUID: Date] = [:]
    private var inFlight: Set<UUID> = []
    /// Bumped on every stop, so a poll that was running across it can't write a stale answer back.
    private var generation = 0

    init(poll: PollAgentActivityUseCase, store: Store) {
        self.poll = poll
        self.store = store
    }

    private var isActive: Bool {
        store.claudeActivity && store.workspaceLayout == .missionControl
    }

    func sync() {
        if isActive, timer == nil {
            start()
        } else if !isActive, timer != nil {
            stop()
        }
        if !store.claudeActivity { clearAll() }
    }

    private func start() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 1)
        timer.setEventHandler { [weak self] in Task { @MainActor in self?.tick() } }
        timer.resume()
        self.timer = timer
    }

    private func stop() {
        timer?.cancel()
        timer = nil
        generation += 1
        inFlight = []
        nextPollAt = [:]
    }

    private func clearAll() {
        guard let terminals else { return }
        for pane in terminals.missionPanes where pane.agentActivity != .none {
            terminals.setAgentActivity(.none, forPane: pane.id)
        }
    }

    private func tick() {
        guard isActive, let terminals else { stop(); return }
        let now = Date()
        let panes = terminals.missionPanes
        let live = Set(panes.map(\.id))
        nextPollAt = nextPollAt.filter { live.contains($0.key) }
        for pane in panes {
            guard let target = pane.agentTapTarget, !inFlight.contains(pane.id),
                  nextPollAt[pane.id, default: .distantPast] <= now else { continue }
            if case let .ssh(controlPath) = target, !FileManager.default.fileExists(atPath: controlPath) {
                nextPollAt[pane.id] = now + AgentTapSchedule.delay(after: .notConnected)
                continue
            }
            run(target: target, pane: pane.id, current: pane.agentActivity)
        }
    }

    private func run(target: AgentTapTarget, pane: UUID, current: AgentActivity) {
        inFlight.insert(pane)
        let started = generation
        let poll = poll
        Task { [weak self] in
            let result = await poll(target: target, pane: pane, current: current)
            self?.finish(pane: pane, result: result, generation: started)
        }
    }

    private func finish(pane: UUID, result: PollAgentActivityUseCase.Result, generation started: Int) {
        guard started == generation else { return }
        inFlight.remove(pane)
        nextPollAt[pane] = Date() + AgentTapSchedule.delay(after: result.outcome)
        if result.outcome == .failed {
            Log.shell.debug("claude activity: poll of pane \(pane.uuidString, privacy: .public) failed")
        }
        terminals?.setAgentActivity(result.activity, forPane: pane)
    }
}
