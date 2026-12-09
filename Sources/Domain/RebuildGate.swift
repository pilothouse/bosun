/// Decides whether a panel's layout pass must tear its views down and build them again (#124).
///
/// Every store change relayouts the whole window, and a panel that rebuilt on each pass paid for
/// changes it doesn't show — and for drawing and committing the recreated views again. A panel
/// describes everything its rebuild reads as an `Equatable` `Inputs` value; the gate answers yes the
/// first time, when the inputs differ from the ones it last built for, or after `invalidate()` (the
/// panel's own state changed — a picker opened, a request finished), and no otherwise.
public struct RebuildGate<Inputs: Equatable> {
    private var builtFor: Inputs?
    private var invalidated = false

    public init() {}

    /// Forces the next check to rebuild, whatever the inputs.
    public mutating func invalidate() {
        invalidated = true
    }

    /// Whether the panel must rebuild for `inputs`. Records them as the inputs built for, and
    /// consumes a pending `invalidate()`.
    public mutating func shouldRebuild(for inputs: Inputs) -> Bool {
        defer {
            builtFor = inputs
            invalidated = false
        }
        return invalidated || builtFor != inputs
    }
}
