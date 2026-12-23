import Application
import Domain
import Foundation

/// The Owners panel's message line after a blocker edit: on which item, what it says, whether it is an
/// error, and whether the status bar should flash it too (a write GitHub refused). `id` tells two notes
/// with the same words apart, so each one flashes once.
struct OwnersEditNote: Equatable {
    let id: Int
    let itemKey: String
    let text: String
    let isError: Bool
    let flash: Bool
}

/// Keeps the Owners sidebar's items loaded while it is on screen. Active means signed in, in Mission
/// Control, with the sidebar shown (`missionTracker == .list`); the classic layout and a hidden
/// sidebar never search GitHub. On becoming active it loads (when due), then ticks every minute while
/// active; `LoadOwnersUseCase` decides whether a tick actually fetches (every five minutes, and never
/// below the rate-limit floor). A tick that finds nobody looking (`RefreshGate` closed) stops the
/// ticking until the gate opens again, which catches up at once (#160). The titlebar ⟳ forces a
/// refresh. `signedOut()` forgets everything.
///
/// It also makes the blocker edits (`editBlocker`): checked first against the items as shown, then laid
/// over them as pending while GitHub writes, then replaced by the loader's list, which holds the result
/// or — when the write failed — the items as they were.
///
/// `sync()` is called on every store notification and is idempotent, like `SessionBranchLinker`.
/// Built only when `CompositionRoot` provides the use case (not in perf mode).
@MainActor
final class OwnersController {
    /// How often to ask the use case whether a refresh is due while the sidebar shows.
    private static let tickInterval: TimeInterval = 60
    /// How late a tick may fire so the system can batch the wake-up (the sidebar's minute clock is
    /// another); a refresh a few seconds late is the same refresh.
    private static let tickTolerance: TimeInterval = 10

    private let load: LoadOwnersUseCase
    private let blockers: EditBlockersUseCase?
    private let store: Store
    private let gate: RefreshGate
    private var timer: Timer?
    private var wasActive = false
    /// A tick that found the gate closed and stopped the ticking: the gate opening restarts it.
    private var hold = HeldRefresh()
    /// Bumped by `signedOut()`, so an answer that arrives after sign-out can't refill the sidebar.
    private var generation = 0
    private var notes = 0

    init(load: LoadOwnersUseCase, blockers: EditBlockersUseCase?, store: Store, gate: RefreshGate) {
        self.load = load
        self.blockers = blockers
        self.store = store
        self.gate = gate
    }

    /// Whether the panel offers blocker edits (a write path exists in this app mode).
    var canEditBlockers: Bool { blockers != nil }

    private var isActive: Bool {
        store.authState == .signedIn && store.workspaceLayout == .missionControl && store.missionTracker == .list
    }

    /// Start or stop the minute tick as the sidebar comes and goes; load once when it appears.
    func sync() {
        let active = isActive
        defer { wasActive = active }
        guard active != wasActive else { return }
        stopTicking()
        guard active else { return }
        startTicking()
        refresh(force: false)
    }

    /// The gate is open: if it held a refresh back, tick again and catch up on it.
    func gateOpened() {
        guard hold.gateOpened(), isActive else { return }
        startTicking()
        refresh(force: false)
    }

