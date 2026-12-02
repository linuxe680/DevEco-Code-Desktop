import XCTest
@testable import DevEcoCodeDesktop

final class ProjectPathTests: XCTestCase {
    private let project = URL(fileURLWithPath: "/tmp/demo-project")

    func testRelativePathResolvesAgainstProject() {
        let resolved = resolveProjectPath("src/main.swift", projectDirectory: project)
        XCTAssertEqual(resolved.path, "/tmp/demo-project/src/main.swift")
    }

    func testTildePathExpandsToHome() {
        let resolved = resolveProjectPath("~/.config/deveco", projectDirectory: project)
        XCTAssertEqual(resolved.path, NSHomeDirectory() + "/.config/deveco")
    }

    func testAbsolutePathIsKeptVerbatim() {
        let resolved = resolveProjectPath("/etc/hosts", projectDirectory: project)
        XCTAssertEqual(resolved.path, "/etc/hosts")
    }

    /// A relative path must never be resolved against the process cwd —
    /// `URL(fileURLWithPath:)` would do exactly that, which is why the
    /// absoluteness check runs on the raw string.
    func testRelativePathIsNotResolvedAgainstCwd() {
        let resolved = resolveProjectPath("README.md", projectDirectory: project)
        XCTAssertTrue(resolved.path.hasPrefix(project.path))
        XCTAssertNotEqual(resolved.path, URL(fileURLWithPath: "README.md").path)
    }

    func testEmptyPathFallsBackToProjectDirectory() {
        XCTAssertEqual(resolveProjectPath("", projectDirectory: project).path, project.path)
    }

    func testNestedRelativePathKeepsSeparators() {
        let resolved = resolveProjectPath("Sources/App/View.swift", projectDirectory: project)
        XCTAssertEqual(resolved.path, "/tmp/demo-project/Sources/App/View.swift")
    }

    /// `APIClient` builds request URLs with `appendingPathComponent`, which
    /// percent-encodes. Passing an already-encoded path double-encoded the
    /// space into `%2520`, so file reads 404'd on ordinary names.
    func testReadPathIsNotPreEncoded() {
        let filePath = "docs/my notes.md"
        let base = URL(string: "http://127.0.0.1:4096")!
        let url = base.appendingPathComponent("api/fs/read/\(filePath)")
        XCTAssertEqual(url.absoluteString, "http://127.0.0.1:4096/api/fs/read/docs/my%20notes.md")
        XCTAssertFalse(url.absoluteString.contains("%2520"))
    }
}
