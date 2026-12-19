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
    /// Stop can cancel a restart while it is waiting in `stopAndWait`. That
    /// sequence still holds the old token when it returns; `finish` must not
    /// accept it, or a restart the user cancelled would boot a new server.
    func testCancelledRestartCannotReleaseTheGate() {
        var gate = RestartGate()
        let cancelled = gate.begin()!
        gate.cancel()
        XCTAssertFalse(gate.owns(cancelled))
        XCTAssertFalse(gate.finish(cancelled), "a cancelled restart must not release the gate")

        let current = gate.begin()!
        XCTAssertNotEqual(current, cancelled)
        XCTAssertTrue(gate.owns(current))
        XCTAssertFalse(gate.finish(cancelled), "a stale token must not release a newer restart")
        XCTAssertTrue(gate.inFlight)
    }

    func testRestartWaitIgnoresOldRunningState() {
        var wait = RestartWaitState()
        wait.observe(state: .running)
        XCTAssertFalse(wait.isFinished, "an old running process is not the restarted one")
    }

    func testRestartWaitCompletesOnNewRunningState() {
        var wait = RestartWaitState()
        wait.observe(state: .running)
        wait.observe(state: .stopped)
        wait.observe(state: .starting)
        wait.observe(state: .running)
        XCTAssertTrue(wait.isFinished)
    }

    func testRestartWaitCompletesOnFailedState() {
        var wait = RestartWaitState()
        wait.observe(state: .stopped)
        wait.observe(state: .starting)
        wait.observe(state: .failed)
        XCTAssertTrue(wait.isFinished)
    }

    func testRestartWaitIgnoresStaleFailedStateBeforeNewStart() {
        var wait = RestartWaitState()
        wait.observe(state: .failed)
        XCTAssertFalse(
            wait.isFinished,
            "a failure from before the restart must not end the wait"
        )
        wait.observe(state: .stopped)
        wait.observe(state: .starting)
        wait.observe(state: .failed)
        XCTAssertTrue(wait.isFinished)
    }

}
