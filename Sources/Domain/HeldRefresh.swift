import Foundation

/// A timed background refresh that came due while `BackgroundRefreshPolicy` said no (#160): held, not
/// dropped, and run the first time the gate is seen open again — whatever closed it, and whether or not
/// anyone saw it close. Nothing here remembers whether the gate was open before, so a close nobody
/// reported can't make a later opening look like no change. The GitHub auto-refresh and the Owners
/// list both follow it.
public struct HeldRefresh: Equatable, Sendable {
    public private(set) var isHeld = false

    public init() {}

    /// A refresh came due. True: run it now. False: the gate is closed, so it is held for `gateOpened`.
    public mutating func comeDue(gateOpen: Bool) -> Bool {
        isHeld = !gateOpen
        return gateOpen
    }

    /// The gate was seen open (it may have been open all along). True: run the held refresh now. A
    /// held refresh runs once; with nothing held this is a no-op.
    public mutating func gateOpened() -> Bool {
        defer { isHeld = false }
        return isHeld
    }

    /// The refresh stopped for another reason (turned off, signed out, the panel closed): nothing
    /// waits for the gate.
    public mutating func drop() {
        isHeld = false
    }
}