    private func startTicking() {
        hold.drop()
        let timer = Timer.scheduledTimer(withTimeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = Self.tickTolerance
        self.timer = timer
    }

    private func stopTicking() {
        timer?.invalidate()
        timer = nil
        hold.drop()
    }

    /// Nobody to show a refresh to: stop ticking until the gate opens (`gateOpened`).
    private func tick() {
        guard hold.comeDue(gateOpen: gate.isOpen) else {
            timer?.invalidate()
            timer = nil
            return
        }
        refresh(force: false)
    }

    /// Load now when due, or always with `force` (the titlebar ⟳). Only while the sidebar shows.
    func refresh(force: Bool) {
        guard isActive else { return }
        let load = load
        let startedIn = generation
        Task { [weak self] in
            let snapshot = await load.load(force: force)
            guard let self, startedIn == self.generation else { return }
            self.record(snapshot, replacing: self.store.ownersSnapshot)
            // A tick that fetched nothing returns the same version: silent.
            self.take(snapshot)
        }
    }

    /// Store `snapshot` only when it is newer than the one shown. Answers can arrive out of order (a
    /// slow refresh after an edit's re-read), and an older list would undo a newer one.
    private func take(_ snapshot: OwnersSnapshot) {
        guard snapshot.version > store.ownersSnapshot.version else { return }
        store.ownersSnapshot = snapshot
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

    // MARK: Blocker edits

    /// Add (`.add`) or remove `blocker` as a blocker of `target`. A refused edit only explains itself on
    /// the panel's message line; GitHub is never called. Otherwise the edit shows at once (pending),
    /// GitHub writes it, and the loader's list takes over: patched on success, unchanged on failure
    /// (the edit rolls back and the failure shows on the line and in the status bar).
    func editBlocker(_ action: BlockerEdit.Action, blocker: String, target: String) {
        guard let blockers, store.authState == .signedIn else { return }
        let repo = SessionItemLink.repo(ofKey: target) ?? ""
        // One edit per item at a time, on either side: two writes on the same issue could pass each
        // other on the way to GitHub, and each edit is checked against the other one's pending result.
        // The panel disables its controls too; this also catches a click that beats the repaint.
        let involved: Set<String> = [target, blocker]
        if let busy = store.ownersPendingEdits.lazy
            .flatMap({ [$0.target.key, $0.blocker.key] }).first(where: involved.contains) {
            let short = OwnersKeyFormat.short(busy, inRepo: repo)
            note(target, "Still saving a change to \(short); try again in a moment.", isError: true, flash: false)
            return
        }
        let items = store.ownersItems
        let checked = action == .add
            ? BlockerEditPolicy.add(blocker: blocker, to: target, in: items)
            : BlockerEditPolicy.remove(blocker: blocker, from: target, in: items)
        let edit: BlockerEdit
        switch checked {
        case .failure(let refusal):
            note(target, refusal.message(inRepo: repo), isError: true, flash: false)
            return
        case .success(let accepted):
            edit = accepted
        }
        store.ownersPendingEdits.append(edit)
        note(target, edit.message(inRepo: repo), isError: false, flash: false)
        let load = load
        let startedIn = generation
        Task { [weak self] in
            let outcome = await blockers.apply(edit)
            let current = await load.current
            guard let self, startedIn == self.generation else { return }
            // The list first, then drop the pending edit: on success both show the same thing, so
            // nothing flickers; on failure dropping it is the rollback.
            self.take(current)
            if let index = self.store.ownersPendingEdits.firstIndex(of: edit) {
                self.store.ownersPendingEdits.remove(at: index)
            }
            self.finish(edit, outcome, repo: repo)
        }
    }

    private func finish(_ edit: BlockerEdit, _ outcome: Result<[OwnerItem], EditBlockersError>, repo: String) {
        let what = "\(edit.action == .add ? "add" : "remove") \(edit.blocker.key) → \(edit.target.key)"
        switch outcome {
        case .success:
            Log.githubData.info("owners blocker edit done: \(what, privacy: .public)")
        case .failure(.refused(let refusal)):
            Log.githubData.info("owners blocker edit refused: \(what, privacy: .public)")
            note(edit.target.key, refusal.message(inRepo: repo), isError: true, flash: true)
        case .failure(.failed(let error)):
            Log.githubData.error("owners blocker edit failed: \(what, privacy: .public): \(String(describing: error), privacy: .public)")
            note(edit.target.key, GitHubDataController.message(for: error), isError: true, flash: true)
        }
    }

    private func note(_ itemKey: String, _ text: String, isError: Bool, flash: Bool) {
        notes += 1
        store.ownersEditNote = OwnersEditNote(id: notes, itemKey: itemKey, text: text, isError: isError, flash: flash)
    }

    /// Sign-out: stop, forget the items and the use case's cache of the previous account.
    func signedOut() {
        generation += 1
        stopTicking()
        wasActive = false
        store.ownersSnapshot = .empty
        store.ownersPendingEdits = []
        store.ownersEditNote = nil
        let load = load
        Task { await load.reset() }
    }
}
