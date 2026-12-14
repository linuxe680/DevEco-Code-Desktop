import Foundation

/// Reasoning is emitted once per model step, but users read it as one thought
/// for the whole turn. A group is anchored at the first step of a consecutive
/// assistant run and shared by every member.
struct ThinkingGroup {
    let anchorID: String
    let text: String
}

struct ToolRunGroup {
    let anchorID: String
    let parts: [Part]
}

/// One transcript row: the message plus the decorations derived from its
/// neighbours (day divider, merged reasoning, grouped tool runs, model-change
/// notice).
struct MessageRow {
    let message: MessageRecord
    var thinking: ThinkingGroup?
    var tools: ToolRunGroup?
    /// One footer per assistant run, drawn only on the final message so
    /// intermediate model steps do not leave time/token-only lines.
    var showRunFooter: Bool = false
    let isDateDivider: Bool
    let modelChangeNotice: String?
    /// The server records an automatic/manual context compaction as a bare
    /// `compaction` part on a user-role message. It has no text of its own,
    /// so the row renders as a timeline divider instead of an empty bubble.
    var isCompaction: Bool = false
    /// First assistant message of a consecutive run. The transcript draws the
    /// assistant identity mark (avatar + name) only here, so a multi-step
    /// reply does not stack one header per tool round.
    var isTurnStart: Bool = false
}

/// Everything a row derives from its neighbours. Deliberately holds no
/// `MessageRecord`: the cache keeps these for the sealed prefix, and every
/// call pairs them with the caller's current messages. That way a late
/// `message.updated` (usage, cost, model) or a tool output that lands after
/// the message stopped being the tail can never render stale content.
private struct RowDecoration {
    var thinking: ThinkingGroup?
    var tools: ToolRunGroup?
    var showRunFooter = false
    var isDateDivider = false
    var modelChangeNotice: String?
    var isCompaction = false
    var isTurnStart = false
}

/// Derives transcript rows incrementally.
///
/// Before this cache every `body` evaluation walked the whole transcript and
/// joined the reasoning text of every consecutive assistant run. During
/// streaming `body` runs ~30×/s, so a 500-message session paid that cost
/// continuously even though only the last message was changing.
///
/// The transcript only changes at its tail while a reply streams, so all
/// messages except the last are folded into a checkpoint once. Each call
/// re-folds just the tail on a copy of that checkpoint. A cheap fingerprint
/// over the sealed prefix (ids, roles, timestamps, part types, text lengths —
/// no string copies) tells us when that checkpoint went stale, so a revert,
/// late tool update or reload still rebuilds correctly.
final class TranscriptRowCache {
    private struct ThinkingRun {
        var anchorID: String
        var memberIDs: [String] = []
        var rowIndices: [Int] = []
        var texts: [String] = []
    }

    private struct ToolRun {
        var anchorID: String
        var memberIDs: [String] = []
        var rowIndices: [Int] = []
        var parts: [Part] = []
    }

    private struct FoldState {
        var decorations: [RowDecoration] = []
        var lastDay: Date?
        var thinking: ThinkingRun?
        var tool: ToolRun?
        var foldedCount = 0
        /// Role of the previous folded message, so the assistant identity mark
        /// can be limited to the start of a run without rescanning the array.
        var lastRole: String?
    }

    private var checkpoint = FoldState()
    private var checkpointSignature: UInt64 = 0
    private var checkpointLastRole: String?

    /// Per-message fingerprint cache. `prefixMarkers`/`prefixValues` mirror
    /// the sealed prefix positionally; the dictionary additionally remembers
    /// fingerprints by message id so a full rebuild (session switch, revert —
    /// anything that changes the array length) can reuse byte-scan results
    /// for messages whose cheap marker still matches.
    private var fingerprintCache: [String: (marker: UInt64, value: UInt64)] = [:]
    private var prefixMarkers: [UInt64] = []
    private var prefixValues: [UInt64] = []
    /// Deterministic ratchet counter: how many per-message byte fingerprints
    /// the last `rows` call had to compute. While a reply streams, the sealed
    /// prefix does not change, so this must stay at 0 per frame — the
    /// regression this guards against cost O(sealed bytes) on every delta.
    private(set) var fingerprintsComputedLastCall = 0

    /// Whole-result memo. `SessionStore.transcriptRevision` bumps on every
    /// transcript mutation, so an unchanged revision with an unchanged count
    /// means the same rows — no fold, no assembly. Saves the work `body`
    /// repeats for unrelated `@Published` churn (`isSending`, drafts, …).
    private var memoRevision = Int.min
    private var memoCount = -1
    private var memoRows: [MessageRow] = []

    /// Search results, memoized per (revision, count, query).
    private var searchRevision = Int.min
    private var searchCount = -1
    private var searchQuery = ""
    private var searchResult: [MessageRecord] = []

