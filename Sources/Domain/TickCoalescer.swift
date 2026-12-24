/// Turns the terminal engine's wakeups into main-queue ticks (#157).
///
/// The engine asks its host to wake up, from any thread, once per message it queues: a drawn frame, a
/// bell, a title. One queued tick per wakeup meant N streaming terminals at display rate sent N × 120
/// blocks a second through the main queue, most of them finding nothing left to drain. A queued tick
/// drains every message sent before it runs, so at most one needs to wait. The tick re-opens the gate
/// *before* it drains: a wakeup that lands mid-drain queues the next tick, so no message is stranded
/// (a lost wakeup is a frozen terminal). Not thread-safe by itself; the host keeps it under a lock.
public struct TickCoalescer: Sendable {
    private var queued = false

    public init() {}

    /// A wakeup arrived. Whether the caller must queue a tick: only when none is waiting.
    public mutating func wake() -> Bool {
        defer { queued = true }
        return !queued
    }

    /// The queued tick is about to drain: from now on a wakeup must queue another.
    public mutating func willTick() {
        queued = false
    }
}
