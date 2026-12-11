import Domain
import Foundation

/// Why a blocker edit didn't happen. Either way GitHub is unchanged, so the panel rolls back.
public enum EditBlockersError: Error, Sendable, Equatable {
    /// `BlockerEditPolicy` refused it against the loaded items; GitHub was not called.
    case refused(BlockerEditError)
    /// GitHub didn't make the change; the value carries GitHub's reason when it gave one.
    case failed(GitHubAPIError)
}

/// Adds or removes a "blocked by" link from the Owners panel. The edit is checked again against the
/// loaded items (they may have changed since the panel built it), so a refused edit never reaches
/// GitHub. After the write both issues are re-read by id, the edit is laid over them (a lagging read
/// may not show it yet), and they are swapped into the Owners list; if the re-read fails the write
/// still happened, so the list takes the optimistic patch until the next refresh. A sign-out during
/// the write keeps the result out of the new account's list. Three collaborators: the write port,
/// the read port (by id), and the Owners loader whose list it patches.
public struct EditBlockersUseCase: Sendable {
    private let editing: GitHubBlockerEditing
    private let search: GitHubMineSearch
    private let owners: LoadOwnersUseCase

    public init(editing: GitHubBlockerEditing, search: GitHubMineSearch, owners: LoadOwnersUseCase) {
        self.editing = editing
        self.search = search
        self.owners = owners
    }

    /// Sends `edit` and returns the target and blocker as now stored (the blocker only when it is
    /// loaded or GitHub returned it), or why nothing changed.
    public func apply(_ edit: BlockerEdit) async -> Result<[OwnerItem], EditBlockersError> {
        let generation = await owners.generation
        let loaded = await owners.current.items
        let checked: BlockerEdit
        switch recheck(edit, in: loaded) {
        case .success(let edit): checked = edit
        case .failure(let refusal): return .failure(.refused(refusal))
        }

        do {
            try await send(checked)
        } catch {
            return .failure(.failed((error as? GitHubAPIError) ?? .transport(String(describing: error))))
        }

        let ids = [checked.target.nodeID, checked.blocker.nodeID]
        let reread: [OwnerItem]
        do {
            reread = try await search.items(ids: ids)
        } catch {
            // The write went through; the patch below shows it until the next refresh reconciles.
            reread = loaded.filter { ids.contains($0.nodeID) }
        }
        // A replica that hasn't caught up answers the old state, and GitHub's open counts trail its
        // links; `settled` lays the edit over the links and takes the moved counts from `loaded`.
        let updated = BlockerEditPolicy.settled(checked, reread: reread, loaded: loaded)
        await owners.record(checked, reread: updated, generation: generation)
        return .success(updated)
    }

    private func recheck(_ edit: BlockerEdit, in items: [OwnerItem]) -> Result<BlockerEdit, BlockerEditError> {
        switch edit.action {
        case .add: return BlockerEditPolicy.add(blocker: edit.blocker.key, to: edit.target.key, in: items)
        case .remove: return BlockerEditPolicy.remove(blocker: edit.blocker.key, from: edit.target.key, in: items)
        }
    }

    private func send(_ edit: BlockerEdit) async throws {
        switch edit.action {
        case .add:
            try await editing.addBlockedBy(issueID: edit.target.nodeID, blockingIssueID: edit.blocker.nodeID)
        case .remove:
            try await editing.removeBlockedBy(issueID: edit.target.nodeID, blockingIssueID: edit.blocker.nodeID)
        }
    }
}
