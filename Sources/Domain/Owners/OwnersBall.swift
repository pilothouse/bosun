import Foundation

/// Whose move an Owners item is: the viewer's, someone else's, or nobody's.
public enum OwnersBall: String, Sendable, Equatable {
    case you
    case them
    case nobody
}

/// Why the ball is where it is. Each reason belongs to one side (`ball`).
public enum OwnersBallReason: Sendable, Equatable {
    /// A session linked to the item rang the bell for input.
    case sessionNeedsInput
    /// Someone else's pull request asks for the viewer's review; `author` is nil for a deleted account.
    case reviewRequested(author: String?)
    /// The viewer's pull request has failing CI.
    case checksFailing
    /// A reviewer asked for changes on the viewer's pull request.
    case changesRequested
    /// The viewer's pull request is approved and can be merged.
    case approved
    /// The viewer's pull request waits for a review from `reviewers` (may be empty: just "required").
    case awaitingReview(reviewers: [String])
    /// Someone else commented last; the viewer owes `commenter` a reply.
    case replyOwed(commenter: String)
    /// The viewer commented last and waits for an answer.
    case youRepliedLast

    public var ball: OwnersBall {
        switch self {
        case .awaitingReview, .youRepliedLast: return .them
        default: return .you
        }
    }
}

/// The ball for one item: the reason (nil when it is nobody's move) and, when known, since when.
public struct OwnersBallReading: Sendable, Equatable {
    public let reason: OwnersBallReason?
    public let since: Date?

    public init(reason: OwnersBallReason?, since: Date?) {
        self.reason = reason
        self.since = since
    }

    public var ball: OwnersBall { reason?.ball ?? .nobody }

    static let nobody = OwnersBallReading(reason: nil, since: nil)
}

extension OwnersBall {
    /// Only comments this recent count as a conversation still going.
    public static let commentWindow: TimeInterval = 30 * 86_400

    /// Whose move `item` is. First hit wins: a linked session needs input; someone else's pull
    /// request asks for the viewer's review; the viewer's own pull request (red CI, changes
    /// requested, approved, draft = nobody, awaiting review = them); then the last human comment
    /// within `commentWindow` (someone else's = reply owed, the viewer's = them).
    public static func read(_ item: OwnerItem, viewer: String, sessions: [OwnersSessionLink],
                            now: Date) -> OwnersBallReading {
        if sessions.contains(where: { $0.itemKey == item.key && $0.needsYou }) {
            return OwnersBallReading(reason: .sessionNeedsInput, since: nil)
        }
        let isMine = item.author.map { OwnersKeyFormat.same($0, viewer) } ?? false
        if item.kind == .pullRequest, !isMine, isReviewRequested(item, viewer: viewer) {
            return OwnersBallReading(reason: .reviewRequested(author: item.author), since: nil)
        }
        if item.kind == .pullRequest, isMine, let reading = ownPullRequest(item) {
            return reading
        }
        return lastComment(item, viewer: viewer, now: now)
    }

    private static func isReviewRequested(_ item: OwnerItem, viewer: String) -> Bool {
        item.matches.contains(.reviewRequests)
            || item.requestedReviewers.contains { OwnersKeyFormat.same($0, viewer) }
    }

    /// The viewer's own pull request, or nil when none of its states decides (falls to comments).
    private static func ownPullRequest(_ item: OwnerItem) -> OwnersBallReading? {
        if item.checks == .failing { return OwnersBallReading(reason: .checksFailing, since: nil) }
        if item.reviewDecision == .changesRequested {
            return OwnersBallReading(reason: .changesRequested, since: nil)
        }
        if item.reviewDecision == .approved { return OwnersBallReading(reason: .approved, since: nil) }
        if item.isDraft { return .nobody }
        if item.reviewDecision == .reviewRequired || !item.requestedReviewers.isEmpty {
            return OwnersBallReading(reason: .awaitingReview(reviewers: item.requestedReviewers),
                                     since: item.lastCommitAt ?? item.createdAt)
        }
        return nil
    }

    private static func lastComment(_ item: OwnerItem, viewer: String, now: Date) -> OwnersBallReading {
        let human = item.recentComments.filter { !$0.isBot }
        guard let last = human.max(by: { $0.createdAt < $1.createdAt }),
              now.timeIntervalSince(last.createdAt) <= commentWindow else { return .nobody }
        if OwnersKeyFormat.same(last.login, viewer) {
            guard hasOtherHuman(item, comments: human, viewer: viewer) else { return .nobody }
            return OwnersBallReading(reason: .youRepliedLast, since: last.createdAt)
        }
        return OwnersBallReading(reason: .replyOwed(commenter: last.login), since: last.createdAt)
    }

    /// Whether a human other than the viewer takes part: someone else (a deleted account counts)
    /// wrote the item, or commented on it. Without one, the viewer's comments are notes to self and
    /// nobody is waited on.
    private static func hasOtherHuman(_ item: OwnerItem, comments: [OwnerComment], viewer: String) -> Bool {
        let someoneElseWrote = !item.authorIsBot && !(item.author.map { OwnersKeyFormat.same($0, viewer) } ?? false)
        return someoneElseWrote || comments.contains { !OwnersKeyFormat.same($0.login, viewer) }
    }
}
