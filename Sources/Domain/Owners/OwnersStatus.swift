import Foundation

/// Where an Owners item stands. An epic is tracked through its sub-issues; any other item is blocked
/// while an open blocker remains, waiting while the ball is on them, and ready otherwise.
public enum OwnersState: String, Sendable, Equatable {
    case epic
    case blocked
    case waiting
    case ready
}

/// Everything the Owners rules derive about one item at a moment.
public struct OwnersItemStatus: Sendable, Equatable {
    public let key: String
    public let ball: OwnersBallReading
    public let state: OwnersState
    /// The blockers still open, in GitHub's order (the first one hosts the fold).
    public let openBlockers: [OwnerItemRef]
    /// How many blockers are open: GitHub's count when the loaded list fell short of it.
    public let openBlockerCount: Int
    /// How many open items this one blocks: closing it frees them.
    public let frees: Int
    /// How long it has sat as it is: since the ball last moved when known, else since its last update.
    public let age: TimeInterval

    public init(key: String, ball: OwnersBallReading, state: OwnersState, openBlockers: [OwnerItemRef],
                frees: Int, age: TimeInterval, openBlockerCount: Int? = nil) {
        self.key = key
        self.ball = ball
        self.state = state
        self.openBlockers = openBlockers
        self.openBlockerCount = max(openBlockers.count, openBlockerCount ?? 0)
        self.frees = frees
        self.age = age
    }

    /// Ready with the ball on the viewer. A blocked item is never your move.
    public var isYourMove: Bool { state == .ready && ball.ball == .you }

    /// Sort weight: your move 0, ready 1, epic 2, waiting 3, blocked 4.
    public var rank: Int {
        if isYourMove { return 0 }
        switch state {
        case .ready: return 1
        case .epic: return 2
        case .waiting: return 3
        case .blocked: return 4
        }
    }

    /// Open blockers GitHub counts that aren't in `openBlockers` (the loaded list was cut short).
    public var unlistedBlockers: Int { openBlockerCount - openBlockers.count }

    /// Waiting this long reads as stale.
    public var isStale: Bool { age >= OwnersStatus.staleAfter }
}

/// One pill on an Owners card. `blockedBy` holds the loaded blockers' full keys and how many more
/// GitHub counts; `label(inRepo:)` shortens the keys for the repo group the card sits in.
public enum OwnersPill: Sendable, Equatable {
    case blockedBy([String], more: Int)
    case yourMove
    case waiting(age: TimeInterval, isStale: Bool)
    case epic(done: Int, total: Int)
    case draft
    case ready
    case frees(Int)

    public func label(inRepo context: String) -> String {
        switch self {
        case .blockedBy(let keys, let more):
            let listed = keys.map { OwnersKeyFormat.short($0, inRepo: context) }.joined(separator: ", ")
            if more == 0 { return "blocked by " + listed }
            if keys.isEmpty { return "blocked by \(more) \(more == 1 ? "issue" : "issues")" }
            return "blocked by \(listed) and \(more) more"
        case .yourMove: return "your move"
        case .waiting(let age, _): return "waiting \(OwnersAge.compact(age))"
        case .epic(let done, let total): return "\(done)/\(total) done"
        case .draft: return "draft"
        case .ready: return "ready"
        case .frees(let count): return "frees \(count)"
        }
    }
}

public enum OwnersStatus {
    /// Waiting at least this long shows the stale pill.
    public static let staleAfter: TimeInterval = 3 * 86_400

    /// The item's status at `now`. Pure per item: blockers and blocked items come from its own refs,
    /// so the result doesn't depend on what else is on the board.
    public static func status(of item: OwnerItem, viewer: String, sessions: [OwnersSessionLink],
                              now: Date) -> OwnersItemStatus {
        let ball = OwnersBall.read(item, viewer: viewer, sessions: sessions, now: now)
        let openBlockers = item.blockedBy.filter(\.isOpen)
        let openBlockerCount = max(openBlockers.count, item.openBlockedByCount ?? 0)
        let state: OwnersState
        if item.isEpic {
            state = .epic
        } else if openBlockerCount > 0 {
            state = .blocked
        } else if ball.ball == .them {
            state = .waiting
        } else {
            state = .ready
        }
        let age = max(0, now.timeIntervalSince(ball.since ?? item.updatedAt))
        let frees = max(item.blocking.filter(\.isOpen).count, item.openBlockingCount ?? 0)
        return OwnersItemStatus(key: item.key, ball: ball, state: state, openBlockers: openBlockers,
                                frees: frees, age: age, openBlockerCount: openBlockerCount)
    }

    /// The card's pills: one state pill (blocked > your move > waiting > epic > draft > ready), then
    /// "frees N" when closing it would free anything.
    public static func pills(for item: OwnerItem, status: OwnersItemStatus) -> [OwnersPill] {
        var pills = [statePill(for: item, status: status)]
        if status.frees > 0 { pills.append(.frees(status.frees)) }
        return pills
    }

    private static func statePill(for item: OwnerItem, status: OwnersItemStatus) -> OwnersPill {
        if status.state == .blocked {
            return .blockedBy(status.openBlockers.map(\.key), more: status.unlistedBlockers)
        }
        if status.isYourMove { return .yourMove }
        if status.state == .waiting { return .waiting(age: status.age, isStale: status.isStale) }
        if status.state == .epic, let summary = item.subIssues {
            return .epic(done: summary.completed, total: summary.total)
        }
        return item.isDraft ? .draft : .ready
    }

    /// Board order: lower rank first; then what frees more; then what has sat longer; then by key so
    /// the order never depends on how the items arrived.
    public static func ranksBefore(_ lhs: OwnersItemStatus, _ rhs: OwnersItemStatus) -> Bool {
        if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
        if lhs.frees != rhs.frees { return lhs.frees > rhs.frees }
        if lhs.age != rhs.age { return lhs.age > rhs.age }
        return lhs.key < rhs.key
    }
}
