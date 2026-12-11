import Foundation

/// One change to GitHub's "blocked by" between two issues: `target` gains or loses `blocker`.
public struct BlockerEdit: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        case add
        case remove
    }

    public let action: Action
    public let target: OwnerItemRef
    public let blocker: OwnerItemRef

    public init(action: Action, target: OwnerItemRef, blocker: OwnerItemRef) {
        self.action = action
        self.target = target
        self.blocker = blocker
    }

    /// The panel's confirmation line, keys shortened for the repo group `context`.
    public func message(inRepo context: String) -> String {
        let target = OwnersKeyFormat.short(self.target.key, inRepo: context)
        let blocker = OwnersKeyFormat.short(self.blocker.key, inRepo: context)
        switch action {
        case .add: return "\(target) is now blocked by \(blocker)."
        case .remove: return "\(blocker) no longer blocks \(target)."
        }
    }
}

/// Why a blocker edit is refused before anything is sent to GitHub.
public enum BlockerEditError: Error, Sendable, Equatable {
    case notOnBoard(key: String)
    /// Only issues take part in GitHub's issue dependencies.
    case notAnIssue(key: String)
    /// An epic is tracked through its sub-issues, so it neither blocks nor is blocked here.
    case epic(key: String)
    case sameItem(key: String)
    case otherOwner(blockerKey: String, targetKey: String)
    case alreadyBlocks(blockerKey: String, targetKey: String)
    case doesNotBlock(blockerKey: String, targetKey: String)
    /// `chain` runs from the blocker to the target; each item already waits on the next.
    case wouldLoop(chain: [String])

    /// The panel's message line, keys shortened for the repo group `context`.
    public func message(inRepo context: String) -> String {
        let short = { (key: String) in OwnersKeyFormat.short(key, inRepo: context) }
        switch self {
        case .notOnBoard(let key): return "\(short(key)) isn't one of your items."
        case .notAnIssue(let key): return "\(short(key)) is a pull request; only issues can block each other."
        case .epic(let key): return "\(short(key)) is an epic; it is tracked through its sub-issues."
        case .sameItem: return "An item can't block itself."
        case .otherOwner(let blocker, let target):
            return "\(short(blocker)) belongs to another owner than \(short(target))."
        case .alreadyBlocks(let blocker, let target): return "\(short(blocker)) already blocks \(short(target))."
        case .doesNotBlock(let blocker, let target): return "\(short(blocker)) doesn't block \(short(target))."
        case .wouldLoop(let chain):
            guard let first = chain.first, let last = chain.last else { return "That would make a loop." }
            let via = chain.dropFirst().dropLast().map(short)
            let through = via.isEmpty ? "" : " (via \(via.joined(separator: ", ")))"
            return "That would make a loop: \(short(first)) already waits on \(short(last))\(through)."
        }
    }
}

/// Rules for adding and removing "blocked by" from the Owners panel. They work on the loaded items,
/// so the panel and the use case check an edit the same way, and a refused edit never reaches
/// GitHub. Blockers are issues of the same owner, never epics; adding one that already waits on the
/// target (directly or through others) would make a loop and is refused with the chain.
public enum BlockerEditPolicy {

    /// The items that may be added as a blocker of `targetKey`, in `items` order (rank them with
    /// `OwnersBoard.ranked`). Empty when the target itself can't take blockers. A candidate that would
    /// make a loop is still listed; `add` refuses it with the chain, as the panel explains why.
    public static func candidates(for targetKey: String, in items: [OwnerItem]) -> [String] {
        guard let target = items.first(where: { $0.key == targetKey }), canTakePart(target) else { return [] }
        return items.filter { candidate in
            candidate.key != targetKey && canTakePart(candidate)
                && OwnersKeyFormat.same(candidate.owner, target.owner)
                && !target.blockedBy.contains { $0.key == candidate.key }
        }.map(\.key)
    }

