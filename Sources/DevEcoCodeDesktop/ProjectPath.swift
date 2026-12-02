import Foundation

/// Resolves a path reported by the server (tool arguments, diff entries,
/// attachment URLs) against the current project folder.
///
/// The absoluteness test runs on the raw string on purpose:
/// `URL(fileURLWithPath:)` resolves a relative path against the process
/// working directory, so its `.path` is always absolute and the
/// project-relative branch could never be taken.
func resolveProjectPath(_ path: String, projectDirectory: URL) -> URL {
    guard !path.isEmpty else { return projectDirectory }
    if path.hasPrefix("~/") {
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }
    if (path as NSString).isAbsolutePath {
        return URL(fileURLWithPath: path)
    }
    return projectDirectory.appendingPathComponent(path)
}
