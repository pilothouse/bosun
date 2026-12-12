import Foundation

/// The Owners filter chips. Ready includes your move; epics only show under All.
public enum OwnersFilter: String, Sendable, Equatable, CaseIterable {
    case all
    case yourMove
    case ready
    case blocked
    case waiting

    public var label: String {
        switch self {
        case .all: return "All"
        case .yourMove: return "Your move"
        case .ready: return "Ready"
        case .blocked: return "Blocked"
        case .waiting: return "Waiting"
        }
    }

    public func matches(_ status: OwnersItemStatus) -> Bool {
        if status.state == .epic { return self == .all }
        switch self {
        case .all: return true
        case .yourMove: return status.isYourMove
        case .ready: return status.state == .ready
        case .blocked: return status.state == .blocked
        case .waiting: return status.state == .waiting
        }
    }
}

/// One part of an owner's counts line, e.g. `2 ready`.
public struct OwnersCountPart: Sendable, Equatable {
    public let count: Int
    public let word: String

    public init(count: Int, word: String) {
        self.count = count
        self.word = word
    }
}

/// How many items match each chip. Epics never count: they are done through their sub-issues.
public struct OwnersCounts: Sendable, Equatable {
    public let all: Int
    public let yourMove: Int
    public let ready: Int
    public let blocked: Int
    public let waiting: Int

    public init(_ statuses: [OwnersItemStatus]) {
        let counted = statuses.filter { $0.state != .epic }
        all = counted.count
        yourMove = counted.filter(\.isYourMove).count
        ready = counted.filter { $0.state == .ready }.count
        blocked = counted.filter { $0.state == .blocked }.count
        waiting = counted.filter { $0.state == .waiting }.count
    }

    public func count(for filter: OwnersFilter) -> Int {
        switch filter {
        case .all: return all
        case .yourMove: return yourMove
        case .ready: return ready
        case .blocked: return blocked
        case .waiting: return waiting
        }
    }

    /// An owner's ball: yours while anything is your move, theirs while anything waits, else nobody's.
    public var ball: OwnersBall {
        if yourMove > 0 { return .you }
        if waiting > 0 { return .them }
        return .nobody
    }

    /// The owner row's counts line: ready, blocked, waiting, leaving out zeros.
    public var summaryParts: [OwnersCountPart] {
        [OwnersCountPart(count: ready, word: "ready"),
         OwnersCountPart(count: blocked, word: "blocked"),
         OwnersCountPart(count: waiting, word: "waiting")].filter { $0.count > 0 }
    }

    /// `2 ready · 1 waiting`, or `nothing open`.
    public var summary: String {
        let parts = summaryParts.map { "\($0.count) \($0.word)" }
        return parts.isEmpty ? "nothing open" : parts.joined(separator: " · ")
    }
}
