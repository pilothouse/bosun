import Domain
import Foundation

/// Validates a connection draft against the Domain rule and, if it passes, persists it.
/// One collaborator (the store) — the validation rule itself stays pure in Domain.
public struct SaveConnectionUseCase: Sendable {
    private let store: ConnectionStore

    public init(store: ConnectionStore) {
        self.store = store
    }

    /// `.saved` once persisted; `.invalid` carries the field errors so the form can render them.
    public enum Outcome: Sendable, Equatable {
        case saved(Connection)
        case invalid([ConnectionValidationError])
    }

    public func callAsFunction(_ draft: ConnectionDraft) async throws -> Outcome {
        let errors = ConnectionPolicy.validate(draft)
        guard errors.isEmpty else { return .invalid(errors) }

        let trimmedCustom = draft.customCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        let connection = Connection(
            id: draft.id ?? UUID(),
            name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
            kind: draft.kind,
            isFavorite: draft.isFavorite,
            customCommand: (trimmedCustom?.isEmpty == false) ? trimmedCustom : nil,
            folderId: draft.folderId,
            color: draft.color,
            tailscaleHost: Self.tailscaleHost(of: draft)
        )
        try await store.save(connection)
        return .saved(connection)
    }

    /// Validation already refused a ticked-but-blank address, so a non-nil one here is real; it is kept
    /// trimmed and only on an SSH connection (a folder has nothing to dial).
    private static func tailscaleHost(of draft: ConnectionDraft) -> String? {
        guard case .ssh = draft.kind else { return nil }
        return draft.tailscaleHost?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
