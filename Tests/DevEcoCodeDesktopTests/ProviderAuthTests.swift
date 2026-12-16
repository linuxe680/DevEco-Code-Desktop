import XCTest
@testable import DevEcoCodeDesktop

final class ProviderAuthTests: XCTestCase {
    @MainActor
    func testDrainFinalOutputReadsTrailingChunk() async throws {
        let pipe = Pipe()
        let outputBox = ProviderAuthService.OutputBox()
        let reachedEOF = ProviderAuthService.OutputBox.EOFFlag()
        let handle = pipe.fileHandleForReading
        let final = Data("final error line\n".utf8)
        Task.detached {
            try? await Task.sleep(nanoseconds: 30_000_000)
            pipe.fileHandleForWriting.write(final)
            try? pipe.fileHandleForWriting.close()
            reachedEOF.set()
        }

        await ProviderAuthService.drainFinalOutput(
            handle: handle,
            reachedEOF: reachedEOF,
            append: { _ = outputBox.append($0) }
        )
        XCTAssertEqual(outputBox.text, "final error line\n")
    }

    @MainActor
    func testDrainFinalOutputReadsPromptExitTail() async throws {
        let pipe = Pipe()
        let outputBox = ProviderAuthService.OutputBox()
        let reachedEOF = ProviderAuthService.OutputBox.EOFFlag()
        let handle = pipe.fileHandleForReading
        let final = Data("login failed\n".utf8)
        Task.detached {
            try? await Task.sleep(nanoseconds: 30_000_000)
            pipe.fileHandleForWriting.write(final)
            try? pipe.fileHandleForWriting.close()
        }

        await ProviderAuthService.drainFinalOutput(
            handle: handle,
            reachedEOF: reachedEOF,
            append: { _ = outputBox.append($0) }
        )
        XCTAssertEqual(outputBox.text, "login failed\n")
    }

    func testCredentialFileIsDetectedAtConfiguredXDGDataHome() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("deveco-auth-test-\(UUID().uuidString)", isDirectory: true)
        let devecoDir = root.appendingPathComponent("deveco", isDirectory: true)
        try FileManager.default.createDirectory(at: devecoDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("[{\"id\":\"deveco\"}]".utf8).write(to: devecoDir.appendingPathComponent("auth.json"))

        let previous = ProcessInfo.processInfo.environment["XDG_DATA_HOME"]
        setenv("XDG_DATA_HOME", root.path, 1)
        defer {
            if let previous {
                setenv("XDG_DATA_HOME", previous, 1)
            } else {
                unsetenv("XDG_DATA_HOME")
            }
        }

        XCTAssertTrue(ProviderAuthService.hasDevecoCredential())
    }

    func testEmptyCredentialFileIsNotTreatedAsSignedIn() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("deveco-auth-test-\(UUID().uuidString)", isDirectory: true)
        let devecoDir = root.appendingPathComponent("deveco", isDirectory: true)
        try FileManager.default.createDirectory(at: devecoDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("[]".utf8).write(to: devecoDir.appendingPathComponent("auth.json"))

        let previous = ProcessInfo.processInfo.environment["XDG_DATA_HOME"]
        setenv("XDG_DATA_HOME", root.path, 1)
        defer {
            if let previous {
                setenv("XDG_DATA_HOME", previous, 1)
            } else {
                unsetenv("XDG_DATA_HOME")
            }
        }

        XCTAssertFalse(ProviderAuthService.hasDevecoCredential())
    }

    func testCatalogProviderBuildsModelChoices() {
        let provider = CatalogProvider(
            id: "deveco",
            name: "DevEco Code",
            source: "config",
            env: [],
            models: [
                "DeepSeek-V4.1-Flash-1017": .object([
                    "name": .string("DeepSeek-V4.1-Flash-1017"),
                    "limit": .object(["context": .number(1_048_576)]),
                    "variants": .object(["high": .object([:])]),
                ])
            ]
        )

        XCTAssertEqual(provider.modelChoices(), [
            ModelChoice(
                id: "deveco/DeepSeek-V4.1-Flash-1017",
                provider: "deveco",
                name: "DeepSeek-V4.1-Flash-1017",
                contextWindow: 1_048_576,
                reasoning: true
            )
        ])
    }

    func testCatalogHuaweiModelsAreHiddenUntilSignedIn() {
        let provider = CatalogProvider(
            id: "deveco",
            name: "DevEco Code",
            source: "config",
            env: [],
            models: [
                "DeepSeek-V4.1-Flash-1017": .object([
                    "name": .string("DeepSeek-V4.1-Flash-1017"),
                    "limit": .object(["context": .number(1_048_576)]),
                    "variants": .object(["high": .object([:])]),
                ])
            ]
        )

        XCTAssertTrue(ProviderStore.devecoCatalogModelChoices(
            catalog: [provider],
            hasCredential: false
        ).isEmpty)
        XCTAssertEqual(
            ProviderStore.devecoCatalogModelChoices(catalog: [provider], hasCredential: true).count,
            1
        )
    }

    func testCorruptServerCredentialIsReplacedByValidLegacyCredential() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("deveco-auth-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("legacy/auth.json")
        let target = root.appendingPathComponent("server/deveco/auth.json")
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let valid = Data("[{\"id\":\"deveco\",\"access\":\"token\"}]".utf8)
        try valid.write(to: source)
        try Data("{not-json".utf8).write(to: target)

        XCTAssertTrue(ProviderAuthService.copyCredentialIfNeeded(from: source, to: target))
        XCTAssertEqual(try Data(contentsOf: target), valid)
    }

    func testValidServerCredentialIsNeverOverwritten() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("deveco-auth-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("legacy/auth.json")
        let target = root.appendingPathComponent("server/deveco/auth.json")
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let newer = Data("[{\"id\":\"deveco\",\"access\":\"server\"}]".utf8)
        try Data("[{\"id\":\"deveco\",\"access\":\"legacy\"}]".utf8).write(to: source)
        try newer.write(to: target)

        XCTAssertTrue(ProviderAuthService.copyCredentialIfNeeded(from: source, to: target))
        XCTAssertEqual(try Data(contentsOf: target), newer)
    }

    func testInvalidSourceLeavesTargetAlone() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("deveco-auth-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("legacy/auth.json")
        let target = root.appendingPathComponent("server/deveco/auth.json")
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let corrupt = Data("[]".utf8)
        try corrupt.write(to: source)
        try corrupt.write(to: target)

        XCTAssertFalse(ProviderAuthService.copyCredentialIfNeeded(from: source, to: target))
        XCTAssertEqual(try Data(contentsOf: target), corrupt)
    }
}