    // MARK: Rows

    /// - Parameter revision: the owner's transcript revision. Must change
    ///   whenever `messages` does, which `SessionStore.messages` guarantees.
    /// - Parameter decorations: when false (⌘F search), reasoning/tool groups
    ///   and model-change notices are omitted, matching the previous
    ///   search-mode rendering.
    func rows(for messages: [MessageRecord], revision: Int, decorations: Bool = true) -> [MessageRow] {
        let signpost = Performance.signposter.beginInterval(
            "TranscriptRows.rows",
            "messages=\(messages.count) decorations=\(decorations)"
        )
        defer { Performance.signposter.endInterval("TranscriptRows.rows", signpost) }
        guard decorations else {
            // Search results are a filtered subset of the transcript, so they
            // can share neither the checkpoint nor the revision memo: two
            // different queries can match the same number of messages. The
            // fold is linear and the match list itself is already memoized.
            var state = FoldState()
            for message in messages { fold(message, into: &state, decorations: false) }
            closeRuns(&state)
            return assemble(messages, state)
        }

        if revision == memoRevision, messages.count == memoCount {
            return memoRows
        }

        var state = decoratedState(for: messages)
        for index in state.decorations.indices {
            state.decorations[index].showRunFooter = false
        }
        var runTail: Int?
        for (index, message) in messages.enumerated() where decorations {
            if message.info.role == "assistant" {
                runTail = index
            } else if runTail != nil {
                state.decorations[runTail!].showRunFooter = true
                runTail = nil
            }
        }
        if let runTail { state.decorations[runTail].showRunFooter = true }
        let rows = assemble(messages, state)
        memoRevision = revision
        memoCount = messages.count
        memoRows = rows
        return rows
    }

    /// Folds the sealed prefix into the checkpoint when its fingerprint
    /// changed, then re-folds the tail (normally a single message) on a copy.
    private func decoratedState(for messages: [MessageRecord]) -> FoldState {
        // The last message is the only one a stream mutates; everything
        // before it is sealed.
        let sealedCount = max(0, messages.count - 1)
        let signature = prefixSignature(for: messages, count: sealedCount)
        if signature != checkpointSignature || checkpoint.foldedCount != sealedCount {
            var state = FoldState()
            for index in 0..<sealedCount { fold(messages[index], into: &state) }
            checkpoint = state
            checkpointSignature = signature
            checkpointLastRole = state.lastRole
        }

        var tail = checkpoint
        tail.lastRole = checkpointLastRole
        for index in sealedCount..<messages.count { fold(messages[index], into: &tail) }
        closeRuns(&tail)
        return tail
    }

    /// Cached variant of `signature(of:count:)`. Recomputing the full byte
    /// fingerprint of every sealed message on every streaming delta cost
    /// O(sealed bytes) per tick — the checkpoint's incremental win was largely
    /// eaten by the staleness check itself. Now each message's full value is
    /// only recomputed when its cheap structural marker changed, so a delta
    /// pays O(sealed messages × small hashing) and byte scans only for the
    /// (rare) messages that actually changed.
    private func prefixSignature(for messages: [MessageRecord], count: Int) -> UInt64 {
        var hasher = Hasher()
        hasher.combine(count)
        var computed = 0
        let arraysMatch = prefixMarkers.count == count
        var rebuiltMarkers: [UInt64] = []
        var rebuiltValues: [UInt64] = []
        if !arraysMatch {
            rebuiltMarkers.reserveCapacity(count)
            rebuiltValues.reserveCapacity(count)
        }
        for index in 0..<count {
            let message = messages[index]
            let marker = Self.marker(of: message)
            let value: UInt64
            if arraysMatch, marker == prefixMarkers[index] {
                value = prefixValues[index]
            } else if let cached = fingerprintCache[message.info.id], cached.marker == marker {
                value = cached.value
            } else {
                value = Self.messageFingerprint(of: message)
                computed += 1
                fingerprintCache[message.info.id] = (marker, value)
            }
            hasher.combine(value)
            if arraysMatch {
                if marker != prefixMarkers[index] {
                    prefixMarkers[index] = marker
                    prefixValues[index] = value
                }
            } else {
                rebuiltMarkers.append(marker)
                rebuiltValues.append(value)
            }
        }
        if !arraysMatch {
            prefixMarkers = rebuiltMarkers
            prefixValues = rebuiltValues
        }
        fingerprintsComputedLastCall = computed
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }

    /// Pairs decorations with the caller's current messages. Reading a
    /// checkpoint array here shares it (copy-on-write) instead of copying.
    private func assemble(_ messages: [MessageRecord], _ state: FoldState) -> [MessageRow] {
        messages.indices.map { index in
            let decoration = state.decorations[index]
            return MessageRow(
                message: messages[index],
                thinking: decoration.thinking,
                tools: decoration.tools,
                showRunFooter: decoration.showRunFooter,
                isDateDivider: decoration.isDateDivider,
                modelChangeNotice: decoration.modelChangeNotice,
                isCompaction: decoration.isCompaction,
                isTurnStart: decoration.isTurnStart
            )
        }
    }

