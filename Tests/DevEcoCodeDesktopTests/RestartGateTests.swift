import XCTest
@testable import DevEcoCodeDesktop

/// A restart owns a token through stop-then-start. A Stop, quit or restore
/// must be able to invalidate a waiting restart so it cannot revive a server
/// the user asked to keep down.
final class RestartGateTests: XCTestCase {
    func testBeginClaimsTheGateAndFinishReleasesIt() {
        var gate = RestartGate()
        let token = gate.begin()
        XCTAssertNotNil(token)
        XCTAssertTrue(gate.inFlight)
        XCTAssertFalse(gate.owns(token! &+ 1))
        XCTAssertTrue(gate.finish(token!))
        XCTAssertFalse(gate.inFlight)
        // Releasing the gate allows the next restart to claim it.
        XCTAssertNotNil(gate.begin())
    }

    func testConcurrentBeginIsRejected() {
        var gate = RestartGate()
        XCTAssertNotNil(gate.begin())
        XCTAssertNil(gate.begin(), "only one restart may own the gate")
    }

    func testCancelInvalidatesTheWaitingRestart() {
        var gate = RestartGate()
        let token = gate.begin()!
        gate.cancel()
        XCTAssertFalse(gate.inFlight)
        XCTAssertFalse(gate.owns(token))
        XCTAssertFalse(gate.finish(token), "a cancelled restart cannot release a newer gate")
        XCTAssertNotNil(gate.begin(), "the gate must be usable again after a cancel")
    }

    func testFinishOnlyWorksForTheCurrentToken() {
        var gate = RestartGate()
        let first = gate.begin()!
        gate.cancel()
        let second = gate.begin()!
        XCTAssertFalse(gate.finish(first))
        XCTAssertTrue(gate.inFlight)
        XCTAssertTrue(gate.finish(second))
    }
}
