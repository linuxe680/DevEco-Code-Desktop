import XCTest
@testable import DevEcoCodeDesktop

/// The cold-start plan is built off the main actor, so it is a plain function
/// of settings, the filesystem and an injectable resolver. These tests pin
/// down its three outcomes and the paths it hands to the spawn step.
final class StartupPathTests: XCTestCase {
    private var supportDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        supportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevEcoStartupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let supportDirectory {
            try? FileManager.default.removeItem(at: supportDirectory)
        }
        try super.tearDownWithError()
    }

    func testMissingBinaryFailsBeforeTouchingTheFilesystem() {
        let project = URL(fileURLWithPath: "/tmp/project")
        let outcome = ServerManager.prepareStartupPlan(
            projectDirectory: project,
            supportDirectory: supportDirectory,
            resolveExecutable: { nil }
        )
        guard case .devecoMissing = outcome else {
            return XCTFail("expected .devecoMissing, got \(outcome)")
        }
        // The log/data directory must not be created for a launch that cannot
        // happen; otherwise a failed start still leaves state behind.
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: supportDirectory.appendingPathComponent("deveco-data").path
        ))
    }

    func testReadyPlanCarriesPortEnvironmentAndLogLocation() throws {
        let project = URL(fileURLWithPath: "/tmp/project-alpha")
        let executable = URL(fileURLWithPath: "/tmp/deveco/bin/deveco")
        let outcome = ServerManager.prepareStartupPlan(
            projectDirectory: project,
            supportDirectory: supportDirectory,
            resolveExecutable: { executable }
        )
        guard case .ready(let plan) = outcome else {
            return XCTFail("expected .ready, got \(outcome)")
        }

        XCTAssertEqual(plan.executable, executable)
        XCTAssertGreaterThanOrEqual(plan.port, 1024)
        // The chosen port must still be bindable right after the plan is built.
        XCTAssertEqual(ServerManager.firstFreePort(from: plan.port), plan.port)

        XCTAssertEqual(plan.environment["PWD"], project.path)
        XCTAssertEqual(
            plan.environment["XDG_DATA_HOME"],
            supportDirectory.appendingPathComponent("deveco-data").path
        )
        // The CLI's own directory leads PATH so `#!/usr/bin/env node` finds it.
        XCTAssertTrue((plan.environment["PATH"] ?? "").hasPrefix("/tmp/deveco/bin:"))

        XCTAssertEqual(plan.logURL.lastPathComponent, "server.log")
        XCTAssertEqual(plan.logURL.deletingLastPathComponent().standardizedFileURL,
                       supportDirectory.standardizedFileURL)
        // Preparing a plan is side-effect free: the log and data directory are
        // only created in launchServer, after the plan has passed the
        // generation check. A cancelled plan must not truncate a newer run's
        // log or leave directories behind.
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.logURL.path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: supportDirectory.appendingPathComponent("deveco-data").path
        ))
        XCTAssertEqual(
            plan.dataDirectory.standardizedFileURL,
            supportDirectory.appendingPathComponent("deveco-data", isDirectory: true).standardizedFileURL
        )
    }

    /// Re-planning (a stop/start or a project switch) must not fail just
    /// because the data and log locations already exist.
    func testPlanIsRepeatable() throws {
        let project = URL(fileURLWithPath: "/tmp/project-beta")
        let executable = URL(fileURLWithPath: "/tmp/deveco/bin/deveco")
        let make: () -> ServerManager.StartupOutcome = {
            ServerManager.prepareStartupPlan(
                projectDirectory: project,
                supportDirectory: self.supportDirectory,
                resolveExecutable: { executable }
            )
        }
        guard case .ready(let first) = make() else { return XCTFail("first plan failed") }
        guard case .ready(let second) = make() else { return XCTFail("second plan failed") }
        XCTAssertEqual(first.logURL, second.logURL)
        XCTAssertEqual(first.environment["PWD"], second.environment["PWD"])
    }

    /// nvm directories start with `v`, not `node-v`. A lexicographic sort also
    /// put v9 ahead of v20, so both the prefix and the ordering need fixing.
    func testVersionedBinaryCandidatesPreferHighestNode() throws {
        let home = supportDirectory.path
        let nvm = home + "/.nvm/versions/node"
        for version in ["v9.11.0", "v20.11.0", "v18.20.0"] {
            let bin = nvm + "/\(version)/bin"
            try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: bin + "/node", contents: nil)
        }
        let opt = home + "/opt/node-v22.0.0/bin"
        try FileManager.default.createDirectory(atPath: opt, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: opt + "/node", contents: nil)

        let candidates = ServerManager.versionedBinaryCandidates(
            home: home, binary: "node", optPrefix: "node-v", nvmPrefix: "v"
        )
        XCTAssertEqual(candidates.prefix(2), [
            opt + "/node",
            nvm + "/v20.11.0/bin/node",
        ])
    }

    /// fnm nests each installation under `installation/bin`; the candidate
    /// generator must not assume nvm's flat `bin` layout for every manager.
    func testVersionedBinaryCandidatesHandleFnmLayout() throws {
        let home = supportDirectory.path
        let bin = home + "/.fnm/node-versions/v20.11.0/installation/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: bin + "/deveco", contents: nil)

        let candidates = ServerManager.versionedBinaryCandidates(
            home: home, binary: "deveco", optPrefix: "node-v", nvmPrefix: "v"
        )
        XCTAssertEqual(candidates, [bin + "/deveco"])
    }

    /// The support directory is resolved once and reused; every log chunk and
    /// launch-path lookup goes through it.
    func testSupportDirectoryIsStableAndExists() {
        let first = SupportPaths.applicationSupportDirectory
        let second = SupportPaths.applicationSupportDirectory
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.lastPathComponent, "DevEcoCodeDesktop")
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    /// `ContentView` seeds `SessionStore.availableModels` from `allModelIDs`
    /// instead of rebuilding the Set on every provider update, so the two
    /// published values must stay in lockstep.
    @MainActor
    func testAllModelIDsTracksTheChoiceList() {
        let store = ProviderStore()
        XCTAssertTrue(store.allModelIDs.isEmpty)

        store.providers = [
            ProviderEntry(
                id: "p1",
                name: "Provider One",
                npm: "@ai-sdk/openai-compatible",
                rawOptions: [:],
                rawModels: [:],
                models: [
                    ModelEntry(id: "m1", name: "Model One", reasoning: false, context: 0, output: 0, variants: []),
                    ModelEntry(id: "m2", name: "Model Two", reasoning: true, context: 0, output: 0, variants: []),
                ]
            )
        ]

        XCTAssertEqual(store.allModelIDs, ["p1/m1", "p1/m2"])
        XCTAssertEqual(store.allModelIDs, Set(store.allModelChoices.map(\.id)))

        // A provider update must refresh both, not leave the ids stale.
        store.providers = []
        XCTAssertTrue(store.allModelIDs.isEmpty)
        XCTAssertTrue(store.allModelChoices.isEmpty)
    }
}