    /// The chain from `blockerKey` to `targetKey` when the blocker already waits on the target
    /// (so the new edge would close a loop), or nil. Waits are read from both sides: an item's
    /// `blockedBy`, and any loaded item's `blocking`. The shortest chain wins; existing loops elsewhere
    /// can't hang the walk.
    public static func loop(adding blockerKey: String, to targetKey: String, in items: [OwnerItem]) -> [String]? {
        let waitsOn = waitGraph(items)
        var cameFrom: [String: String] = [blockerKey: blockerKey]
        var queue = [blockerKey]
        while !queue.isEmpty {
            let current = queue.removeFirst()
            if current == targetKey { return path(to: current, cameFrom: cameFrom) }
            for next in waitsOn[current] ?? [] where cameFrom[next] == nil {
                cameFrom[next] = current
                queue.append(next)
            }
        }
        return nil
    }

    /// The edit that makes `targetKey` blocked by `blockerKey`, or why it is refused.
    public static func add(blocker blockerKey: String, to targetKey: String,
                           in items: [OwnerItem]) -> Result<BlockerEdit, BlockerEditError> {
        guard let target = items.first(where: { $0.key == targetKey }) else {
            return .failure(.notOnBoard(key: targetKey))
        }
        if let refusal = refusal(for: target) { return .failure(refusal) }
        if blockerKey == targetKey { return .failure(.sameItem(key: targetKey)) }
        guard let blocker = items.first(where: { $0.key == blockerKey }) else {
            return .failure(.notOnBoard(key: blockerKey))
        }
        if let refusal = refusal(for: blocker) { return .failure(refusal) }
        if !OwnersKeyFormat.same(blocker.owner, target.owner) {
            return .failure(.otherOwner(blockerKey: blockerKey, targetKey: targetKey))
        }
        if target.blockedBy.contains(where: { $0.key == blockerKey }) {
            return .failure(.alreadyBlocks(blockerKey: blockerKey, targetKey: targetKey))
        }
        if let chain = loop(adding: blockerKey, to: targetKey, in: items) {
            return .failure(.wouldLoop(chain: chain))
        }
        return .success(BlockerEdit(action: .add, target: target.ref, blocker: blocker.ref))
    }

    /// The edit that removes `blockerKey` from `targetKey`'s blockers. The blocker may be off the board
    /// (a blocker outside "Mine"); its ref comes from the target.
    public static func remove(blocker blockerKey: String, from targetKey: String,
                              in items: [OwnerItem]) -> Result<BlockerEdit, BlockerEditError> {
        guard let target = items.first(where: { $0.key == targetKey }) else {
            return .failure(.notOnBoard(key: targetKey))
        }
        guard let blocker = target.blockedBy.first(where: { $0.key == blockerKey }) else {
            return .failure(.doesNotBlock(blockerKey: blockerKey, targetKey: targetKey))
        }
        return .success(BlockerEdit(action: .remove, target: target.ref, blocker: blocker))
    }

    /// `items` with `edit` applied to both sides: the target's `blockedBy` and the blocker's
    /// `blocking` (when the blocker is loaded), with GitHub's open counts moved along. Applying an
    /// edit that is already in place changes nothing, so it can be laid over a fresh load that
    /// already has it.
    public static func applying(_ edit: BlockerEdit, to items: [OwnerItem]) -> [OwnerItem] {
        items.map { item in
            if item.nodeID == edit.target.nodeID {
                let refs = patched(item.blockedBy, edit.blocker, edit.action)
                return item.replacing(blockedBy: refs, openBlockedByCount: shifted(
                    item.openBlockedByCount, by: refs.count - item.blockedBy.count))
            }
            if item.nodeID == edit.blocker.nodeID {
                let refs = patched(item.blocking, edit.target, edit.action)
                return item.replacing(blocking: refs, openBlockingCount: shifted(
                    item.openBlockingCount, by: refs.count - item.blocking.count))
            }
            return item
        }
    }

