import AppKit
import Application
import Domain
import Foundation

/// Keeps each pane's Claude Code activity fresh while Mission Control shows (#137). A timer looks at
/// every pane about once a second and polls the ones that are due (`AgentTapPaneState`) through
/// `PollAgentActivityUseCase` — at most one poll in flight per pane. The result lands on the pane through
/// `TerminalContainerView.setAgentActivity`, which repaints the tile only when what it shows changed.
///
/// Nobody watching, nothing polled (#156): the timer stops while the window can't be seen
/// (`WindowPresence`), and catches up at once when it can. Polls run three times slower while another
/// app is frontmost, and a tile off the page or filtered out is polled no faster than an idle one. A
/// local pane's known Claude process is read in place (nothing launched); local panes that need a
/// search from scratch share script runs of up to eight, so one `ps` serves them all, and a pane whose
/// last poll failed is searched alone.
///
/// Only panes opened with the pane tag (`agentTapTarget` non-nil) are polled; an SSH pane is skipped
/// while its control socket file is missing, so a poll never runs against a connection that isn't up.
/// `@MainActor` like `GitHubRefreshScheduler`: `sync()` runs from a `store.observe` hook and is
/// idempotent; turning the setting off also clears what the tiles show.
@MainActor
final class AgentActivityMonitor {
    weak var terminals: TerminalContainerView?
    /// Whether a pane's tile is on screen — on the page shown and passing the filters. Set by `BosunView`.
    var isTileShown: (UUID) -> Bool = { _ in true }
    private let poll: PollAgentActivityUseCase
    private let store: Store
    private var timer: DispatchSourceTimer?
    private var panes: [UUID: AgentTapPaneState] = [:]
    private var inFlight: Set<UUID> = []
    /// Whether anyone can see the window, from `BosunView`'s `WindowPresenceMonitor`.
    private var presence = WindowPresence.assumedVisible
    /// Whether polling was on (setting on, Mission Control shown) at the last sync.
    private var enabled = false
    /// Bumped whenever polling turns off, so a poll that was running across it can't write a stale answer back.
    private var generation = 0

    init(poll: PollAgentActivityUseCase, store: Store) {
        self.poll = poll
        self.store = store
    }

    func sync() {
        let missionControl = store.workspaceLayout == .missionControl
        let enabledNow = store.claudeActivity && missionControl
        if enabled, !enabledNow { forget() }
        enabled = enabledNow
        let runs = AgentTapSchedule.polls(enabled: store.claudeActivity, missionControl: missionControl,
                                          windowSeen: presence.isSeen)
        if runs, timer == nil {
            startTimer()
        } else if !runs, timer != nil {
            stopTimer()
        }
        if !store.claudeActivity { clearAll() }
    }

    /// The window came into view or left it (#156). Out of view nothing polls; polls in flight still land.
    func presenceChanged(_ next: WindowPresence) {
        presence = next
        sync()
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        // Every cadence is whole seconds; the leeway lets the system batch this wakeup with others.
        timer.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        timer.resume()
        self.timer = timer
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    /// Polling turned off: forget every pane; answers still in flight are dropped.
    private func forget() {
        generation += 1
        inFlight = []
        panes = [:]
    }

    private func clearAll() {
        guard let terminals else { return }
        for pane in terminals.missionPanes where pane.agentActivity != .none {
            terminals.setAgentActivity(.none, forPane: pane.id)
        }
    }

    private func tick() {
        guard timer != nil, let terminals else { return }
        let now = Date()
        let appActive = NSApp.isActive
        let all = terminals.missionPanes
        let live = Set(all.map(\.id))
        panes = panes.filter { live.contains($0.key) }
        var search: [PollAgentActivityUseCase.Pane] = []
        var failed: Set<UUID> = []
        var searchDue = false
        for pane in all {
            guard let target = pane.agentTapTarget, !inFlight.contains(pane.id) else { continue }
            let state = panes[pane.id] ?? AgentTapPaneState()
            let shown = isTileShown(pane.id)
            let due = state.isDue(at: now, tileShown: shown, appActive: appActive)
            switch target {
            case .local:
                if due, let claude = state.knownClaude(at: now) {
                    readKnown(claude, pane: pane.id, current: pane.agentActivity)
                } else if state.wantsSearch(at: now + AgentTapSchedule.searchSlack, tileShown: shown, appActive: appActive) {
                    // Due for a search, or soon will be: it joins this tick's search if there is one.
                    search.append(.init(id: pane.id, current: pane.agentActivity, claude: nil))
                    if state.outcome == .failed { failed.insert(pane.id) }
                    searchDue = searchDue || state.wantsSearch(at: now, tileShown: shown, appActive: appActive)
                }
            case let .ssh(controlPath):
                guard due || state.wantsSearch(at: now, tileShown: shown, appActive: appActive) else { continue }
                guard FileManager.default.fileExists(atPath: controlPath) else {
                    panes[pane.id, default: state].recordNotConnected(at: now)
                    continue
                }
                run(target: target, pane: pane.id, current: pane.agentActivity, claude: state.knownClaude(at: now))
            }
        }
        guard searchDue else { return }
        let byId = Dictionary(uniqueKeysWithValues: search.map { ($0.id, $0) })
        for run in AgentTapSchedule.searchRuns(search.map(\.id), failed: failed) {
            runSearch(run.compactMap { byId[$0] })
        }
    }

    private func run(target: AgentTapTarget, pane: UUID, current: AgentActivity, claude: ClaudeProcess?) {
        inFlight.insert(pane)
        let started = generation
        let poll = poll
        Task { [weak self] in
            let result = await poll(target: target, pane: pane, current: current, claude: claude)
            self?.finish(pane: pane, result: result, generation: started)
        }
    }

    /// Read a local pane's known Claude in place. A miss (it's gone) puts the pane in the next tick's
    /// search run with the other panes due, instead of launching a search of its own.
    private func readKnown(_ claude: ClaudeProcess, pane: UUID, current: AgentActivity) {
        inFlight.insert(pane)
        let started = generation
        let poll = poll
        Task { [weak self] in
            let result = await poll.readKnown(claude, pane: pane, current: current)
            guard let self, started == self.generation else { return }
            guard let result else {
                self.inFlight.remove(pane)
                self.panes[pane, default: AgentTapPaneState()].forgetClaude()
                return
            }
            self.finish(pane: pane, result: result, generation: started)
        }
    }

    /// Search several local panes in one run (`AgentTapSchedule.searchRuns` keeps runs small).
    private func runSearch(_ batch: [PollAgentActivityUseCase.Pane]) {
        batch.forEach { inFlight.insert($0.id) }
        let started = generation
        let poll = poll
        Task { [weak self] in
            let results = await poll(target: .local, panes: batch)
            for (pane, result) in zip(batch, results) { self?.finish(pane: pane.id, result: result, generation: started) }
        }
    }

    private func finish(pane: UUID, result: PollAgentActivityUseCase.Result, generation started: Int) {
        guard started == generation else { return }
        inFlight.remove(pane)
        panes[pane, default: AgentTapPaneState()].record(result.outcome, claude: result.claude,
                                                          searched: result.searched, at: Date())
        if result.outcome == .failed {
            Log.shell.debug("claude activity: poll of pane \(pane.uuidString, privacy: .public) failed")
        }
        terminals?.setAgentActivity(result.activity, forPane: pane)
    }
}
