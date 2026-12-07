import os

/// Unified logging. View with: `log stream --predicate 'subsystem == "com.local.deveco-codesktop"'`
enum Log {
    static let server = Logger(subsystem: "com.local.deveco-codesktop", category: "server")
    static let network = Logger(subsystem: "com.local.deveco-codesktop", category: "network")
    static let stream = Logger(subsystem: "com.local.deveco-codesktop", category: "stream")
    static let store = Logger(subsystem: "com.local.deveco-codesktop", category: "store")
}

/// Signposts for GUI-level latency work. Open with:
/// `xctrace record --template 'Time Profiler' --launch <App> ...` and filter
/// on the `performance` category. Signposts are nearly free when no trace is
/// attached, so they can stay in shipping builds.
enum Performance {
    static let signposter = OSSignposter(
        logger: Logger(subsystem: "com.local.deveco-codesktop", category: "performance")
    )
}
