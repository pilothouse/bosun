import Foundation

/// Unvalidated connection input from the "New connection" form. `id == nil` means a brand-new
/// connection; a non-nil `id` edits the existing one (the App layer preserves it on save).
public struct ConnectionDraft: Sendable, Equatable {
    public let id: UUID?
    public var name: String
    public var kind: ConnectionKind
    public var isFavorite: Bool
    /// Optional post-connect command (SSH only); blank input is normalized to `nil` on save.
    public var customCommand: String?
    /// The sidebar folder this connection belongs to, or `nil` when ungrouped. A dangling id
    /// (no matching folder) reads as ungrouped via `ConnectionGrouping`, so it's always valid.
    public var folderId: UUID?
    /// The connection's color (#102), or `nil` for none. Any choice is valid — it's a fixed palette.
    public var color: ConnectionColor?
    /// The Tailscale address (SSH only). `nil` means the box is unticked; a non-nil value means it is
    /// ticked, so a blank one is an error rather than "none".
    public var tailscaleHost: String?

    public init(id: UUID?, name: String, kind: ConnectionKind, isFavorite: Bool = false,
                customCommand: String? = nil, folderId: UUID? = nil, color: ConnectionColor? = nil,
                tailscaleHost: String? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.isFavorite = isFavorite
        self.customCommand = customCommand
        self.folderId = folderId
        self.color = color
        self.tailscaleHost = tailscaleHost
    }

    /// A draft that saves `connection` back as it is — the starting point for a caller that changes one
    /// field (the rail's favorite star). Every field is carried, so none is erased by being forgotten.
    public init(_ connection: Connection) {
        self.init(id: connection.id, name: connection.name, kind: connection.kind,
                  isFavorite: connection.isFavorite, customCommand: connection.customCommand,
                  folderId: connection.folderId, color: connection.color,
                  tailscaleHost: connection.tailscaleHost)
    }
}

/// What can be wrong with a draft. One case per field so the UI can point at the right input.
public enum ConnectionValidationError: Sendable, Equatable {
    case emptyName
    case emptyHost
    case invalidPort
    case emptyPath
    case emptyTailscaleHost
    /// Starts with "-": ssh would read it as an option, not a host.
    case invalidTailscaleHost
}

/// The rule: is this draft a saveable connection? Pure — one unit test, callable from the
/// sheet, a CLI importer, or a migration alike. Lives in Domain because it has `if`s.
public enum ConnectionPolicy {
    public static func validate(_ draft: ConnectionDraft) -> [ConnectionValidationError] {
        var errors: [ConnectionValidationError] = []
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append(.emptyName)
        }
        switch draft.kind {
        case let .ssh(host, port, _):
            if host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errors.append(.emptyHost)
            }
            if !(1...65_535).contains(port) {
                errors.append(.invalidPort)
            }
            if let tailscaleHost = draft.tailscaleHost?.trimmingCharacters(in: .whitespacesAndNewlines) {
                if tailscaleHost.isEmpty { errors.append(.emptyTailscaleHost) }
                if tailscaleHost.hasPrefix("-") { errors.append(.invalidTailscaleHost) }
            }
        case let .localFolder(path):
            if path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errors.append(.emptyPath)
            }
        }
        return errors
    }
}
