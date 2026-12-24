import Foundation

/// How long what `git` said about a folder holds before it is asked again (#160). Every prompt asks for
/// the pane's branch link, so the reader remembers its answers. The branch needs no lifetime: it is read
/// again whenever the checkout's HEAD file changes, which a `stat` per prompt notices. The `origin`
/// remote and "this folder isn't a checkout" have no such file to watch, so they expire instead: a
/// `git remote add origin` or a `git init` shows up within `lifetime`.
public enum GitReadPolicy {
    /// How long an origin, or a "not a checkout", holds.
    public static let lifetime: TimeInterval = 180

    /// Whether an answer read at `readAt` still holds at `now`. A clock that went backwards reads as
    /// stale, so a changed clock costs one more read rather than a stuck answer.
    public static func isFresh(readAt: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(readAt)
        return age >= 0 && age < lifetime
    }
}
