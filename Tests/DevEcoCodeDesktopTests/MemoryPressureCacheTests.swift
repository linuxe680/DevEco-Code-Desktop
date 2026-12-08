import XCTest
@testable import DevEcoCodeDesktop

/// Verifies the memory-pressure cache purge actually releases parsed entries and
/// that a post-purge render still produces correct output (the caches are pure
/// derived state, so eviction must never change the result).
final class MemoryPressureCacheTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // Start each case from a clean cache so a prior case can't mask a miss.
        purgeRenderCaches()
    }

    func testPurgeDropsParsedMarkdownSegments() {
        let content = "```swift\nlet x = 1\n```\n\nHello **world**"
        XCTAssertTrue(MarkdownCache.isCacheable(content))

        _ = parseMarkdownSegments(content)
        XCTAssertNotNil(
            markdownSegmentsCacheToken(for: content),
            "parsing a cacheable block should leave an entry"
        )

        purgeRenderCaches()
        XCTAssertNil(
            markdownSegmentsCacheToken(for: content),
            "purge must drop parsed segments so the memory is actually released"
        )
    }

    func testParseStaysCorrectAfterPurge() {
        let content = "```swift\nlet y = 2\n```"
        _ = parseMarkdownSegments(content)
        purgeRenderCaches()

        let reparsed = parseMarkdownSegments(content)
        XCTAssertTrue(reparsed.contains { segment in
            guard case .code(let lang, let code) = segment else { return false }
            return lang == "swift" && code == "let y = 2"
        }, "a cache miss after purge must recompute the same code segment")
    }

    /// The handler can fire warning then critical back-to-back; purging an
    /// already-empty cache must not trap.
    func testPurgeIsIdempotent() {
        purgeRenderCaches()
        purgeRenderCaches()
    }
}
