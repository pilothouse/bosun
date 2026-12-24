import Foundation

/// The pure scheduling policy behind opt-in background refresh (#97). Given the clock, when each
/// unit was last refreshed, which units currently make sense, and the last-seen rate-limit budget,
/// it decides *which single unit* to refresh next — or nothing. This is the "if" Domain owns: the
/// App-layer timer just fires a fixed short tick and asks this rule what (if anything) to do, so the
/// "gradual, never spam" behaviour lives in one deterministic, unit-tested place instead of the
/// timer callback.
///
/// The rule: refresh at most one unit per tick, round-robin (oldest-due-first) over the applicable
/// units, gated by a per-unit staleness `interval`; skip a unit while the rate-limit budget it spends
/// is below a safety floor and its window hasn't reset yet. Deterministic — `now`, `lastRefreshed`,
/// and the budgets are all inputs, so there's no hidden clock.
public enum RefreshPlanner {
    /// The refreshable scopes, round-robined one per tick. `orgList` is the org/repo panel (one
    /// bounded fetch that refreshes every org's open counts); `currentItems` is the open scope's
    /// PRs/issues. `String`-backed + `CaseIterable` so the App layer can key `lastRefreshed` by it
    /// and the tie-break order is stable.
    public enum Unit: String, Sendable, Equatable, CaseIterable {
        case orgList
        case currentItems
    }

    /// The shortest gap between two ticks of the App-layer timer. Deliberately shorter than any
    /// staleness interval so both units can be served within one window — they stagger across ticks
    /// (one per tick) rather than all firing at once. The timer otherwise sleeps until
    /// `nextFireDate`.
    public static let tickCadence: TimeInterval = 60

    /// Pause auto-refresh once fewer than this many calls remain in the budget, so an interactive
    /// action (a manual refresh, opening a repo) still has headroom.
    public static let safetyFloor = 100

    /// The rate-limit budget a unit's refresh spends. Both are GraphQL: `orgList` pages the orgs
    /// and the viewer's repos (plus one REST `/user` call, too small to gate on), and `currentItems`
    /// fetches the open scope's issues/PRs (`itemFingerprints` / `itemsByID`).
    public static func budget(for unit: Unit) -> RateLimitResource {
        switch unit {
        case .orgList, .currentItems: return .graphql
        }
    }

    /// When the timer should tick next (#160): the moment the first applicable unit goes stale, but no
    /// sooner than `tickCadence` from `now` — so a unit a tick couldn't refresh (budget paused, a
    /// manual refresh running) is retried a cadence later, not in a loop. At the default 15-minute
    /// interval that is two ticks per window, not fifteen. `nil` when nothing is applicable.
    public static func nextFireDate(now: Date, interval: TimeInterval, lastRefreshed: [Unit: Date],
                                    applicable: [Unit]) -> Date? {
        let dueDates = applicable.map { (lastRefreshed[$0] ?? .distantPast).addingTimeInterval(interval) }
        guard let earliest = dueDates.min() else { return nil }
        return Swift.max(earliest, now.addingTimeInterval(tickCadence))
    }

    /// The unit to refresh at `now`, or `nil` when nothing is due or the budget is too low.
    ///
    /// - `interval`: how long a unit stays fresh before it's due again.
    /// - `lastRefreshed`: when each unit was last fetched; a missing entry counts as never (due now).
    /// - `applicable`: the units that currently make sense (e.g. `currentItems` only when a scope is open).
    /// - `rateLimit`: the last-seen budget, or `nil` when none has been observed yet (treated as available).
    ///   It gates every unit; `next(…budgets:…)` checks each unit against the budget it spends instead.
    public static func next(
        now: Date,
        interval: TimeInterval,
        lastRefreshed: [Unit: Date],
        applicable: [Unit],
        rateLimit: RateLimit?,
        safetyFloor: Int = RefreshPlanner.safetyFloor
    ) -> Unit? {
        oldestDue(now: now, interval: interval, lastRefreshed: lastRefreshed, applicable: applicable,
                  safetyFloor: safetyFloor, snapshot: { _ in rateLimit })
    }

    /// The unit to refresh at `now`, checking each unit against the budget it spends
    /// (`budget(for:)`) in `budgets`, one snapshot per GitHub budget. A unit whose budget is below
    /// the floor before its reset is skipped; a budget no response has reported yet counts as
    /// available. Otherwise the same rule as `next(…rateLimit:…)`.
    public static func next(
        now: Date,
        interval: TimeInterval,
        lastRefreshed: [Unit: Date],
        applicable: [Unit],
        budgets: RateLimitBudgets,
        safetyFloor: Int = RefreshPlanner.safetyFloor
    ) -> Unit? {
        oldestDue(now: now, interval: interval, lastRefreshed: lastRefreshed, applicable: applicable,
                  safetyFloor: safetyFloor, snapshot: { budgets.snapshot(for: budget(for: $0)) })
    }

    /// The shared rule behind both `next` variants. `snapshot` gives the budget reading a unit's
    /// refresh would spend from.
    private static func oldestDue(
        now: Date,
        interval: TimeInterval,
        lastRefreshed: [Unit: Date],
        applicable: [Unit],
        safetyFloor: Int,
        snapshot: (Unit) -> RateLimit?
    ) -> Unit? {
        // The oldest due unit wins (never-refreshed = infinitely old); ties resolve by `allCases`
        // order for determinism. Iterating `allCases` (not `applicable`) keeps that tie-break stable
        // regardless of the caller's argument order.
        var best: Unit?
        var bestStamp = Date.distantFuture
        for unit in Unit.allCases where applicable.contains(unit) {
            if isPaused(snapshot(unit), now: now, safetyFloor: safetyFloor) { continue }
            let last = lastRefreshed[unit] ?? .distantPast
            guard now.timeIntervalSince(last) >= interval else { continue }   // still fresh
            if last < bestStamp {
                best = unit
                bestStamp = last
            }
        }
        return best
    }

    /// Proactive throttle: pause while the budget is low and the window hasn't reset yet. Once
    /// `now >= resetAt` GitHub has refilled the budget, so a stale low snapshot no longer blocks —
    /// the next successful fetch will replace it with a healthy one. Unknown (nil) is available.
    private static func isPaused(_ rateLimit: RateLimit?, now: Date, safetyFloor: Int) -> Bool {
        guard let rateLimit else { return false }
        return rateLimit.remaining < safetyFloor && now < rateLimit.resetAt
    }
}