    /// The items re-read right after `edit` was written, made to agree with it. GitHub answers the
    /// `blockedBy` / `blocking` links at once but its open counts (`issueDependenciesSummary`) a second
    /// or two later, so a re-read in that gap can pair "no blockers" with "1 open blocker". Links come
    /// from `reread` with the edit laid over (as `applying`); the two counts the edit moves (the
    /// target's open blocked-by, the blocker's open blocking) come from `loaded`, the list before the
    /// write, moved by the edit. An item missing from `loaded` keeps the re-read's counts.
    public static func settled(_ edit: BlockerEdit, reread: [OwnerItem], loaded: [OwnerItem]) -> [OwnerItem] {
        let edited = [edit.target.nodeID, edit.blocker.nodeID]
        let expected = applying(edit, to: loaded.filter { edited.contains($0.nodeID) })
        return applying(edit, to: reread).map { item in
            guard let before = expected.first(where: { $0.nodeID == item.nodeID }) else { return item }
            if item.nodeID == edit.target.nodeID {
                return item.replacing(blockedBy: item.blockedBy, openBlockedByCount: before.openBlockedByCount)
            }
            return item.replacing(blocking: item.blocking, openBlockingCount: before.openBlockingCount)
        }
    }

    // MARK: Helpers

    private static func canTakePart(_ item: OwnerItem) -> Bool { refusal(for: item) == nil }

    private static func refusal(for item: OwnerItem) -> BlockerEditError? {
        if item.kind != .issue { return .notAnIssue(key: item.key) }
        if item.isEpic { return .epic(key: item.key) }
        return nil
    }

    /// Key → the keys it waits on, from every loaded item's `blockedBy` and `blocking`.
    private static func waitGraph(_ items: [OwnerItem]) -> [String: [String]] {
        var waitsOn: [String: [String]] = [:]
        for item in items {
            waitsOn[item.key, default: []] += item.blockedBy.map(\.key)
            for blocked in item.blocking { waitsOn[blocked.key, default: []].append(item.key) }
        }
        return waitsOn
    }

    private static func path(to end: String, cameFrom: [String: String]) -> [String] {
        var chain = [end]
        var current = end
        while let previous = cameFrom[current], previous != current {
            chain.insert(previous, at: 0)
            current = previous
        }
        return chain
    }

    /// A known count moved by `delta`; an unknown one stays unknown.
    private static func shifted(_ count: Int?, by delta: Int) -> Int? {
        count.map { max(0, $0 + delta) }
    }

    private static func patched(_ refs: [OwnerItemRef], _ ref: OwnerItemRef,
                                _ action: BlockerEdit.Action) -> [OwnerItemRef] {
        let without = refs.filter { $0.nodeID != ref.nodeID }
        switch action {
        case .add: return without.count == refs.count ? refs + [ref] : refs
        case .remove: return without
        }
    }
}

private extension OwnerItem {
    func replacing(blockedBy: [OwnerItemRef]? = nil, openBlockedByCount: Int? = nil,
                   blocking: [OwnerItemRef]? = nil, openBlockingCount: Int? = nil) -> OwnerItem {
        OwnerItem(nodeID: nodeID, repo: repo, number: number, kind: kind, title: title, url: url,
                  createdAt: createdAt, updatedAt: updatedAt, isDraft: isDraft, author: author,
                  authorIsBot: authorIsBot, requestedReviewers: requestedReviewers,
                  reviewDecision: reviewDecision, checks: checks, lastCommitAt: lastCommitAt,
                  recentComments: recentComments, blockedBy: blockedBy ?? self.blockedBy,
                  blocking: blocking ?? self.blocking, parent: parent, subIssues: subIssues,
                  closes: closes, matches: matches,
                  openBlockedByCount: blockedBy == nil ? self.openBlockedByCount : openBlockedByCount,
                  openBlockingCount: blocking == nil ? self.openBlockingCount : openBlockingCount)
    }
}
