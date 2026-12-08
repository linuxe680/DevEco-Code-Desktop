import XCTest
@testable import DevEcoCodeDesktop

/// Covers the launch-time deveco CLI preflight that drives the "install the
/// CLI" prompt: the availability state, the injected resolver, and the
/// `needsCLISetup` decision the setup card is gated on.
@MainActor
final class ServerManagerCLITests: XCTestCase {
    private func waitUntil(
        timeout: TimeInterval = 2,
        _ predicate: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testNeedsCLISetupTruthTable() {
        let server = ServerManager()
        // Unknown preflight + no failed start: no prompt yet.
        XCTAssertFalse(server.needsCLISetup)

        server.setCLIAvailabilityForTesting(.missing)
        XCTAssertTrue(server.needsCLISetup, "a missing CLI must prompt the user")

        server.setCLIAvailabilityForTesting(.installed(URL(fileURLWithPath: "/opt/bin/deveco")))
        XCTAssertFalse(server.needsCLISetup, "an installed CLI clears the prompt")
    }

    func testNeedsCLISetupSuppressedWhileServerRunning() {
        let server = ServerManager()
        server.setCLIAvailabilityForTesting(.missing)
        XCTAssertTrue(server.needsCLISetup)

        // An adopted keep-alive server is alive even if a fresh PATH lookup
        // failed; the prompt must not cover a working session.
        server.state = .running
        XCTAssertFalse(server.needsCLISetup)

        // Once it fails, the prompt is valid again.
        server.state = .failed
        XCTAssertTrue(server.needsCLISetup)
    }

    func testCheckCLIInstallationMarksMissing() async {
        let server = ServerManager()
        server.checkCLIInstallation(resolve: { nil })
        await waitUntil { if case .missing = server.cliAvailability { return true }; return false }
        XCTAssertEqual(server.cliAvailability, .missing)
        XCTAssertTrue(server.needsCLISetup)
    }

    func testCheckCLIInstallationMarksInstalled() async {
        let expected = URL(fileURLWithPath: "/opt/homebrew/bin/deveco")
        let server = ServerManager()
        server.checkCLIInstallation(resolve: { expected })
        await waitUntil { if case .installed = server.cliAvailability { return true }; return false }
        XCTAssertEqual(server.cliAvailability, .installed(expected))
        XCTAssertFalse(server.needsCLISetup)
    }

    /// A second preflight while one is in flight must not spawn a competing
    /// resolution; the final state still resolves.
    func testConcurrentChecksResolveOnce() async {
        let server = ServerManager()
        server.checkCLIInstallation(resolve: { nil })
        server.checkCLIInstallation(resolve: { URL(fileURLWithPath: "/other/deveco") })
        await waitUntil { if case .missing = server.cliAvailability { return true }; return false }
        // The first (nil) resolution wins because the second call is ignored
        // while in flight — the state must be a settled value, not `.unknown`.
        XCTAssertEqual(server.cliAvailability, .missing)
    }
}
