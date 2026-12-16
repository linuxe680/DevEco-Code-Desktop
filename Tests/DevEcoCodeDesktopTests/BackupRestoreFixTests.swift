import XCTest
@testable import DevEcoCodeDesktop

/// Covers the tenth audit round's lifecycle hardening: `markRunning` may only
/// rescue a `.starting` state (never flip `.failed` back to running), and the
/// data-transfer gate blocks `start()` for the whole restore window.
@MainActor
final class BackupRestoreFixTests: XCTestCase {

    private var savedDefaults: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        savedDefaults = UserDefaults.standard.dictionaryRepresentation()
        UserDefaults.standard.removeObject(forKey: "pendingRestoreBackup")
    }

    override func tearDown() {
        for (key, value) in savedDefaults {
            UserDefaults.standard.set(value, forKey: key)
        }
        super.tearDown()
    }

    /// One lucky 200 must not flip a half-dead process back to "running"
    /// (the P2-6 rule). `markRunning` is internal for this test.
    func testMarkRunningDoesNotReviveFailedState() {
        let server = ServerManager()
        server.state = .failed
        server.markRunning()
        XCTAssertEqual(server.state, .failed, "a failed diagnosis must survive a probe")
    }

    func testMarkRunningPromotesStartingState() {
        let server = ServerManager()
        server.state = .starting
        server.markRunning()
        XCTAssertEqual(server.state, .running)
    }

    /// While the restore flow holds the data-transfer gate, `start()` must
    /// refuse to boot: a launch racing the directory swap would recreate an
    /// empty `deveco-data/` and break the restore.
    func testStartIsBlockedWhileDataTransferInFlight() {
        let server = ServerManager()
        server.beginDataTransfer()
        server.start()
        XCTAssertEqual(
            server.state, .stopped,
            "start() must be a no-op while a restore owns the data directory"
        )
        server.endDataTransfer()
    }

    /// The gate is observable state: begin/end toggle it.
    func testDataTransferGateToggles() {
        let server = ServerManager()
        XCTAssertFalse(server.isRestoringData)
        server.beginDataTransfer()
        XCTAssertTrue(server.isRestoringData)
        server.endDataTransfer()
        XCTAssertFalse(server.isRestoringData)
    }

    /// Overlapping transfers must be balanced: the first one finishing may
    /// not release the gate while the second still owns the data directory.
    func testOverlappingDataTransfersKeepGateHeldUntilAllEnd() {
        let server = ServerManager()
        server.beginDataTransfer()
        server.beginDataTransfer()
        server.endDataTransfer()
        XCTAssertTrue(server.isRestoringData)
        server.endDataTransfer()
        XCTAssertFalse(server.isRestoringData)
    }
}
