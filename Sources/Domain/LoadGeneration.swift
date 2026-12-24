/// Settles overlapping loads of one kind (the item lists, the open item's detail). Each load takes a
/// ticket when it starts, and a newer start supersedes every older ticket — whether it is for another
/// scope or the same one (a Refresh overtaken by a background tick). Only the load holding the
/// current ticket may put its result on screen, save it, or clear the shared task handle: a
/// superseded load that finished late would otherwise write an older snapshot over the newer one, or
/// drop the handle a caller is about to await.
public struct LoadGeneration: Sendable, Equatable {
    private var newest = 0

    public init() {}

    /// Begin a load: the returned ticket supersedes every earlier one.
    public mutating func start() -> Int {
        newest += 1
        return newest
    }

    /// Whether no load has started since the one holding `ticket`.
    public func isCurrent(_ ticket: Int) -> Bool {
        ticket == newest
    }
}
