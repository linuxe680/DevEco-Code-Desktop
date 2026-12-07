import XCTest
@testable import DevEcoCodeDesktop

/// 助手身份标记（头像 + 名称）只应出现在一轮回复的第一行。
/// 该标记来自 TranscriptRowCache 的增量折叠状态，若状态在
/// checkpoint 复制或流式追加时丢失，就会出现「每行都有头像」或
/// 「整轮都没有头像」的破版。这里把这两种回归钉住。
final class AssistantIdentityTests: XCTestCase {

    private func user(_ id: String) -> MessageRecord {
        MessageRecord(
            info: MessageInfo(id: id, role: "user"),
            parts: [Part(id: "\(id)_p", type: "text", text: "prompt")]
        )
    }

    private func assistant(_ id: String, text: String = "reply") -> MessageRecord {
        MessageRecord(
            info: MessageInfo(id: id, role: "assistant", modelID: "m", providerID: "p"),
            parts: [Part(id: "\(id)_p", type: "text", text: text)]
        )
    }

    func testOnlyFirstAssistantRowOfARunCarriesIdentity() {
        let messages: [MessageRecord] = [
            user("u1"),
            assistant("a1"),
            assistant("a2"),
            assistant("a3"),
        ]
        let rows = TranscriptRowCache().rows(for: messages, revision: 1)
        XCTAssertEqual(rows.map(\.isTurnStart), [false, true, false, false])
    }

    func testIdentityResetsAfterAUserTurn() {
        let messages: [MessageRecord] = [
            user("u1"),
            assistant("a1"),
            assistant("a2"),
            user("u2"),
            assistant("a3"),
            user("u3"),
            assistant("a4"),
        ]
        let rows = TranscriptRowCache().rows(for: messages, revision: 1)
        XCTAssertEqual(
            rows.map(\.isTurnStart),
            [false, true, false, false, true, false, true]
        )
    }

    /// 流式回复逐条追加时，已封存的 prefix 走 checkpoint 增量路径。
    /// 身份标记必须跟随 checkpoint 一起被复制，而不是只在首次 full walk 正确。
    func testIdentitySurvivesIncrementalCheckpointReuse() {
        let cache = TranscriptRowCache()
        let base: [MessageRecord] = [user("u1"), assistant("a1"), assistant("a2")]
        XCTAssertEqual(cache.rows(for: base, revision: 1).map(\.isTurnStart), [false, true, false])

        var grown = base
        grown.append(assistant("a3"))
        XCTAssertEqual(
            cache.rows(for: grown, revision: 2).map(\.isTurnStart),
            [false, true, false, false]
        )

        grown.append(user("u2"))
        grown.append(assistant("a4"))
        XCTAssertEqual(
            cache.rows(for: grown, revision: 3).map(\.isTurnStart),
            [false, true, false, false, false, true]
        )
    }

    /// 文本在流式过程中变长会刷新尾部消息，但不应让同一轮的后续行
    /// 重新获得身份标记。
    func testStreamingTailDeltaDoesNotDuplicateIdentity() {
        let cache = TranscriptRowCache()
        var messages: [MessageRecord] = [user("u1"), assistant("a1", text: "a")]
        XCTAssertEqual(cache.rows(for: messages, revision: 1).map(\.isTurnStart), [false, true])

        messages[1] = assistant("a1", text: "a longer streamed reply")
        XCTAssertEqual(cache.rows(for: messages, revision: 2).map(\.isTurnStart), [false, true])
    }
}
