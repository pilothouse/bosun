import Foundation

/// Where one blocker of a blocked item stands, so the sentence can say where to start.
public enum OwnersBlockerNote: Sendable, Equatable {
    case waitsOnOwner(key: String, owner: String, age: TimeInterval)
    case blockedItself(key: String)
    case yourMove(key: String)
    case ready(key: String)
    /// Not one of the viewer's items, so its state is unknown here.
    case notOnBoard(key: String)

    public var key: String {
        switch self {
        case .waitsOnOwner(let key, _, _), .blockedItself(let key), .yourMove(let key), .ready(let key),
             .notOnBoard(let key):
            return key
        }
    }
}

/// The sentence under a selected card, as data. `text(inRepo:)` writes it the way the sidebar does;
/// a view may style parts of it from the cases instead.
public enum OwnersExplanation: Sendable, Equatable {
    case epic(done: Int, total: Int)
    /// `unlisted`: open blockers GitHub counts that weren't loaded (no note for them).
    case blocked(unlisted: Int, notes: [OwnersBlockerNote])
    case yours(reason: OwnersBallReason, age: TimeInterval)
    case theirs(reason: OwnersBallReason, owner: String, isPersonal: Bool, age: TimeInterval, isStale: Bool)
    case draft(frees: Int)
    case ready(frees: Int)

    /// The explanation for `key`, or nil when it isn't on the board. Blocked comes first (a blocked
    /// item is never your move), then whose move it is, then draft / ready.
    public static func explain(_ key: String, board: OwnersBoard) -> OwnersExplanation? {
        guard let item = board.item(key), let status = board.status(key) else { return nil }
        switch status.state {
        case .epic:
            return .epic(done: item.subIssues?.completed ?? 0, total: item.subIssues?.total ?? 0)
        case .blocked:
            return .blocked(unlisted: status.unlistedBlockers,
                            notes: status.openBlockers.map { note(for: $0.key, board: board) })
        case .waiting, .ready:
            break
        }
        if let reason = status.ball.reason, reason.ball == .you {
            return .yours(reason: reason, age: status.age)
        }
        if let reason = status.ball.reason, reason.ball == .them {
            return .theirs(reason: reason, owner: item.owner,
                           isPersonal: OwnersKeyFormat.same(item.owner, board.viewer),
                           age: status.age, isStale: status.isStale)
        }
        return item.isDraft ? .draft(frees: status.frees) : .ready(frees: status.frees)
    }

    private static func note(for key: String, board: OwnersBoard) -> OwnersBlockerNote {
        guard let blocker = board.item(key), let status = board.status(key) else { return .notOnBoard(key: key) }
        if status.state == .waiting { return .waitsOnOwner(key: key, owner: blocker.owner, age: status.age) }
        if status.state == .blocked { return .blockedItself(key: key) }
        if status.isYourMove { return .yourMove(key: key) }
        return .ready(key: key)
    }

    /// The sentence, with keys shortened for the repo group `context`.
    public func text(inRepo context: String) -> String {
        let short = { (key: String) in OwnersKeyFormat.short(key, inRepo: context) }
        switch self {
        case .epic(let done, let total):
            return "An epic isn't counted on its own. It's done when its sub-issues are: \(done) of \(total) so far."
        case .blocked(let unlisted, let notes):
            return ([Self.held(notes.map { short($0.key) }, unlisted: unlisted)]
                    + notes.map { Self.sentence(for: $0, short: short) }
                    + (unlisted > 0 ? [Self.unlistedSentence(unlisted)] : [])).joined(separator: " ")
        case .yours(let reason, let age):
            return "Yours: \(Self.phrase(reason, age: age))."
        case .theirs(let reason, let owner, let isPersonal, let age, let isStale):
            let whose = isPersonal ? "Theirs" : "\(owner)'s"
            let stale = isStale ? " Past three days, so it shows as stale." : ""
            return "\(whose): \(Self.phrase(reason, age: age)).\(stale)"
        case .draft(let frees):
            return "A draft pull request. Nothing blocks it and nobody waits on it." + Self.freesSentence(frees)
        case .ready(let frees):
            return "Nobody waits on anyone and nothing blocks it, so it's ready to pick up." + Self.freesSentence(frees)
        }
    }

    /// "Held by #1 and #2." / "Held by #1 and 2 more." / "Held by 2 issues."
    private static func held(_ keys: [String], unlisted: Int) -> String {
        if keys.isEmpty { return "Held by \(unlisted) \(unlisted == 1 ? "issue" : "issues")." }
        let more = unlisted > 0 ? ["\(unlisted) more"] : []
        return "Held by \((keys + more).joined(separator: " and "))."
    }

    private static func unlistedSentence(_ count: Int) -> String {
        "GitHub counts \(count) more open \(count == 1 ? "blocker" : "blockers") than were loaded, so check it there."
    }

    private static func sentence(for note: OwnersBlockerNote, short: (String) -> String) -> String {
        switch note {
        case .waitsOnOwner(let key, let owner, let age):
            return "\(short(key)) waits on \(owner) (\(OwnersAge.compact(age))), so this waits too."
        case .blockedItself(let key): return "\(short(key)) is blocked itself, so follow the chain."
        case .yourMove(let key): return "\(short(key)) is your move, so start there."
        case .ready(let key): return "\(short(key)) is ready, so start there."
        case .notOnBoard(let key): return "\(short(key)) isn't one of your items, so check it on GitHub."
        }
    }

    private static func phrase(_ reason: OwnersBallReason, age: TimeInterval) -> String {
        let spelled = OwnersAge.spelled(age)
        switch reason {
        case .sessionNeedsInput: return "a session asks for input"
        case .reviewRequested(let author): return "\(author ?? "someone") requested your review"
        case .checksFailing: return "CI is red"
        case .changesRequested: return "a reviewer requested changes"
        case .approved: return "approved, ready to merge"
        case .awaitingReview(let reviewers):
            return "your pull request waits on \(review(from: reviewers)), \(spelled) so far"
        case .replyOwed(let commenter): return "\(commenter) commented \(spelled) ago, reply owed"
        case .youRepliedLast: return "you replied last, \(spelled) ago"
        }
    }

    private static func review(from reviewers: [String]) -> String {
        switch reviewers.count {
        case 0: return "a review"
        case 1: return "\(reviewers[0])'s review"
        default: return "reviews from \(reviewers.joined(separator: ", "))"
        }
    }

    private static func freesSentence(_ count: Int) -> String {
        count > 0 ? " Closing it frees \(count) \(count == 1 ? "item" : "items")." : ""
    }
}
