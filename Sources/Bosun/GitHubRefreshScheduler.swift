import Application
import Domain
import Foundation

/// Owns the opt-in background-refresh timer (#97). Each tick asks the pure `RefreshPlanner` which single
/// scoped unit — if any — to refresh next, then drives it through `GitHubDataController.backgroundRefresh`.
/// Gradual by construction (at most one unit per tick, staggered by a per-unit staleness interval) and
/// rate-limit aware (the planner pauses when the budget runs low and resumes after it resets).
///
/// The timer is one-shot and sleeps until `RefreshPlanner.nextFireDate` — the moment the first unit goes
/// stale — with a leeway the system may use to batch the wake-up with others (#160). A tick that finds
/// nobody looking (`RefreshGate` closed: app in the background and its window out of sight, displays
/// asleep, or offline) plans nothing; the gate opening again runs the missed tick at once.
///
/// `@MainActor` because it reads/writes `Store` and calls the main-actor data controller. `sync()`
/// (re)starts or stops the timer to match the current preference + auth state, and re-plans when the
/// interval changed; the App layer calls it from a `store.observe` hook, so a change takes effect at
/// once. Idempotent, so the frequent store notifications are cheap no-ops. Mirrors the thin-controller
/// style of `GitHubDataController` / `GitHubAuthController`.
@MainActor
final class GitHubRefreshScheduler {
    /// How late the system may fire a tick to batch the wake-up with others; a refresh a few seconds
    /// late is the same refresh.
    private static let leeway = DispatchTimeInterval.seconds(10)

    private let store: Store
    private let data: GitHubDataController
    private let api: GitHubAPI
    private let gate: RefreshGate

    private var timer: DispatchSourceTimer?
    /// When each unit was last refreshed, so the planner can round-robin oldest-first. Reset whenever
    /// the timer (re)starts, so a fresh enable begins by refreshing everything once.
    private var lastRefreshed: [RefreshPlanner.Unit: Date] = [:]
    /// True while a tick's fetch is in flight. The scoped `load()` / `reloadCurrentItems()` paths don't
    /// set `store.isRefreshing` (that's the manual-refresh spinner), so this is the local guard that
    /// keeps two ticks from overlapping.
    private var inFlight = false
    /// The interval the pending fire was planned with; a different one in the store re-plans it.
    private var plannedInterval: TimeInterval?
    /// A tick found the gate closed and planned nothing: the gate opening runs it.
    private var heldByGate = false

    init(store: Store, data: GitHubDataController, api: GitHubAPI, gate: RefreshGate) {
        self.store = store
        self.data = data
        self.api = api
        self.gate = gate
    }

    private var interval: TimeInterval { TimeInterval(store.githubAutoRefreshIntervalMinutes * 60) }

    /// Start or stop the timer to match the current preference + auth state. Idempotent: starts only
    /// when it should run and isn't already, stops only when it shouldn't and is, and re-plans the
    /// pending fire only when the interval changed.
    func sync() {
        let shouldRun = store.githubAutoRefreshEnabled && store.authState == .signedIn
        if shouldRun, timer == nil {
            start()
        } else if !shouldRun, timer != nil {
            stop()
        } else if shouldRun, !heldByGate, plannedInterval != interval {
            planNextTick()
        }
    }

    /// The gate opened: run the tick it held back (the planner decides whether anything is due).
    func gateOpened() {
        guard timer != nil, heldByGate else { return }
        heldByGate = false
        Task { await tick() }
    }

    private func start() {
        lastRefreshed = [:]
        heldByGate = false
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler { [weak self] in Task { @MainActor in await self?.tick() } }
        self.timer = timer
        planNextTick()
        timer.resume()
    }

    private func stop() {
        timer?.cancel()
        timer = nil
        inFlight = false
        plannedInterval = nil
        heldByGate = false
    }

    /// Arm the one-shot timer for the next fire date. Wall-clock based, so a fire that came due while
    /// the Mac slept runs on wake instead of a whole sleep later.
    private func planNextTick() {
        guard let timer else { return }
        let now = Date()
        plannedInterval = interval
        guard let fire = RefreshPlanner.nextFireDate(now: now, interval: interval, lastRefreshed: lastRefreshed,
                                                     applicable: applicableUnits()) else { return }
        timer.schedule(wallDeadline: .now() + fire.timeIntervalSince(now), repeating: .never, leeway: Self.leeway)
    }

    private func tick() async {
        // A change may have disabled it or signed out between fires — stop rather than fetch.
        guard store.githubAutoRefreshEnabled, store.authState == .signedIn else { stop(); return }
        // Nobody to show it to: plan nothing until the gate opens (`gateOpened`).
        guard gate.isOpen else { heldByGate = true; return }
        // Respect the manual-refresh debounce, and don't stack ticks on top of each other.
        guard !store.isRefreshing, !inFlight else { planNextTick(); return }
        inFlight = true
        defer {
            inFlight = false
            planNextTick()
        }

        // One snapshot per GitHub budget: the planner checks each unit against the budget it spends
        // (GraphQL for both list refreshes), so REST/search traffic can't pause or mask it.
        let budgets = await api.rateLimitBudgets()
        guard let unit = RefreshPlanner.next(
            now: Date(), interval: interval, lastRefreshed: lastRefreshed,
            applicable: applicableUnits(), budgets: budgets) else { return }
        lastRefreshed[unit] = Date()
        await data.backgroundRefresh(unit)
    }

    /// Which units make sense right now: the org panel always; the open scope's items only when a repo
    /// or org scope is selected (otherwise `reloadCurrentItems()` would be a no-op).
    private func applicableUnits() -> [RefreshPlanner.Unit] {
        var units: [RefreshPlanner.Unit] = [.orgList]
        if store.selectedRepoKey != nil || !store.selectedOrgId.isEmpty {
            units.append(.currentItems)
        }
        return units
    }
}
