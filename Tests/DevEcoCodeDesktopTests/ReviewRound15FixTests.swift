import XCTest
@testable import DevEcoCodeDesktop

/// Regression coverage for the review fixes: server-switch state cleanup,
/// fallback polling after stream retry, busy status polling, and the strict
/// DevEco authorization-host allowlist.
@MainActor
final class ReviewRound15FixTests: XCTestCase {
    private func event(_ json: String) throws -> DevEvent {
        try JSONDecoder.deveco.decode(DevEvent.self, from: Data(json.utf8))
    }

    func testConnectToDifferentServerClearsDeletedTombstones() {
        let store = SessionStore()
        store.connect(baseURL: URL(string: "http://127.0.0.1:4096")!)
        store.markSessionDeletedForTesting("ses_restored")
        XCTAssertTrue(store.isSessionDeletedForTesting("ses_restored"))

        store.connect(baseURL: URL(string: "http://127.0.0.1:4097")!)

        XCTAssertFalse(
            store.isSessionDeletedForTesting("ses_restored"),
            "switching servers must not hide a restored session with the same id"
        )
    }

    func testBusyStatusStartsFallbackPollingForSelectedSession() throws {
        let store = SessionStore()
        store.sessions = [Session(id: "s1", title: "S", directory: nil, time: nil, revert: nil)]
        store.selectedSessionID = "s1"
        store.connect(baseURL: URL(string: "http://127.0.0.1:4096")!)

        XCTAssertFalse(
            store.perSessionRuntimeKeysForTesting()["pollTasks"]?.contains("s1") ?? true
        )
        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s1","status":{"type":"busy"}}}"#
        ))

        XCTAssertTrue(
            store.perSessionRuntimeKeysForTesting()["pollTasks"]?.contains("s1") ?? false,
            "a session.status busy event must arm fallback polling so a lost idle can self-heal"
        )
    }

    func testRetryStreamConnectionRestartsFallbackPollingForSelectedBusySession() throws {
        let store = SessionStore()
        store.sessions = [Session(id: "s1", title: "S", directory: nil, time: nil, revert: nil)]
        store.selectedSessionID = "s1"
        store.currentServerBaseURLProvider = {
            URL(string: "http://127.0.0.1:4101")!
        }
        store.connect(baseURL: URL(string: "http://127.0.0.1:4097")!)
        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s1","status":{"type":"busy"}}}"#
        ))
        XCTAssertTrue(
            store.perSessionRuntimeKeysForTesting()["pollTasks"]?.contains("s1") ?? false
        )

        store.retryStreamConnection()

        XCTAssertTrue(
            store.perSessionRuntimeKeysForTesting()["pollTasks"]?.contains("s1") ?? false,
            "manual retry clears poll tasks; the selected active session must be re-armed"
        )
    }

    func testAuthorizationURLOnlyAcceptsOfficialDevEcoHosts() {
        XCTAssertEqual(
            ProviderAuthService.authorizationURLForTesting(
                from: "Open https://cn.devecostudio.huawei.com/oauth/authorize?state=abc to sign in"
            )?.host,
            "cn.devecostudio.huawei.com"
        )
        XCTAssertEqual(
            ProviderAuthService.authorizationURLForTesting(
                from: "https://devecostudio.huawei.com/login"
            )?.host,
            "devecostudio.huawei.com"
        )
        XCTAssertNil(
            ProviderAuthService.authorizationURLForTesting(
                from: "https://devecostudio.attacker.example/login"
            )
        )
        XCTAssertNil(
            ProviderAuthService.authorizationURLForTesting(
                from: "https://devecostudio.huawei.com.attacker.example/login"
            )
        )
        XCTAssertNil(
            ProviderAuthService.authorizationURLForTesting(
                from: "https://evil-devecostudio.huawei.com/login"
            )
        )
    }
}