    // MARK: Search

    func matches(in messages: [MessageRecord], query: String, revision: Int) -> [MessageRecord] {
        if revision == searchRevision, messages.count == searchCount, query == searchQuery {
            return searchResult
        }
        let result = messages.filter { message in
            message.parts.contains { part in
                guard !part.isInjected else { return false }
                if (part.text ?? "").localizedCaseInsensitiveContains(query) { return true }
                if (part.filename ?? "").localizedCaseInsensitiveContains(query) { return true }
                if let state = part.state {
                    if (state.output ?? "").localizedCaseInsensitiveContains(query) { return true }
                    if (state.error ?? "").localizedCaseInsensitiveContains(query) { return true }
                    if (state.title ?? "").localizedCaseInsensitiveContains(query) { return true }
                }
                return false
            }
        }
        searchRevision = revision
        searchCount = messages.count
        searchQuery = query
        searchResult = result
        return result
    }

    // MARK: Fingerprint

    /// O(parts) fingerprint of the sealed prefix: no string copies, no
    /// allocations. Covers every input the decorations read — appends,
    /// new/removed parts, edits (text length), tool status/title/output/error
    /// lengths and tool timing, the tool `input` JSON, attachment metadata
    /// (mime/filename/url) and the synthetic/ignored flags. Rewriting a
    /// sealed string with one of the same length is the one edit the cheap
    /// *marker* cannot see; the per-message value cache keys its validation
    /// on that marker, so such an edit keeps the cached value until the next
    /// structural change rebuilds the prefix (it self-heals). Decorations
    /// never embed message text (rows pair current messages), so nothing
    /// stale prose can surface; grouped reasoning text is the one exception.
    static func signature(of messages: [MessageRecord], count: Int) -> UInt64 {
        var hasher = Hasher()
        hasher.combine(count)
        for index in 0..<count {
            hasher.combine(messageFingerprint(of: messages[index]))
        }
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }

    /// Full per-message fingerprint: every field the decorations — and the
    /// tool cards reading `state.input` / attachment chips — can render.
    /// Byte scans per string; O(1) per message via the marker cache above.
    static func messageFingerprint(of message: MessageRecord) -> UInt64 {
        var hasher = Hasher()
        hasher.combine(message.info.id)
        hasher.combine(message.info.role)
        hasher.combine(message.info.createdDate?.timeIntervalSince1970)
        hasher.combine(message.parts.count)
        for part in message.parts {
            hasher.combine(part.id)
            hasher.combine(part.type)
            hasher.combine(part.tool)
            hasher.combine(part.text.map(textFingerprint))
            hasher.combine(part.state?.status)
            hasher.combine(part.state?.title.map(textFingerprint))
            hasher.combine(part.state?.output.map(textFingerprint))
            hasher.combine(part.state?.error.map(textFingerprint))
            hasher.combine(part.state?.input.map(jsonFingerprint))
            hasher.combine(part.mime.map(textFingerprint))
            hasher.combine(part.filename.map(textFingerprint))
            hasher.combine(part.url.map(textFingerprint))
            hasher.combine(part.synthetic)
            hasher.combine(part.ignored)
            hasher.combine(part.state?.time?.start)
            hasher.combine(part.state?.time?.end)
        }
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }

    /// Cheap structural marker: every field that feeds `messageFingerprint`,
    /// except string *contents* (only their UTF-8 lengths — O(1) for the
    /// native strings JSON decoding produces). No byte scans, so recomputing
    /// it for every sealed message on every delta is negligible. A same-length
    /// rewrite of a sealed string slips past this marker until the next
    /// structural change; see the `signature` docs for why that is safe.
    static func marker(of message: MessageRecord) -> UInt64 {
        var hasher = Hasher()
        hasher.combine(message.info.id)
        hasher.combine(message.info.role)
        hasher.combine(message.info.createdDate?.timeIntervalSince1970)
        hasher.combine(message.parts.count)
        for part in message.parts {
            hasher.combine(part.id)
            hasher.combine(part.type)
            hasher.combine(part.tool)
            hasher.combine(part.text?.utf8.count)
            hasher.combine(part.state?.status)
            hasher.combine(part.state?.title?.utf8.count)
            hasher.combine(part.state?.output?.utf8.count)
            hasher.combine(part.state?.error?.utf8.count)
            hasher.combine(jsonSizeHint(part.state?.input))
            hasher.combine(part.mime?.utf8.count)
            hasher.combine(part.filename?.utf8.count)
            hasher.combine(part.url?.utf8.count)
            hasher.combine(part.synthetic)
            hasher.combine(part.ignored)
            hasher.combine(part.state?.time?.start)
            hasher.combine(part.state?.time?.end)
        }
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }

