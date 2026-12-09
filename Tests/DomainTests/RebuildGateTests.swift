import XCTest
@testable import Domain

/// Contract tests for `RebuildGate` (#124): the rule a panel uses to decide whether a layout pass
/// must tear its views down and build them again. It promises a rebuild the first time, whenever
/// the inputs differ from the ones last built for, and after `invalidate()` — and no rebuild
/// otherwise. Don't edit a contract test to make an implementation pass; if the contract is wrong,
/// flag it.
final class RebuildGateTests: XCTestCase {

    private struct Inputs: Equatable {
        var title: String
        var width: Double
    }

    func testTheFirstCheckRebuilds() {
        var gate = RebuildGate<Inputs>()
        XCTAssertTrue(gate.shouldRebuild(for: Inputs(title: "a", width: 100)))
    }

    func testUnchangedInputsDoNotRebuild() {
        var gate = RebuildGate<Inputs>()
        _ = gate.shouldRebuild(for: Inputs(title: "a", width: 100))
        XCTAssertFalse(gate.shouldRebuild(for: Inputs(title: "a", width: 100)))
        XCTAssertFalse(gate.shouldRebuild(for: Inputs(title: "a", width: 100)))
    }

    func testChangedInputsRebuild() {
        var gate = RebuildGate<Inputs>()
        _ = gate.shouldRebuild(for: Inputs(title: "a", width: 100))
        XCTAssertTrue(gate.shouldRebuild(for: Inputs(title: "b", width: 100)))
        XCTAssertTrue(gate.shouldRebuild(for: Inputs(title: "b", width: 120)))
    }

    func testInputsAreComparedWithTheLastOnesBuiltFor() {
        var gate = RebuildGate<Inputs>()
        _ = gate.shouldRebuild(for: Inputs(title: "a", width: 100))
        _ = gate.shouldRebuild(for: Inputs(title: "b", width: 100))
        XCTAssertTrue(gate.shouldRebuild(for: Inputs(title: "a", width: 100)), "back to an earlier value is still a change")
    }

    func testInvalidateForcesOneRebuildWithUnchangedInputs() {
        var gate = RebuildGate<Inputs>()
        let inputs = Inputs(title: "a", width: 100)
        _ = gate.shouldRebuild(for: inputs)
        gate.invalidate()
        XCTAssertTrue(gate.shouldRebuild(for: inputs))
        XCTAssertFalse(gate.shouldRebuild(for: inputs), "the forced rebuild is consumed")
    }

    func testInvalidateBeforeTheFirstCheckStillRebuildsOnce() {
        var gate = RebuildGate<Inputs>()
        gate.invalidate()
        XCTAssertTrue(gate.shouldRebuild(for: Inputs(title: "a", width: 100)))
        XCTAssertFalse(gate.shouldRebuild(for: Inputs(title: "a", width: 100)))
    }
}
