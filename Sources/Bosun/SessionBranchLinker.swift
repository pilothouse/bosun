import Application
import Domain
import Foundation

/// Keeps each local pane's branch link current for Mission Control. The dock reports a pane as
/// settled (its shell printed a prompt / changed folder, or its work went idle); after a short
/// per-pane debounce this asks `ResolveBranchLinkUseCase` for the pane's folder and writes the answer
/// back onto the pane, which repaints its tile.
///
/// It only works while signed in *and* in Mission Control, so the classic layout never spawns git or
/// calls GitHub for it. `sync()` (called on every store notification, idempotent) re-checks every pane
/// once when that turns true — switching into Mission Control or signing in there. `signedOut()`
/// drops all links and the use case's cache. Built only in `.normal` mode (see `CompositionRoot`).
@MainActor
final class SessionBranchLinker {
    /// Shell prompts and `cd`s come in bursts; wait for the pane to stay put this long before reading git.
    private static let debounce: TimeInterval = 1

    private let resolve: ResolveBranchLinkUseCase
    private let store: Store
    /// The dock whose panes are linked; set by `BosunView` once it has built the dock.
    weak var terminals: TerminalContainerView?

    private var pending: [UUID: DispatchWorkItem] = [:]
    /// Bumped per pane on every check, so an older, slower answer can't overwrite a newer one (two
    /// quick `git switch`es).
    private var checkCount: [UUID: Int] = [:]
    private var wasActive = false

    init(resolve: ResolveBranchLinkUseCase, store: Store) {
        self.resolve = resolve
        self.store = store
    }

    private var isActive: Bool {
        store.authState == .signedIn && store.workspaceLayout == .missionControl
    }

    /// Re-check every pane when linking becomes active; otherwise nothing.
    func sync() {
        let active = isActive
        defer { wasActive = active }
        guard active, !wasActive, let terminals else { return }
        for pane in terminals.missionPanes where pane.cwd != nil { paneSettled(pane.id) }
    }

    /// A pane may have changed branch: check it once it has been quiet for `debounce`.
    func paneSettled(_ id: UUID) {
        guard isActive else { return }
        pending[id]?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.check(id) }
        pending[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.debounce, execute: work)
    }

    /// Sign-out: forget every link and the cached lookups of the previous account.
    func signedOut() {
        pending.values.forEach { $0.cancel() }
        pending = [:]
        checkCount = [:]
        terminals?.clearBranchLinks()
        let resolve = resolve
        Task { await resolve.reset() }
    }

    private func check(_ id: UUID) {
        pending[id] = nil
        guard isActive else { return }
        guard let directory = terminals?.directory(ofPane: id) else {
            checkCount[id] = nil   // the pane closed
            return
        }
        let count = (checkCount[id] ?? 0) + 1
        checkCount[id] = count
        let resolve = resolve
        Task { [weak self] in
            let link = await resolve(directory: directory)
            guard let self, self.isActive, self.checkCount[id] == count else { return }
            self.terminals?.setBranchLink(link, forPane: id)
        }
    }
}
