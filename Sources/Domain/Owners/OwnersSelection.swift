import Foundation

extension OwnersFilter {
    /// The filter to show once an item with `status` is selected: this one while it still shows the
    /// item, else All, so picking an item (from a tile, a relation row or a ghost) never leaves it
    /// hidden behind the chip that was on.
    public func revealing(_ status: OwnersItemStatus) -> OwnersFilter {
        matches(status) ? self : .all
    }
}

extension OwnerItem {
    /// The kind of the items in `closes`: a pull request closes issues, and an issue is closed by
    /// pull requests. Lets a "Linked" row badge an item that isn't on the board.
    public var closesKind: GitHubItemKind {
        kind == .pullRequest ? .issue : .pullRequest
    }
}