    /// FNV-1a over the UTF-8 bytes; catches same-length edits without copying
    /// the string. The byte iterator is zero-allocation.
    private static func textFingerprint(_ text: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_097_951_011
        }
        return hash
    }

    /// Recursive FNV-1a over a `JSONValue`. Tool `input` is small in practice
    /// and only scanned when the message's marker changed.
    private static func jsonFingerprint(_ value: JSONValue) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        func mix(_ byte: UInt8) {
            hash ^= UInt64(byte)
            hash = hash &* 1_097_951_011
        }
        func mixText(_ text: String) {
            for byte in text.utf8 { mix(byte) }
            mix(0) // separator so "ab" and "a"+"b" hash differently
        }
        switch value {
        case .string(let text): mixText(text)
        case .number(let number): mixText(String(number.bitPattern))
        case .bool(let flag): mix(flag ? 2 : 1)
        case .null: mix(0)
        case .array(let values):
            for element in values { hash ^= jsonFingerprint(element) }
        case .object(let values):
            for (key, element) in values {
                mixText(key)
                hash ^= jsonFingerprint(element)
            }
        }
        return hash
    }

    /// O(1) proxy for the marker: what kind of JSON it is, plus scalar sizes.
    /// Container shapes are approximated by their top-level count — a sealed
    /// input whose object changes shape but keeps the same top-level count
    /// slips past the marker until the next structural change (accepted
    /// boundary, same as same-length string rewrites).
    private static func jsonSizeHint(_ value: JSONValue?) -> Int? {
        guard let value else { return nil }
        switch value {
        case .string(let text): return text.utf8.count
        case .number(let number): return Int(truncatingIfNeeded: number.bitPattern)
        case .bool: return 1
        case .null: return 0
        case .array(let values): return values.count
        case .object(let values): return values.count
        }
    }

    // MARK: Folding

    private func fold(_ message: MessageRecord, into state: inout FoldState, decorations: Bool = true) {
        // A non-assistant message ends any open run before this row.
        if message.info.role != "assistant" {
            closeThinking(&state)
            closeTool(&state)
        }
        // Identity mark goes on the first assistant row of a run; the rest of
        // the run continues the same visual block.
        let isTurnStart = message.info.role == "assistant" && state.lastRole != "assistant"
        state.lastRole = message.info.role

        let day = message.info.createdDate.map { Calendar.current.startOfDay(for: $0) }
        let showDay = day != nil && day != state.lastDay
        // An undated message must not clear the last seen day, otherwise the
        // next same-day message draws a duplicate separator.
        if day != nil { state.lastDay = day }

        let notice = decorations
            ? message.parts
                .compactMap(\.text)
                .first(where: isModelChangeNotice)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        let compaction = decorations && message.parts.contains { $0.type == "compaction" }

        let rowIndex = state.decorations.count
        state.decorations.append(
            RowDecoration(
                thinking: nil,
                tools: nil,
                isDateDivider: showDay,
                modelChangeNotice: notice,
                isCompaction: compaction,
                isTurnStart: isTurnStart
            )
        )
        state.foldedCount += 1

        guard decorations, message.info.role == "assistant" else { return }

        if state.thinking == nil { state.thinking = ThinkingRun(anchorID: message.id) }
        state.thinking?.memberIDs.append(message.id)
        state.thinking?.rowIndices.append(rowIndex)
        for part in message.parts where part.type == "reasoning" {
            guard let text = part.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { continue }
            state.thinking?.texts.append(text)
        }

        if state.tool == nil { state.tool = ToolRun(anchorID: message.id) }
        state.tool?.memberIDs.append(message.id)
        state.tool?.rowIndices.append(rowIndex)
        state.tool?.parts.append(contentsOf: message.parts.filter { $0.type == "tool" })

    }

    private func closeRuns(_ state: inout FoldState) {
        closeThinking(&state)
        closeTool(&state)
    }

    private func closeThinking(_ state: inout FoldState) {
        guard let run = state.thinking else { return }
        state.thinking = nil
        guard !run.texts.isEmpty else { return }
        let group = ThinkingGroup(anchorID: run.anchorID, text: run.texts.joined(separator: "\n\n"))
        for index in run.rowIndices {
            state.decorations[index].thinking = group
        }
    }

    private func closeTool(_ state: inout FoldState) {
        guard let run = state.tool else { return }
        state.tool = nil
        guard run.parts.count > 1 else { return }
        let group = ToolRunGroup(anchorID: run.anchorID, parts: run.parts)
        for index in run.rowIndices {
            state.decorations[index].tools = group
        }
    }
}
