import XCTest
@testable import DevEcoCodeDesktop

/// Covers the memoized derivations added to the sidebar, the composer readout,
/// the pending-request indicator and the notice stripper, plus the tail-first
/// delta flush. Each cache trades work for correctness, so the tests pin down
/// that a hit agrees with a fresh computation and that every input which
/// changes the answer busts the cache.
@MainActor
final class HotPathCacheTests: XCTestCase {
    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: "cachedSessions")
        UserDefaults.standard.removeObject(forKey: "cachedSelectedSession")
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "cachedSessions")
        UserDefaults.standard.removeObject(forKey: "cachedSelectedSession")
        super.tearDown()
    }

    // MARK: Sidebar

    private func session(
        _ id: String,
        title: String,
        directory: String? = "/tmp/alpha",
        archived: Bool = false,
        parent: String? = nil
    ) -> Session {
        Session(
            id: id,
            title: title,
            directory: directory,
            time: SessionTime(created: 1, updated: 1, archived: archived ? 5 : 0),
            revert: nil,
            parentID: parent,
            permission: nil,
            model: nil,
            tokens: nil,
            cost: nil,
            share: nil
        )
    }

    func testSidebarDerivedSplitsActiveArchivedAndSkipsSubagents() {
        let cache = SidebarDerivedCache()
        let sessions = [
            session("a", title: "Alpha one"),
            session("b", title: "Beta two", directory: "/tmp/beta"),
            session("c", title: "Old", archived: true),
            session("d", title: "Child", parent: "a"),
        ]
        let derived = cache.derived(
            sessions: sessions,
            revision: 1,
            pinnedIDs: [],
            sort: .recent,
            query: "",
            matches: { _ in true }
        )
        XCTAssertEqual(derived.active.map(\.id), ["a", "b"])
        XCTAssertEqual(derived.archived.map(\.id), ["c"])
        XCTAssertEqual(derived.groups.map(\.path).sorted(), ["/tmp/alpha", "/tmp/beta"])
        XCTAssertTrue(derived.searchResults.isEmpty)

        // With no query the archived section lists every archived session —
        // `matches` is not consulted, so a rejecting predicate changes nothing.
        let unfiltered = cache.derived(
            sessions: sessions, revision: 2, pinnedIDs: [], sort: .recent,
            query: "", matches: { _ in false }
        )
        XCTAssertEqual(unfiltered.archivedMatches.map(\.id), ["c"])
    }

    func testSidebarDerivedPinOrderAndSearch() {
        let cache = SidebarDerivedCache()
        let sessions = [
            session("a", title: "Alpha one"),
            session("b", title: "Beta two"),
            session("c", title: "Old alpha", archived: true),
        ]
        let pinned = cache.derived(
            sessions: sessions,
            revision: 1,
            pinnedIDs: ["b"],
            sort: .recent,
            query: "",
            matches: { _ in true }
        )
        XCTAssertEqual(pinned.pinned.map(\.id), ["b"])
        // A pinned session must not appear twice.
        XCTAssertEqual(pinned.groups.flatMap(\.sessions).map(\.id), ["a"])

        let searched = cache.derived(
            sessions: sessions,
            revision: 1,
            pinnedIDs: ["b"],
            sort: .recent,
            query: "alpha",
            matches: { $0.displayTitle.localizedCaseInsensitiveContains("alpha") }
        )
        XCTAssertEqual(Set(searched.searchResults.map(\.id)), ["a", "c"])
        XCTAssertEqual(searched.archivedMatches.map(\.id), ["c"])
    }

    /// The cache must not answer a later call from a stale key: the sidebar
    /// re-renders constantly while a reply streams, and only these inputs
    /// change what it shows.
    func testSidebarDerivedCacheInvalidatesOnEveryInput() {
        let cache = SidebarDerivedCache()
        let sessions = [session("a", title: "Alpha")]

        func derive(revision: Int = 1, pins: [String] = [], query: String = "") -> SidebarDerived {
            cache.derived(
                sessions: sessions,
                revision: revision,
                pinnedIDs: pins,
                sort: .recent,
                query: query,
                matches: { $0.displayTitle.localizedCaseInsensitiveContains(query) }
            )
        }

        XCTAssertEqual(derive().pinned.count, 0)
        XCTAssertEqual(derive(pins: ["a"]).pinned.map(\.id), ["a"])
        XCTAssertEqual(derive(query: "alpha").searchResults.map(\.id), ["a"])
        XCTAssertEqual(derive(query: "nomatch").searchResults.count, 0)

        let grown = sessions + [session("b", title: "Beta")]
        let afterInsert = cache.derived(
            sessions: grown,
            revision: 2,
            pinnedIDs: [],
            sort: .recent,
            query: "",
            matches: { _ in true }
        )
        XCTAssertEqual(afterInsert.active.count, 2)
    }

    /// A cache hit must be indistinguishable from a fresh derivation, so the
    /// cheap "revision unchanged" path cannot drift from the slow path.
    func testSidebarDerivedCacheHitMatchesFreshComputation() {
        let sessions = [
            session("a", title: "Alpha one"),
            session("b", title: "Beta two", directory: "/tmp/beta"),
            session("c", title: "Old", archived: true),
        ]
        let warm = SidebarDerivedCache()
        _ = warm.derived(
            sessions: sessions, revision: 7, pinnedIDs: ["a"],
            sort: .title, query: "a", matches: { $0.displayTitle.contains("a") }
        )
        let hit = warm.derived(
            sessions: sessions, revision: 7, pinnedIDs: ["a"],
            sort: .title, query: "a", matches: { $0.displayTitle.contains("a") }
        )
        let fresh = SidebarDerivedCache().derived(
            sessions: sessions, revision: 99, pinnedIDs: ["a"],
            sort: .title, query: "a", matches: { $0.displayTitle.contains("a") }
        )
        XCTAssertEqual(hit.active.map(\.id), fresh.active.map(\.id))
        XCTAssertEqual(hit.pinned.map(\.id), fresh.pinned.map(\.id))
        XCTAssertEqual(hit.groups.map(\.path), fresh.groups.map(\.path))
        XCTAssertEqual(hit.searchResults.map(\.id), fresh.searchResults.map(\.id))
        XCTAssertEqual(hit.archivedMatches.map(\.id), fresh.archivedMatches.map(\.id))
    }

    // MARK: Pending indicator counts

    func testIndicatorCountsRefreshWhenPendingListsChange() {
        let store = SessionStore()
        XCTAssertNil(store.indicator(for: "s1"))

        store.pendingPermissions = [
            PermissionRequest(id: "p1", sessionID: "s1", permission: "bash",
                              patterns: ["x"], action: nil)
        ]
        XCTAssertEqual(store.indicator(for: "s1"),
                       SessionStore.SessionIndicator(kind: .permission, count: 1))

        // A second request for the same session bumps the cached count.
        store.pendingPermissions.append(
            PermissionRequest(id: "p2", sessionID: "s1", permission: "edit",
                              patterns: ["y"], action: nil)
        )
        XCTAssertEqual(store.indicator(for: "s1"),
                       SessionStore.SessionIndicator(kind: .permission, count: 2))

        // A different session must not see the other's count.
        XCTAssertNil(store.indicator(for: "s2"))

        store.pendingPermissions = []
        XCTAssertNil(store.indicator(for: "s1"))
    }

    // MARK: Context readout

    private func assistant(_ id: String, context: Double) -> MessageRecord {
        MessageRecord(
            info: MessageInfo(
                id: id, role: "assistant", modelID: "m", providerID: "p",
                tokens: MessageTokens(total: context, input: context, output: 10,
                                      reasoning: 0, cache: nil)
            ),
            parts: [Part(id: "\(id)_p", type: "text", text: "hi")]
        )
    }

    func testContextUsageMemoTracksTheNewestAssistantTurn() {
        let memo = ContextUsageMemo()
        let messages = [assistant("a1", context: 1_000), assistant("a2", context: 5_000)]

        let first = memo.usage(messages: messages, revision: 1, limit: 10_000, hasLimit: true)
        XCTAssertEqual(first?.used ?? -1, 5_000)

        // Same revision: a cache hit must agree with the fresh result.
        let cached = memo.usage(messages: messages, revision: 1, limit: 10_000, hasLimit: true)
        XCTAssertEqual(cached?.used ?? -1, 5_000)

        // A new turn busts it.
        let grown = messages + [assistant("a3", context: 7_500)]
        let updated = memo.usage(messages: grown, revision: 2, limit: 10_000, hasLimit: true)
        XCTAssertEqual(updated?.used ?? -1, 7_500)

        // Losing the model limit changes whether a readout exists at all.
        let noLimit = memo.usage(messages: grown, revision: 2, limit: nil, hasLimit: false)
        XCTAssertEqual(noLimit?.used ?? -1, 7_500)
        XCTAssertNil(noLimit?.limit)

        let empty = memo.usage(messages: [], revision: 3, limit: nil, hasLimit: false)
        XCTAssertNil(empty)
    }

    // MARK: Delta flush

    /// The flush resolves the streaming part against a short tail window first.
    /// A part that lives further back must still be found by the fallback walk.
    func testDeltaLandsOnANonTailPart() throws {
        let store = SessionStore()
        store.selectedSessionID = "ses_deep"
        store.messages = (0..<10).map { index in
            MessageRecord(
                info: MessageInfo(id: "m\(index)", role: "assistant"),
                parts: [Part(id: "p\(index)", type: "text", text: "")]
            )
        }

        store.handle(try event(
            #"{"type":"message.part.delta","properties":{"sessionID":"ses_deep","messageID":"m0","partID":"p0","field":"text","delta":"最早的消息"}}"#
        ))

        XCTAssertEqual(store.messages[0].parts[0].text, "最早的消息")
        for index in 1..<10 {
            XCTAssertEqual(store.messages[index].parts[0].text, "", "unrelated part \(index) must not be touched")
        }
    }

    /// The common case: the delta targets the newest message's part.
    func testDeltaLandsOnTheTailPart() throws {
        let store = SessionStore()
        store.selectedSessionID = "ses_tail"
        store.messages = (0..<10).map { index in
            MessageRecord(
                info: MessageInfo(id: "m\(index)", role: "assistant"),
                parts: [Part(id: "p\(index)", type: "text", text: "")]
            )
        }

        store.handle(try event(
            #"{"type":"message.part.delta","properties":{"sessionID":"ses_tail","messageID":"m9","partID":"p9","field":"text","delta":"最新"}}"#
        ))

        XCTAssertEqual(store.messages[9].parts[0].text, "最新")
        XCTAssertEqual(store.messages[0].parts[0].text, "")
    }

    private func event(_ json: String) throws -> DevEvent {
        try JSONDecoder.deveco.decode(DevEvent.self, from: Data(json.utf8))
    }

    // MARK: Notice stripping

    func testNoticeFreeTextIsReturnedUnchanged() {
        let text = "Here is the plan.\n\n```swift\nlet x = 1\n```\n\nDone."
        XCTAssertEqual(visiblePartText(text, useMarkdown: true), text)
    }

    func testNoticeLinesAreStillStripped() {
        let text = "💡 Recalled memory (project)\n这是真正的回答。"
        XCTAssertEqual(visiblePartText(text, useMarkdown: true), "这是真正的回答。")

        let modelChange = "模型已从 A 切换到 B\n正文"
        XCTAssertEqual(visiblePartText(modelChange, useMarkdown: true), "正文")
    }

    /// A user prompt that merely looks like a notice must survive verbatim.
    func testUserPromptIsNeverTreatedAsANotice() {
        let prompt = "searching for X (in src)"
        XCTAssertEqual(visiblePartText(prompt, useMarkdown: false), prompt)
    }

    /// The fast path must not swallow a marker that only appears mid-line.
    func testNoticeMarkerInsideALongerLineIsStillDetected() {
        let text = "working\n💡 Loaded skill docs (project)\nanswer"
        XCTAssertEqual(visiblePartText(text, useMarkdown: true), "working\nanswer")
    }

    /// Text that mentions a marker but has no parenthesised detail is not a
    /// notice, and the fast path must agree with the slow path there.
    func testMarkerWithoutDetailIsNotStripped() {
        let text = "I am searching for the bug"
        XCTAssertEqual(visiblePartText(text, useMarkdown: true), text)
    }

    /// A normal prose sentence containing a marker and parentheses must never
    /// be treated as a system notice just because the marker is mid-line.
    func testAssistantProseWithMarkerAndParenthesesSurvives() {
        let text = "When searching for files (e.g. in Sources), use ripgrep."
        XCTAssertFalse(isSystemNoticeLineForTesting(text))
        XCTAssertEqual(visiblePartText(text, useMarkdown: true), text)
    }

    /// Fenced code is parsed after notice stripping today; filtering must
    /// therefore skip fences or it silently deletes legitimate source lines.
    func testCodeBlockLinesThatLookLikeNoticesSurvive() {
        let text = """
        💡 Recalled memory (project)
        Here is the helper:

        ```swift
        print("reading config (debug)")
        // searching for files (in Sources)
        ```

        Done.
        """
        let visible = visiblePartText(text, useMarkdown: true)
        XCTAssertFalse(visible.contains("💡 Recalled"))
        XCTAssertTrue(visible.contains("print(\"reading config (debug)\")"))
        XCTAssertTrue(visible.contains("// searching for files (in Sources)"))
        XCTAssertTrue(visible.contains("Here is the helper:"))
        XCTAssertTrue(visible.contains("Done."))
    }

    /// Filtering notices must not delete the fences themselves: they are
    /// Markdown structure, and losing them turned the snippet into prose in the
    /// transcript, the copied answer and the export.
    func testFencesSurviveNoticeStripping() {
        let text = """
        💡 Recalled memory (project)
        Here is the helper:

        ```swift
        let a = 1
        ```

        Done.
        """
        let visible = visiblePartText(text, useMarkdown: true)
        XCTAssertFalse(visible.contains("💡 Recalled"))
        XCTAssertTrue(visible.contains("```swift"))
        XCTAssertTrue(visible.contains("let a = 1"))
        let segments = parseMarkdownSegments(visible)
        XCTAssertTrue(segments.contains { segment in
            guard case .code(let lang, let code) = segment else { return false }
            return lang == "swift" && code == "let a = 1"
        }, "the fence must still delimit a code segment")
    }

    /// Only a real notice prefix qualifies — without one, even a perfect
    /// marker + parentheses match is ordinary prose.
    func testNoticeRequiresDecorativePrefix() {
        XCTAssertFalse(isSystemNoticeLineForTesting("Recalled memory (project)"))
        XCTAssertFalse(isSystemNoticeLineForTesting("reading config (debug)"))
        XCTAssertTrue(isSystemNoticeLineForTesting("💡 Recalled memory (project)"))
        XCTAssertTrue(isSystemNoticeLineForTesting("Model changed from A to B."))
        XCTAssertFalse(isSystemNoticeLineForTesting("The model changed behavior (in practice)."))
    }

    /// The highlighter cache must be bounded: a streaming code block emits one
    /// new snapshot per delta and used to pin every prefix indefinitely.
    func testHighlighterCacheIsBounded() {
        let config = CodeHighlighter.cacheConfigurationForTesting()
        XCTAssertGreaterThan(config.count, 0)
        XCTAssertGreaterThan(config.cost, 0)
        XCTAssertLessThanOrEqual(config.count, 128)
        XCTAssertLessThanOrEqual(config.cost, 16 * 1024 * 1024)

        let code = String(repeating: "let x = 1\n", count: 4000)
        let attributed = CodeHighlighter.highlight(code, language: "swift")
        XCTAssertEqual(String(attributed.characters), code)
    }
}
