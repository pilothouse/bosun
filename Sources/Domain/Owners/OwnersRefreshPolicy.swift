import Foundation

/// When the Owners list refetches. The searches are cheap, so it refreshes every five minutes while
/// shown, but a background refresh never digs below `RefreshPlanner.safetyFloor` (interactive
/// actions keep their headroom). A forced refresh (the titlebar ⟳) skips both checks and is only
/// stopped when the budget is spent and its window hasn't reset.
public enum OwnersRefreshPolicy {
    /// How long a fetched list stays fresh.
    public static let interval: TimeInterval = 300

    public static func isDue(now: Date, fetchedAt: Date?, force: Bool, rateLimit: RateLimit?) -> Bool {
        let windowOpen = rateLimit.map { now < $0.resetAt } ?? false
        if force {
            return !(windowOpen && (rateLimit?.isExhausted ?? false))
        }
        if windowOpen, let rateLimit, rateLimit.remaining < RefreshPlanner.safetyFloor { return false }
        guard let fetchedAt else { return true }
        return now.timeIntervalSince(fetchedAt) >= interval
    }
}
