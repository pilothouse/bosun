import Application
import Domain
import Foundation

/// Keeps the Owners sidebar's items loaded while it is on screen. Active means signed in, in Mission
/// Control, with the sidebar shown (`missionTracker == .list`); the classic layout and a hidden
/// sidebar never search GitHub. On becoming active it loads (when due), then ticks every minute while
/// active; `LoadOwnersUseCase` decides whether a tick actually fetches (every five minutes, and never
/// below the rate-limit floor). The titlebar ⟳ forces a refresh. `signedOut()` forgets everything.
///
/// `sync()` is called on every store notification and is idempotent, like `SessionBranchLinker`.
/// Built only when `CompositionRoot` provides the use case (not in perf mode).
@MainActor
final class OwnersController {
    /// How often to ask the use case whether a refresh is due while the sidebar shows.
    private static let tick: TimeInterval = 60

    private let load: LoadOwnersUseCase
    private let store: Store
    private var timer: Timer?
    private var wasActive = false
    /// Refreshes running now (a tick and a forced ⟳ can overlap; the use case joins them).
    private var running = 0
    /// Bumped by `signedOut()`, so an answer that arrives after sign-out can't refill the sidebar.
    private var generation = 0

    init(load: LoadOwnersUseCase, store: Store) {
        self.load = load
        self.store = store
    }

    private var isActive: Bool {
        store.authState == .signedIn && store.workspaceLayout == .missionControl && store.missionTracker == .list
    }

    /// Start or stop the minute tick as the sidebar comes and goes; load once when it appears.
    func sync() {
        let active = isActive
        defer { wasActive = active }
        guard active != wasActive else { return }
        timer?.invalidate()
        timer = nil
        guard active else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.tick, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh(force: false) }
        }
        refresh(force: false)
    }

    /// Load now when due, or always with `force` (the titlebar ⟳). Only while the sidebar shows.
    func refresh(force: Bool) {
        guard isActive else { return }
        let load = load
        let startedIn = generation
        running += 1
        store.ownersLoading = true
        Task { [weak self] in
            let snapshot = await load.load(force: force)
            guard let self, startedIn == self.generation else { return }
            self.running -= 1
            self.record(snapshot, replacing: self.store.ownersSnapshot)
            self.store.ownersSnapshot = snapshot
            if self.running == 0 { self.store.ownersLoading = false }
        }
    }

    /// One log line per refresh that fetched (its cost is what the rate-limit budget watches) or failed.
    private func record(_ snapshot: OwnersSnapshot, replacing previous: OwnersSnapshot) {
        if let failure = snapshot.failure, failure != previous.failure {
            Log.githubData.error("owners refresh failed: \(String(describing: failure), privacy: .public)")
        } else if snapshot.fetchedAt != previous.fetchedAt {
            Log.githubData.info(
                "owners refreshed: \(snapshot.items.count) items, cost \(snapshot.cost), truncated \(snapshot.truncated.count)")
        }
    }

    /// Sign-out: stop, forget the items and the use case's cache of the previous account.
    func signedOut() {
        generation += 1
        timer?.invalidate()
        timer = nil
        wasActive = false
        running = 0
        store.ownersSnapshot = .empty
        store.ownersLoading = false
        let load = load
        Task { await load.reset() }
    }
}
