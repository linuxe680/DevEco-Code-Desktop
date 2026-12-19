import Foundation
import Combine
import UserNotifications
import AppKit

struct PendingAttachment: Identifiable {
    let id = UUID()
    let mime: String
    let filename: String?
    /// `data:` URL for pasted images, `file:` URL for project-local files.
    let url: String
    /// Small preview bytes for pasted images (chip thumbnails).
    let thumbnail: Data?
    /// Decoded once at construction. Rendering the composer thumbnail strip
    /// used to run `NSImage(data:)` inside `body`, i.e. a synchronous image
    /// decode on the main thread on every streaming frame and every keystroke.
    let thumbnailImage: NSImage?

    init(mime: String, filename: String?, url: String, thumbnail: Data?) {
        self.mime = mime
        self.filename = filename
        self.url = url
        self.thumbnail = thumbnail
        self.thumbnailImage = thumbnail.flatMap { NSImage(data: $0) }
    }
}

/// Everything needed to send one prompt, captured at submission time.
/// Queueing and retrying must never read mutable composer state later.
struct PromptSnapshot {
    let text: String
    let model: String?
    let variant: String?
    let agent: String?
    let attachments: [PendingAttachment]
}

struct QueuedPrompt: Identifiable {
    let id: UUID
    let prompt: PromptSnapshot

    var text: String { prompt.text }
    var model: String? { prompt.model }
    var agent: String? { prompt.agent }
    var attachments: [PendingAttachment] { prompt.attachments }

    init(id: UUID = UUID(), prompt: PromptSnapshot) {
        self.id = id
        self.prompt = prompt
    }

    init(
        id: UUID = UUID(),
        text: String,
        model: String?,
        variant: String? = nil,
        agent: String? = nil,
        attachments: [PendingAttachment] = []
    ) {
        self.id = id
        self.prompt = PromptSnapshot(
            text: text,
            model: model,
            variant: variant,
            agent: agent,
            attachments: attachments
        )
    }
}

/// What `sendQueuedNow` should do after its awaited abort returns.
enum SendNowDecision: Equatable {
    case send
    case requeue
    case drop
    case vanished
}

/// A newer abort always wins over an older "send now". If the newer abort was
/// a Stop it also cleared the queue, so re-adding the old snapshot would let
/// the Stop's final flush send a prompt the user just cancelled.
func sendNowDecision(
    isLatest: Bool,
    latestClearsQueue: Bool,
    isAborting: Bool,
    isVanished: Bool
) -> SendNowDecision {
    if isVanished {
        return isLatest ? .vanished : .drop
    }
    guard isLatest else {
        return latestClearsQueue ? .drop : .requeue
    }
    return isAborting ? .requeue : .send
}

@MainActor
final class SessionStore: ObservableObject {
    typealias PendingAttachment = DevEcoCodeDesktop.PendingAttachment
    typealias PromptSnapshot = DevEcoCodeDesktop.PromptSnapshot
    typealias QueuedPrompt = DevEcoCodeDesktop.QueuedPrompt

    @Published var sessions: [Session] = [] {
        didSet { sessionsRevision &+= 1 }
    }
    /// Bumps whenever `sessions` mutates. The sidebar memoizes its derived
    /// lists (pinned, project groups, archived, search results) on this, so an
    /// unrelated publish — a streamed delta bumps several `@Published`
    /// properties ~30×/s — reuses the previous arrays instead of re-filtering,
    /// re-sorting and re-grouping the whole list on every frame.
    private(set) var sessionsRevision = 0
    @Published var selectedSessionID: String?
    /// Bumps on every transcript mutation (including in-place edits such as a
    /// streamed delta). Views use it as a cache key so they can tell "nothing
    /// changed" from "the same array was rebuilt".
    private(set) var transcriptRevision = 0
    @Published var messages: [MessageRecord] = [] {
        didSet { transcriptRevision &+= 1 }
    }
    @Published private(set) var isLoadingMessages = false
    /// Bumps whenever either pending list mutates. `indicator(for:)` filters
    /// both lists once per sidebar row, and the sidebar re-evaluates ~30×/s
    /// while a reply streams, so the counts are derived once per mutation.
    private(set) var pendingRequestsRevision = 0
    @Published var pendingPermissions: [PermissionRequest] = [] {
        didSet { pendingRequestsRevision &+= 1 }
    }
    /// Sessions with an in-flight prompt or abort. Keeping this per-session
    /// prevents a busy background chat from hijacking the composer when the
    /// user switches to an idle conversation.
    @Published private(set) var activeSessionIDs: Set<String> = []
    /// Client-side pinned sessions (the server has no pin field); ordering
    /// follows pin order, newest pin first.
    @Published private(set) var pinnedSessionIDs: [String] = AppSettings.pinnedSessionIDs
    /// Work Panel state is per session; the visible panel follows selection
    /// without opening/closing or leaking one session's artifacts into another.
    @Published var workPanelOpenBySession: [String: Bool] = [:]
    @Published var workPanelTab: WorkPanelTab = .review
    private var workPanelTabBySession: [String: WorkPanelTab] = [:]
    @Published private(set) var childSessions: [Session] = []
    /// Durable "always allow" rules the client records itself; the deveco
    /// server only remembers them for the lifetime of one server process.
    @Published private(set) var savedPermissionRules: [String] = AppSettings.savedPermissionRules
    /// Client-side "always deny" rules. A key lives in at most one of these
    /// two lists, so the user's latest decision is always the one applied.
    @Published private(set) var deniedPermissionRules: [String] = AppSettings.deniedPermissionRules
    @Published private(set) var abortingSessionIDs: Set<String> = []
    var isSending: Bool {
        guard let id = selectedSessionID else { return false }
        return activeSessionIDs.contains(id) || abortingSessionIDs.contains(id)
    }
    var hasSendableComposerContent: Bool {
        Self.composerHasSendableContent(
            hasText: composer.hasSendableContent,
            hasAttachments: !attachments.isEmpty,
            hasSelectedSession: selectedSessionID != nil,
            isConnected: isConnected,
            isVanished: selectedSessionID.map { vanishedSelectedSessionID == $0 } ?? false
        )
    }

    /// Pure predicate backing the send button: sendable means a selected,
    /// connected, live session plus either non-empty draft text or at least
    /// one attachment. Extracted so the enablement logic is testable without
    /// a live server.
    nonisolated static func composerHasSendableContent(
        hasText: Bool,
        hasAttachments: Bool,
        hasSelectedSession: Bool,
        isConnected: Bool,
        isVanished: Bool
    ) -> Bool {
        guard hasSelectedSession, isConnected, !isVanished else { return false }
        return hasText || hasAttachments
    }
    @Published var errorMessage: String?
    /// Human-readable retry info from session.status (e.g. "attempt 2: rate limited").
    @Published private var retryInfoBySession: [String: String] = [:]
    var retryInfo: String? {
        guard let id = selectedSessionID else { return nil }
        return retryInfoBySession[id]
    }
    /// Todo list for the selected session, from todo.updated / GET session/{id}/todo.
    @Published var todos: [TodoItem] = []
    /// Diff / VCS review state is owned by `DiffStore`; these passthroughs plus
    /// the forwarded `objectWillChange` (wired in `init`) keep the existing
    /// `store.diffs` / `store.vcsStatus` readers working unchanged.
    let diffStore = DiffStore()
    var diffs: [FileDiff] {
        get { diffStore.diffs }
        set { diffStore.diffs = newValue }
    }
    var isLoadingDiff: Bool {
        get { diffStore.isLoadingDiff }
        set { diffStore.isLoadingDiff = newValue }
    }
    var vcsStatus: [VcsStatus] {
        get { diffStore.vcsStatus }
        set { diffStore.vcsStatus = newValue }
    }
    var vcsDiffs: [VcsDiff] {
        get { diffStore.vcsDiffs }
        set { diffStore.vcsDiffs = newValue }
    }
    /// Number of files changed, tracked for *every* session from `session.diff`
    /// (the full `diffs` list is only materialized for the selected one). The
    /// sidebar reads this to show a "N files changed" badge on background
    /// sessions, which previously received no change feedback at all because the
    /// `session.diff` handler discarded non-selected events.
    @Published private(set) var changedFileCountBySession: [String: Int] = [:]
    /// Added/deleted line totals for *every* session, from the same
    /// `session.diff` snapshots as the file count. The composer pill reads
    /// the selected session's entry; the Review panel keeps computing its own
    /// filtered totals from `diffs`.
    @Published private(set) var diffLineTotalsBySession: [String: (added: Int, deleted: Int)] = [:]
    /// Per-session change card anchored to the last assistant reply. Keyed by
    /// session so a background run does not repaint the selected transcript.
    @Published private(set) var fileChangeSummaryBySession: [String: FileChangeSummary] = [:]

    /// Changed-file count for a session, for the sidebar badge (`0` = no badge).
    func changedFileCount(for sessionID: String) -> Int {
        changedFileCountBySession[sessionID] ?? 0
    }

    /// Added/deleted line counts for the session's change pill. Missing
    /// snapshots read as zero, so the pill never appears for unchanged work.
    func diffLineTotals(for sessionID: String) -> (added: Int, deleted: Int) {
        diffLineTotalsBySession[sessionID] ?? (added: 0, deleted: 0)
    }

    /// Change card for a transcript row, if the latest diff snapshot belongs
    /// to that reply. Keeping the message id in the summary means a new turn
    /// does not attach the previous turn's card to itself.
    func fileChangeSummary(for sessionID: String, messageID: String) -> FileChangeSummary? {
        guard let summary = fileChangeSummaryBySession[sessionID],
              summary.messageID == messageID else { return nil }
        return summary
    }

    /// Single source of truth for applying a session's diff snapshot. Always
    /// records the changed-file count (drives the sidebar badge for both the
    /// SSE `session.diff` path and a REST `loadDiff`), and materializes the full
    /// `diffs` list only for the selected session. Keeping both entry points on
    /// this one helper prevents the badge from going stale when a diff arrives
    /// via `loadDiff` instead of the event stream.
    func applyDiffSnapshot(_ files: [FileDiff], for sessionID: String) {
        changedFileCountBySession[sessionID] = files.count
        diffLineTotalsBySession[sessionID] = files.reduce(into: (added: 0, deleted: 0)) { totals, file in
            totals.added += file.safeAdditions
            totals.deleted += file.safeDeletions
        }
        if sessionID == selectedSessionID {
            diffs = files
            if !files.isEmpty,
               let anchorID = messages.last(where: { $0.info.role == "assistant" })?.id {
                fileChangeSummaryBySession[sessionID] = FileChangeSummary(
                    messageID: anchorID,
                    files: files
                )
            } else {
                fileChangeSummaryBySession.removeValue(forKey: sessionID)
            }
        }
    }

    /// Compaction is a per-session operation: switching conversations while
    /// one is still running must not clear the other's in-progress state.
    /// `isCompacting` is published explicitly alongside the set: a computed
    /// view over a private @Published set emits no notification of its own,
    /// so SwiftUI would not update the button label/disabled state.
    @Published private var compactingSessionIDs: Set<String> = []
    @Published var isCompacting: Bool = false {
        didSet {
            // Keep the per-session source of truth in sync when callers set
            // the published flag directly (tests and legacy UI bindings).
            guard let id = selectedSessionID else { return }
            if isCompacting {
                compactingSessionIDs.insert(id)
            } else {
                compactingSessionIDs.remove(id)
            }
        }
    }

    private func syncIsCompacting() {
        guard let id = selectedSessionID else {
            if isCompacting { isCompacting = false }
            return
        }
        let value = compactingSessionIDs.contains(id)
        if isCompacting != value { isCompacting = value }
    }
    /// Pending "agent asks the user" requests, from question.asked events.
    @Published var pendingQuestions: [UserQuestionRequest] = [] {
        didSet { pendingRequestsRevision &+= 1 }
    }
    /// In-progress answers keyed by request id. Views are reused by SwiftUI;
    /// without this a second ask inherits the first ask's selections.
    private var questionDrafts: [String: QuestionDraft] = [:]

    func setCompactingForTesting(_ value: Bool, for sessionID: String) {
        updateCompacting(value, for: sessionID)
    }

    private func updateCompacting(_ value: Bool, for sessionID: String) {
        if value {
            compactingSessionIDs.insert(sessionID)
        } else {
            compactingSessionIDs.remove(sessionID)
        }
        syncIsCompacting()
    }

    func isCompacting(for sessionID: String) -> Bool {
        compactingSessionIDs.contains(sessionID)
    }

    /// SwiftUI observes @Published properties, not computed mirrors of them.
    /// Keep the per-session set as the source of truth and publish the value
    /// for whichever session is visible whenever it changes.
    func setCompacting(_ value: Bool) {
        guard let id = selectedSessionID else { return }
        updateCompacting(value, for: id)
    }

    func questionDraft(for id: String) -> QuestionDraft {
        if let draft = questionDrafts[id] { return draft }
        let draft = QuestionDraft()
        questionDrafts[id] = draft
        return draft
    }

    func updateQuestionDraft(for id: String, _ update: (QuestionDraft) -> Void) {
        let draft = questionDraft(for: id)
        update(draft)
        draft.objectWillChange.send()
    }

    func clearQuestionDraft(for id: String) {
        questionDrafts.removeValue(forKey: id)
    }

    /// Test-only assertion hook for request-keyed answer isolation.
    func questionDraftSelections(for id: String) -> [Int: [String]] {
        questionDrafts[id]?.selections ?? [:]
    }

    /// Test-only seed used by request-isolation tests; mirrors UI updates.
    func testSetQuestionDraft(for id: String, index: Int, labels: [String]) {
        updateQuestionDraft(for: id) { $0.selections[index] = labels }
    }
    /// Recently answered/rejected ids. A delayed SSE `question.asked` event
    /// must not resurrect a card the user already dismissed.
    private var dismissedQuestionIDs: [String: Date] = [:]
    private static let questionTombstoneTTL: TimeInterval = 10
    private static let maxQuestionTombstones = 256
    /// Same idea for permission replies: a refresh that races the reply must
    /// not put an already-answered permission card back on screen.
    private var dismissedPermissionIDs: [String: Date] = [:]
    private static let permissionTombstoneTTL: TimeInterval = 30
    private static let maxPermissionTombstones = 256
    /// Current git branch of the project (GET /vcs + vcs.branch.updated).
    @Published var vcsBranch: String?
    /// Aggregated usage for the project (GET /stats/usage). Owned by
    /// `UsageStore`; this passthrough plus the forwarded `objectWillChange`
    /// (wired in `init`) keeps existing `store.usage` observers working.
    let usageStore = UsageStore()
    var usage: UsageSummary? { usageStore.summary }
    /// Retains Combine subscriptions that forward a sub-store's changes into
    /// this store's `objectWillChange` (so SwiftUI observers of `SessionStore`
    /// still update when only the sub-store changed).
    private var cancellables = Set<AnyCancellable>()
    /// Slash commands, skills, and MCP prompts (GET /command).
    @Published private(set) var commands: [DevCommand] = []
    /// Per-session activity ("busy"/"retry"/"idle") from session.status events,
    /// for sidebar indicators across all sessions.
    @Published private(set) var sessionStatuses: [String: String] = [:]
    /// Prompts queued while the selected session is generating; flushed on idle.
    @Published private(set) var queuedPrompts: [QueuedPrompt] = []
    /// The server reported a newer deveco version (installation.update-available).
    @Published var updateAvailable = false
    /// deveco blocks model calls until its product agreement is accepted.
    @Published private(set) var productAgreement: ProductAgreement?
    @Published private(set) var needsConsent = false
    @Published private(set) var isAcceptingConsent = false
    /// Session-scoped errors shown inside the conversation (with Retry).
    /// Keeping the dictionary means a background failure is still visible
    /// after the user switches to that session later.
    @Published private var inlineErrorsBySession: [String: InlineError] = [:]
    var inlineError: InlineError? {
        guard let id = selectedSessionID else { return nil }
        return inlineErrorsBySession[id]
    }
    /// Background sessions that finished while another conversation was open.
    @Published private(set) var unreadSessionIDs: Set<String> = []
    /// Last time streaming activity (delta/updated) reached the store —
    /// drives the stuck-detection hint in the generating indicator.
    @Published private(set) var lastStreamActivity = Date()
    /// Activity is per session: a busy background conversation must not keep
    /// resetting the visible session's stall timer.
    private var lastStreamActivityBySession: [String: Date] = [:]
    /// A tool can legitimately run for minutes without producing text deltas.
    /// The stuck hint uses this threshold so it only flags a silent stream.
    static let streamStallThreshold: TimeInterval = 90
    var isStreamStalled: Bool {
        guard isSending, retryInfo == nil else { return false }
        return Date().timeIntervalSince(lastStreamActivity) > Self.streamStallThreshold
    }

    private func noteStreamActivity(for sessionID: String) {
        let now = Date()
        lastStreamActivityBySession[sessionID] = now
        if sessionID == selectedSessionID {
            lastStreamActivity = now
        }
    }

    func setLastStreamActivityForTesting(_ date: Date, for sessionID: String) {
        lastStreamActivityBySession[sessionID] = date
        if sessionID == selectedSessionID {
            lastStreamActivity = date
        }
    }

    /// Test-only: pin when the current run started so the fallback
    /// reconciliation can be driven without a real network send.
    func setRunStartedAtForTesting(_ date: Date, for sessionID: String) {
        runStartedAtBySession[sessionID] = date
    }

    /// Test-only: seed run state without starting a real server request.
    func markActiveForTesting(_ sessionID: String, aborting: Bool = false) {
        activeSessionIDs.insert(sessionID)
        // Tests seed a transcript whose completion marker stands for the run
        // they just marked active. `.distantPast` keeps the "any completed
        // tail finishes this run" behavior for them; a real send overwrites
        // this with its own wall-clock start below.
        if runStartedAtBySession[sessionID] == nil {
            runStartedAtBySession[sessionID] = .distantPast
        }
        if aborting {
            abortingSessionIDs.insert(sessionID)
        } else {
            abortingSessionIDs.remove(sessionID)
        }
    }

    func isAbortingForTesting(_ sessionID: String) -> Bool {
        abortingSessionIDs.contains(sessionID)
    }

    /// Test-only: stand in for an abort POST that has not returned yet.
    func markAbortRequestPendingForTesting(_ sessionID: String) {
        _ = beginAbortRequest(sessionID, clearQueue: false)
        abortingSessionIDs.insert(sessionID)
    }

    /// Test-only: mirror the abort request's final cleanup in performAbort.
    func completeAbortForTesting(_ sessionID: String) {
        finishRun(sessionID)
        let isLast = (abortRequestsBySession[sessionID]?.pendingCount ?? 0) <= 1
        endAbortRequest(sessionID)
        if isLast {
            abortingSessionIDs.remove(sessionID)
        }
    }

    func pendingAbortCountForTesting(_ sessionID: String) -> Int {
        abortRequestsBySession[sessionID]?.pendingCount ?? 0
    }

    /// Test-only hook for the fallback poll's per-session stall decision.
    /// Mirrors the check in `startFallbackPolling` without a 6s timer or a
    /// real snapshot request.
    func isFallbackStalledForTesting(_ sessionID: String) -> Bool {
        isFallbackStalled(sessionID)
    }

    private func isFallbackStalled(_ sessionID: String) -> Bool {
        let activity = lastStreamActivityBySession[sessionID] ?? lastStreamActivity
        return Date().timeIntervalSince(activity) > Self.streamStallThreshold
    }

    /// Test-only: seed a visible snapshot with `time.completed` so the
    /// fallback self-heal can be asserted without a server.
    func setCompletedSnapshotForTesting(_ sessionID: String) throws {
        let json = #"{"info":{"id":"m_done","role":"assistant","time":{"created":1,"completed":2}},"parts":[{"id":"p_done","messageID":"m_done","type":"text","text":"done"}]}"#
        let record = try JSONDecoder.deveco.decode(MessageRecord.self, from: Data(json.utf8))
        cacheMessages([record], for: sessionID)
    }

    /// Test-only version of the fallback self-heal; the real poll calls the
    /// same method after a stalled tick.
    func reconcileCompletedRunForTesting(_ sessionID: String) {
        reconcileCompletedRunIfNeeded(sessionID)
    }

    /// Test-only: seed a queued prompt without touching the composer.
    func setQueueForTesting(_ queue: [QueuedPrompt], for sessionID: String) {
        setQueue(queue, for: sessionID)
    }
    /// Attachments queued for the next prompt (pasted images as data URLs,
    /// project-local files as file URLs).
    @Published private(set) var attachments: [PendingAttachment] = []
    private var attachmentsBySession: [String: [PendingAttachment]] = [:]

    /// Images above this size get downscaled before sending.
    static let maxImageBytes = 1_500_000
    private static let maxImageDimension: CGFloat = 1568

    /// Adds a pasted image; sent inline as a data URL — no files written.
    /// Oversized images are downscaled (longest side ≤ 1568, JPEG 0.85);
    /// if compression fails the original is sent and the user is warned.
    func addImageAttachment(data: Data, filename: String? = nil) {
        guard selectedSessionID != nil else { return }
        var payload = data
        var mime = "image/png"
        if data.count > Self.maxImageBytes {
            if let compressed = Self.downscaledImage(from: data) {
                payload = compressed
                mime = "image/jpeg"
            } else if NSImage(data: data) == nil {
                errorMessage = NSLocalizedString(
                    "Couldn't read the pasted image — it will be sent as raw bytes.",
                    comment: ""
                )
            } else {
                errorMessage = NSLocalizedString(
                    "Couldn't compress the large image; sending the original.",
                    comment: ""
                )
            }
        }
        appendAttachment(PendingAttachment(
            mime: mime,
            filename: filename,
            url: "data:\(mime);base64," + payload.base64EncodedString(),
            thumbnail: Self.thumbnailData(from: payload)
        ))
    }

    /// Downscale helper. Uses **pixel** dimensions (cgImage) rather than
    /// NSImage.size (points): on Retina displays points are half the pixels,
    /// which used to let a 3136px output slip past the 1568 cap.
    /// nil = keep the original (too small or decode failed).
    static func downscaledImage(from data: Data) -> Data? {
        guard let resized = scaledPixelImage(from: data, maxDimension: maxImageDimension) else { return nil }
        guard let tiff = resized.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]),
              jpeg.count < data.count else { return nil }
        return jpeg
    }

    /// Tiny preview for the attachment chip.
    static func thumbnailData(from data: Data) -> Data? {
        guard let resized = scaledPixelImage(from: data, maxDimension: 64) else { return nil }
        guard let tiff = resized.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return png
    }

    /// High-quality resample bounded by pixel dimensions; nil when the source
    /// already fits (or decode failed).
    private static func scaledPixelImage(from data: Data, maxDimension: CGFloat) -> NSImage? {
        guard let image = NSImage(data: data),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let pixelWidth = CGFloat(cgImage.width)
        let pixelHeight = CGFloat(cgImage.height)
        let longest = max(pixelWidth, pixelHeight)
        guard longest > maxDimension else { return nil }
        let scale = maxDimension / longest
        let newWidth = max(1, Int((pixelWidth * scale).rounded()))
        let newHeight = max(1, Int((pixelHeight * scale).rounded()))
        guard let context = CGContext(
            data: nil, width: newWidth, height: newHeight,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
        guard let resized = context.makeImage() else { return nil }
        // 1:1 points-to-pixels so downstream size checks see true pixel dims.
        return NSImage(cgImage: resized, size: NSSize(width: newWidth, height: newHeight))
    }

    /// Adds a file reference. The server only reads paths inside the project
    /// root (verified live), so the caller validates before calling.
    func addFileAttachment(url: URL) {
        guard selectedSessionID != nil else { return }
        let mime: String = {
            switch url.pathExtension.lowercased() {
            case "png": return "image/png"
            case "jpg", "jpeg": return "image/jpeg"
            case "gif": return "image/gif"
            case "webp": return "image/webp"
            case "pdf": return "application/pdf"
            case "txt", "md": return "text/plain"
            default: return "application/octet-stream"
            }
        }()
        appendAttachment(PendingAttachment(
            mime: mime,
            filename: url.lastPathComponent,
            url: url.absoluteString,
            thumbnail: nil
        ))
    }

    /// Rebuilds the chip preview when an attachment is restored from history
    /// (edit & resend). Pasted images carry a `data:` URL, so the bytes are
    /// available without touching disk; project files have no inline preview.
    static func attachmentThumbnail(url: String, mime: String?) -> Data? {
        guard (mime ?? "").hasPrefix("image/"), url.hasPrefix("data:") else { return nil }
        guard let dataURL = URL(string: url),
              let data = try? Data(contentsOf: dataURL) else { return nil }
        return thumbnailData(from: data)
    }

    func removeAttachment(_ attachment: PendingAttachment) {
        guard let id = selectedSessionID else { return }
        attachments.removeAll { $0.id == attachment.id }
        attachmentsBySession[id] = attachments
    }

    private func appendAttachment(_ attachment: PendingAttachment) {
        guard let id = selectedSessionID else { return }
        attachments.append(attachment)
        attachmentsBySession[id] = attachments
        invalidateBlankNewSessionState()
    }

    struct InlineError: Identifiable, Equatable {
        let id = UUID()
        let sessionID: String
        let message: String
        var kind: FailureKind = .unknown
        /// Transcript tail when the failure was recorded. A later assistant
        /// turn replaces it, which means the retry succeeded.
        var tailMessageID: String?
    }

    /// One compact sidebar indicator, in user-priority order. A blocked
    /// permission/question or a failure is more important than activity.
    struct SessionIndicator: Equatable {
        enum Kind: Equatable {
            case permission
            case question
            case failed
            case retry
            case busy
            case unread
        }

        let kind: Kind
        let count: Int
    }

    /// Per-session counts of the two pending lists, rebuilt only when either
    /// list changes. The sidebar asks for an indicator once per visible row on
    /// every body evaluation, so filtering both arrays per row per frame made
    /// a streaming reply cost O(rows × pending) on the main thread.
    private var pendingCountsCache: (revision: Int, permissions: [String: Int], questions: [String: Int])?

    private func pendingCounts() -> (permissions: [String: Int], questions: [String: Int]) {
        if let cached = pendingCountsCache, cached.revision == pendingRequestsRevision {
            return (cached.permissions, cached.questions)
        }
        var permissions: [String: Int] = [:]
        for request in pendingPermissions { permissions[request.sessionID, default: 0] += 1 }
        var questions: [String: Int] = [:]
        for request in pendingQuestions { questions[request.sessionID, default: 0] += 1 }
        pendingCountsCache = (pendingRequestsRevision, permissions, questions)
        return (permissions, questions)
    }

    func indicator(for sessionID: String) -> SessionIndicator? {
        let counts = pendingCounts()
        let permissions = counts.permissions[sessionID] ?? 0
        if permissions > 0 {
            return SessionIndicator(kind: .permission, count: permissions)
        }
        let questions = counts.questions[sessionID] ?? 0
        if questions > 0 {
            return SessionIndicator(kind: .question, count: questions)
        }
        if inlineErrorsBySession[sessionID] != nil {
            return SessionIndicator(kind: .failed, count: 1)
        }
        if sessionStatuses[sessionID] == "retry" {
            return SessionIndicator(kind: .retry, count: 1)
        }
        if activeSessionIDs.contains(sessionID) {
            return SessionIndicator(kind: .busy, count: 1)
        }
        if unreadSessionIDs.contains(sessionID) {
            return SessionIndicator(kind: .unread, count: 1)
        }
        return nil
    }

    /// True while the event stream is down and reconnect attempts are pending;
    /// drives the connection status strip.
    @Published private(set) var isReconnecting = false
    /// The server rejected the SSE request (401/404/non-SSE response). Blindly
    /// reconnecting would spin forever with no diagnosis, so wait for an
    /// explicit retry from the user.
    @Published private(set) var streamRejected = false
    /// How many reconnect attempts have been made since the stream dropped.
    var reconnectAttemptCount: Int { reconnectAttempts }
    /// Changes whenever code assigns `draft` (send/clear, session switch,
    /// history recall, edit & resend). NSTextView uses this token to
    /// distinguish a real external replacement from a stale SwiftUI render
    /// of user typing. A UUID avoids the wraparound hazard of an Int counter.
    /// The token lives on `ComposerModel`; forwarding it keeps the store API
    /// (and its tests) unchanged without republishing on every replacement.
    var draftToken: UUID { composer.token }
    /// The draft lives in its own observable object so a keystroke does not
    /// invalidate every view observing the session store. This passthrough
    /// keeps the existing store API (send, history, tests) unchanged.
    let composer = ComposerModel()
    var draft: String {
        get { composer.draft }
        set { composer.draft = newValue }
    }

    func bumpDraftToken() { composer.bumpToken() }

    /// Bumped when the store filled the composer on the user's behalf and the
    /// input should take focus. `draftToken` alone cannot express this: it also
    /// changes for programmatic clears, and stealing focus then would fight
    /// the user. ChatView watches this and bumps its focus trigger.
    @Published private(set) var composerFocusToken = UUID()

    func requestComposerFocus() { composerFocusToken = UUID() }
    /// Suppresses persistence while the store itself restores a pick (launch,
    /// session switch, server-remembered model). Only an explicit user pick
    /// should become an entry in `modelsBySession`; otherwise a restored
    /// fallback gets frozen as a local pick and later server updates stop
    /// applying.
    private var isApplyingProgrammaticModel = false
    @Published var selectedModel: String? {
        didSet {
            if oldValue != selectedModel {
                selectedVariant = nil
            }
            if !isApplyingProgrammaticModel {
                stashModelForSelectedSession()
            }
        }
    }
    /// Reasoning-effort style variant for the selected model (nil = default).
    @Published var selectedVariant: String? {
        didSet {
            if !isApplyingProgrammaticModel {
                stashVariantForSelectedSession()
            }
        }
    }
    /// DevEco Code agent/mode for the selected session (build, plan, goal, ask…).
    /// nil lets the server use its default agent.
    @Published var selectedAgent: String? {
        didSet {
            if !isApplyingProgrammaticModel {
                stashAgentForSelectedSession()
            }
        }
    }
    // Internal (not private) so the Diff/VCS methods can live in
    // `SessionStore+Diff.swift` without exposing anything outside the module.
    var api: APIClient?
    var apiForTools: APIClient? { api }
    /// The sidebar keeps its rows across a disconnect so the user can still
    /// read them; the composer must not pretend it can send.
    var isConnected: Bool { api != nil }
    func setToolError(_ message: String) { errorMessage = message }
    var fallbackDirectory: String?
    var currentDirectory: String? {
        if let directory = selectedSession?.directory, !directory.isEmpty { return directory }
        if let directory = fallbackDirectory, !directory.isEmpty { return directory }
        return nil
    }
    let eventStream = EventStream()
    private var retryTask: Task<Void, Never>?
    private var pollTasksBySession: [String: Task<Void, Never>] = [:]
    /// 后台会话在 idle 时抓取的消息快照。切回该会话时先展示缓存，
    /// 避免 SSE 增量因 `sessionID != selectedSessionID` 被丢弃后只显示空态。
    private var messagesCacheBySession: [String: [MessageRecord]] = [:]
    /// Last-write order for evicting the least-recently cached snapshot.
    /// `Dictionary.keys.first` is arbitrary and could evict the session the
    /// user is about to return to.
    private var messageCacheOrder: [String: UInt64] = [:]
    private var messageCacheClock: UInt64 = 0
    /// Message snapshots are only a fast first-paint cache. Keep the newest
    /// few; everything else is re-fetched from the server on demand instead
    /// of growing one full transcript copy per visited session.
    private static let maxMessageCacheEntries = 8
    private static let maxMessageCacheCharacters = 400_000
    private var messageCacheCharacters = 0

    private func cacheMessages(_ messages: [MessageRecord], for id: String) {
        // A snapshot that lands after the delete must not re-create the
        // per-session cache entry (it would leak memory and make a later
        // session with the same id show a stale transcript).
        guard !isDeleted(id) else { return }
        let characters = messages.reduce(0) { total, message in
            total + message.parts.reduce(0) { $0 + ($1.text?.count ?? 0) }
        }
        // A single oversized transcript must not break the global character
        // budget; it is re-fetched from the server when selected.
        guard characters <= Self.maxMessageCacheCharacters else { return }
        if messagesCacheBySession[id] == nil {
            evictOldestMessageCache(keeping: id, requiredCharacters: characters)
        } else {
            messageCacheCharacters -= cachedMessageCharacters(for: id)
        }
        messageCacheClock &+= 1
        messageCacheOrder[id] = messageCacheClock
        messagesCacheBySession[id] = messages
        messageCacheCharacters += characters
    }

    private func cachedMessageCharacters(for id: String) -> Int {
        messagesCacheBySession[id]?.reduce(0) { total, message in
            total + message.parts.reduce(0) { $0 + ($1.text?.count ?? 0) }
        } ?? 0
    }

    func messageCacheEntryCountForTesting() -> Int {
        messagesCacheBySession.count
    }

    var messageCacheCharactersForTesting: Int { messageCacheCharacters }

    static var maxMessageCacheEntriesForTesting: Int { maxMessageCacheEntries }

    func cacheMessagesForTesting(_ messages: [MessageRecord], for id: String) {
        cacheMessages(messages, for: id)
    }

    private func evictOldestMessageCache(keeping id: String, requiredCharacters: Int = 0) {
        while messagesCacheBySession.count >= Self.maxMessageCacheEntries
            || messageCacheCharacters + requiredCharacters > Self.maxMessageCacheCharacters {
            var candidate: String?
            var oldest = UInt64.max
            for (key, stamp) in messageCacheOrder where key != id {
                if stamp < oldest {
                    oldest = stamp
                    candidate = key
                }
            }
            if candidate == nil {
                candidate = messagesCacheBySession.keys.first { $0 != id }
            }
            guard let candidate else { return }
            messageCacheCharacters -= cachedMessageCharacters(for: candidate)
            messagesCacheBySession.removeValue(forKey: candidate)
            messageCacheOrder.removeValue(forKey: candidate)
        }
    }

    private func clearMessageCache() {
        messagesCacheBySession.removeAll()
        messageCacheOrder.removeAll()
        messageCacheCharacters = 0
    }

    private var reconnectAttempts = 0
    /// Invalidates reconnect closures that were scheduled before a healthy
    /// connection or an explicit foreground check took over.
    private var reconnectGeneration = 0
    /// A Stop request must invalidate every already-scheduled retry even if
    /// `finishRun` clears the abort flag before the timer wakes up.
    private var abortGenerationBySession: [String: Int] = [:]
    /// Wall-clock start of the current run, per session. The fallback poll
    /// uses it to tell this run's `time.completed` marker from an older
    /// assistant message that still sits at the transcript tail while the new
    /// reply has not been persisted yet (common right after a reconnect).
    private var runStartedAtBySession: [String: Date] = [:]
    private struct AbortRequestState {
        var pendingCount = 0
        var latestSequence: UInt64 = 0
        var latestClearsQueue = false
    }

    private struct AbortOutcome {
        let isLatest: Bool
        let latestClearsQueue: Bool
    }

    /// Abort POSTs still in flight, per session. A plain Set let the first
    /// completion release `abortingSessionIDs` while a second POST was still
    /// pending, so a queued prompt could race the server-side abort. The
    /// latest sequence also lets `sendQueuedNow` detect that a newer abort
    /// superseded its own request.
    private var abortRequestsBySession: [String: AbortRequestState] = [:]

    private func beginAbortRequest(_ sessionID: String, clearQueue: Bool) -> UInt64 {
        var state = abortRequestsBySession[sessionID] ?? AbortRequestState()
        state.pendingCount += 1
        state.latestSequence &+= 1
        state.latestClearsQueue = clearQueue
        abortRequestsBySession[sessionID] = state
        return state.latestSequence
    }

    private func endAbortRequest(_ sessionID: String) {
        guard var state = abortRequestsBySession[sessionID] else { return }
        state.pendingCount = max(0, state.pendingCount - 1)
        if state.pendingCount == 0 {
            abortRequestsBySession.removeValue(forKey: sessionID)
        } else {
            abortRequestsBySession[sessionID] = state
        }
    }

    private func hasPendingAbortRequest(_ sessionID: String) -> Bool {
        (abortRequestsBySession[sessionID]?.pendingCount ?? 0) > 0
    }

    private func isLatestAbortRequest(_ sessionID: String, sequence: UInt64) -> Bool {
        abortRequestsBySession[sessionID]?.latestSequence == sequence
    }

    /// Sessions removed from this store. A `prompt_async`/`abort`/snapshot
    /// task can outlive the delete that invalidated it; these tombstones let
    /// the late continuation distinguish "still exists, just not selected"
    /// from "deleted, never send or recreate local state for it".
    ///
    /// Kept separately from `sessions` because tests and the optimistic create
    /// path use a selected id before the server list contains it. Tombstones
    /// live for the current server connection and are cleared on disconnect:
    /// a restored data directory can legitimately reuse an id.
    private var deletedSessionIDs: Set<String> = []
    /// A selected session that dropped out of the server's list snapshot.
    /// The selection and draft are kept on purpose, but sending to it would
    /// 404 and clear the composer, so `send()` refuses until it returns or
    /// the user picks another conversation.
    @Published private var vanishedSelectedSessionID: String?

    /// True only while the selected row is the server-created, completely
    /// untouched "New session" stub. It is cleared as soon as the user sends,
    /// types, attaches, queues, renames, or the server assigns a real title.
    private var selectedSessionIsBlankNewSession = false
    /// True while the selected row exists only as a local placeholder: the
    /// server's latest list did not contain it. The pane must say so instead
    /// of offering the "start a conversation" starter prompts.
    var isSelectedSessionVanished: Bool {
        guard let id = selectedSessionID else { return false }
        return vanishedSelectedSessionID == id
    }
    /// Monotonic request id for `refresh()`. Only the newest snapshot may
    /// replace the session list; an older response can predate a deletion.
    private var refreshGeneration: UInt64 = 0
    /// Bumps on every server connect/disconnect. Project-wide snapshots (VCS,
    /// usage, commands, agreement) have no session id to compare, so they use
    /// this to drop responses that belong to a previous server.
    // Internal for the cross-file Diff/VCS extension (see `api`).
    var connectionGeneration: UInt64 = 0
    /// Test-only way to emulate a frame that was already queued on the old
    /// socket when `connect`/`disconnect` bumped the generation.
    func handleStaleEventForTesting(_ event: DevEvent, generation: UInt64) {
        guard generation == connectionGeneration else { return }
        handle(event)
    }
    /// Test-only hook: mirrors a scheduled auto retry without making a real
    /// network request. Returns whether the retry survived generation checks.
    func testAutoRetrySurvives(sessionID: String, generation: Int) -> Bool {
        !abortingSessionIDs.contains(sessionID)
            && abortGenerationBySession[sessionID] == generation
    }

    func pendingDeltaBytesForTesting(partID: String, messageID: String = "msg_test") -> Int {
        pendingDeltaByKey[DeltaKey(messageID: messageID, partID: partID)]?.utf8.count ?? 0
    }

    func setBlankNewSessionStateForTesting(_ isBlank: Bool, sessionID: String) {
        selectedSessionID = sessionID
        selectedSessionIsBlankNewSession = isBlank
    }

    func appendForTesting(_ delta: String, partID: String, messageID: String = "msg_test") {
        append(delta, to: partID, in: messageID, sessionID: selectedSessionID ?? "test")
    }

    func flushDeltasForTesting() {
        flushDeltas()
    }

    func testAbortGeneration(for sessionID: String) -> Int {
        abortGenerationBySession[sessionID] ?? 0
    }

    /// Test-only: whether `abortGenerationBySession` still holds an entry for
    /// this session. Guards the leak fix: a deleted/vanished session must
    /// leave no key behind.
    func isAbortGenerationTrackedForTesting(_ sessionID: String) -> Bool {
        abortGenerationBySession[sessionID] != nil
    }

    /// Test-only: whether `runStartedAtBySession` still holds an entry.
    func isRunStartedTrackedForTesting(_ sessionID: String) -> Bool {
        runStartedAtBySession[sessionID] != nil
    }

    /// Test-only: drive the per-server stale-state wipe without a live socket.
    func clearStaleServerStateForTesting() {
        clearStaleServerState()
    }

    func finishRunForTesting(_ sessionID: String) {
        finishRun(sessionID)
    }

    func markSessionDeletedForTesting(_ sessionID: String) {
        applyDeletion(of: sessionID)
    }

    func setRetryBadgeForTesting(_ sessionID: String) {
        retryInfoBySession[sessionID] = "retry"
    }

    func isRetryBadgeTrackedForTesting(_ sessionID: String) -> Bool {
        retryInfoBySession[sessionID] != nil
    }

    func isSessionDeletedForTesting(_ sessionID: String) -> Bool {
        deletedSessionIDs.contains(sessionID)
    }

    func forgetVanishedSessionForTesting(_ sessionID: String) {
        forgetVanishedSession(sessionID)
    }

    /// Test-only: the per-session collections `purgeRuntimeState` owns.
    /// Returning keys instead of values keeps the seam cheap and lets a test
    /// assert that deletion/vanish leaves no trace of the removed id.
    func perSessionRuntimeKeysForTesting() -> [String: Set<String>] {
        [
            "pollTasks": Set(pollTasksBySession.keys),
            "messageLoadTasks": Set(messageLoadTasks.keys),
            "autoRetryTasks": Set(autoRetryTasksBySession.keys),
            "autoRetryCount": Set(autoRetryCountBySession.keys),
            "active": activeSessionIDs,
            "aborting": abortingSessionIDs,
            "abortRequests": Set(abortRequestsBySession.keys),
            "retryInfo": Set(retryInfoBySession.keys),
            "unread": unreadSessionIDs,
            "inlineErrors": Set(inlineErrorsBySession.keys),
            "sessionStatuses": Set(sessionStatuses.keys),
            "lastStreamActivity": Set(lastStreamActivityBySession.keys),
            "runStartedAt": Set(runStartedAtBySession.keys),
            "compacting": compactingSessionIDs,
            "lastSentPrompt": Set(lastSentPromptBySession.keys),
            "abortGeneration": Set(abortGenerationBySession.keys),
            "autoTitleInFlight": autoTitleInFlight,
            "changedFileCount": Set(changedFileCountBySession.keys),
            "diffLineTotals": Set(diffLineTotalsBySession.keys),
            "fileChangeSummary": Set(fileChangeSummaryBySession.keys),
        ]
    }

    func seedAutoRetryForTesting(_ sessionID: String) {
        autoRetryCountBySession[sessionID] = 1
        autoRetryTasksBySession[sessionID] = Task {}
        retryInfoBySession[sessionID] = "retry"
    }

    func isAutoRetryTrackedForTesting(_ sessionID: String) -> Bool {
        autoRetryTasksBySession[sessionID] != nil
            || autoRetryCountBySession[sessionID] != nil
    }

    func setLastSentPromptForTesting(_ prompt: PromptSnapshot, for sessionID: String) {
        lastSentPromptBySession[sessionID] = prompt
    }

    func isLastSentPromptTrackedForTesting(_ sessionID: String) -> Bool {
        lastSentPromptBySession[sessionID] != nil
    }

    @discardableResult
    func performSendForTesting(_ prompt: PromptSnapshot, sessionID: String) -> Bool {
        performSend(prompt, sessionID: sessionID)
    }

    func isPermissionReplyDismissedForTesting(_ requestID: String) -> Bool {
        dismissedPermissionIDs[requestID] != nil
    }

    /// Mirrors the question branch: a reply ("once"/"always"/"reject") records
    /// a tombstone so a replayed `permission.asked` frame cannot revive the
    /// card and fire the 10-second notification a second time.
    private func isPermissionDismissed(_ id: String) -> Bool {
        guard let dismissedAt = dismissedPermissionIDs[id] else { return false }
        return Date().timeIntervalSince(dismissedAt) < Self.permissionTombstoneTTL
    }

    // Internal for the cross-file Diff/VCS extension (see `api`).
    func isDeleted(_ sessionID: String) -> Bool {
        deletedSessionIDs.contains(sessionID)
    }
    /// Drafts stashed per session so switching preserves in-progress text.
    private var draftsBySession: [String: String] = AppSettings.sessionDrafts
    private var draftPersistTask: Task<Void, Never>?
    /// Queues stashed per session (only the selected session's is published).
    private var queuesBySession: [String: [QueuedPrompt]] = [:]
    /// Per-session model/variant picks, restored on switch and persisted
    /// across restarts (AppSettings.sessionModels/sessionVariants).
    private var modelsBySession: [String: String] = AppSettings.sessionModels
    private var variantsBySession: [String: String] = AppSettings.sessionVariants
    private var agentsBySession: [String: String] = AppSettings.sessionAgents
    /// The server's configured default model ("providerID/modelID"), mirroring
    /// GET /config's `model`. Used when a session has no explicit pick so new
    /// sessions show (and send) the real model instead of "Server default".
    var serverDefaultModel = ""
    /// Every model id ("providerID/modelID") the server can currently run.
    /// A session's saved pick may point at a provider that has since been
    /// removed; sends must fall back instead of failing with a provider error.
    var availableModels: Set<String> = []
    private var autoTitleInFlight = Set<String>()
    private var generatedTitleInFlight: Set<String> = []
    private var generatedTitleIDsBySession: [String: String] = [:]
    private var asideTextByID: [String: String] = [:]
    private var generatedTitleRequestsByAsideID: [String: String] = [:]
    private var clientAutoTitlesBySession = AppSettings.clientAutoTitles
    private var manuallyRenamedSessionIDs = Set(AppSettings.manuallyRenamedSessionIDs)
    /// Last sent prompt per session, for exact-context retry after an error.
    private var lastSentPromptBySession: [String: PromptSnapshot] = [:]
    /// Automatic retry counter for network-class failures, per session; reset
    /// when the user sends again so a broken network can't loop forever.
    private var autoRetryCountBySession: [String: Int] = [:]
    /// Pending 2s auto-retry tasks per session. Without a handle, pressing
    /// Stop cleared `abortingSessionIDs` (via finishRun) before the timer
    /// woke up, and the retry happily sent the prompt again — Stop looked
    /// ignored. Abort/disconnect/deletion must cancel these explicitly.
    private var autoRetryTasksBySession: [String: Task<Void, Never>] = [:]
    /// Streaming deltas buffered between flushes (~120ms batches).
    /// Guard so repeated snapshot flushes cannot stack up: `loadMessages()`
    /// is called from SSE, fallback polling, and connect refresh at once.
    private var messageLoadTasks: [String: Task<Void, Never>] = [:]
    /// Identifies the latest visible-transcript load so a cancelled request's
    /// defer cannot clear the spinner while its replacement is still running.
    private var selectedMessageLoadGeneration = 0
    /// A single huge part can still hold tens of MB before it is flushed.
    /// Bound the buffered tail so a runaway server event cannot allocate
    /// without limit.
    ///
    /// Measured in characters, not bytes: the buffer is trimmed with
    /// `String.suffix`, which counts Characters. Comparing `utf8.count` against
    /// this cap let CJK/emoji text sit at roughly 3–4× the intended bound.
    private static let maxPendingDeltaCharactersPerPart = 64 * 1024
    /// How many flush cycles each buffered part has gone unresolved. A delta
    /// for a part the snapshot never creates used to be re-queued forever,
    /// keeping the 30ms timer alive for the lifetime of the app.
    /// Deltas are keyed by `(messageID, partID)` because part ids are only
    /// unique within a message; two messages can reuse the same part id and
    /// must not share a buffer.
    private struct DeltaKey: Hashable {
        let messageID: String
        let partID: String
    }
    private var pendingDeltaByKey: [DeltaKey: String] = [:]
    private var pendingDeltaAttemptsByKey: [DeltaKey: Int] = [:]
    private static let maxPendingDeltaAttempts = 4
    private var lastDeltaFlush = Date.distantPast
    private var deltaFlushTask: Task<Void, Never>?
    /// Bumped whenever a flush timer is scheduled or cancelled so a stale
    /// timer that wakes up late cannot clear the reference of a newer one.
    private var deltaFlushGeneration = 0
    /// Removes the `init()` NotificationCenter registrations on dealloc.
    private let observerBag = NotificationObserverBag()

    private static let cacheSessionsKey = "cachedSessions"
    private static let cacheSelectedKey = "cachedSelectedSession"

    deinit {
        // `EventStream` and its URLSession retain each other (URLSession keeps
        // its delegate), so a discarded store would otherwise leak the socket
        // and delegate. The app-lifetime store also disconnects on quit; this
        // is the safety net for tests and future multi-window stores.
        let stream = eventStream
        if Thread.isMainThread {
            stream.disconnect()
        } else {
            DispatchQueue.main.async { stream.disconnect() }
        }
    }

    init() {
        composer.onChange = { [weak self] text in
            self?.draftDidChange(text)
        }
        // Forward the sub-store's changes so views observing `SessionStore`
        // (rather than `usageStore` directly) still refresh when usage loads.
        usageStore.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // DiffStore needs the owning store for context reads (api, selection,
        // generation, project dir, tombstones) and its changes must repaint
        // observers of `SessionStore`'s `diffs`/`vcsStatus` passthroughs.
        diffStore.store = self
        diffStore.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // Show last known sessions immediately; the server refresh replaces
        // them once connected.
        if let data = UserDefaults.standard.data(forKey: Self.cacheSessionsKey),
           let cached = try? JSONDecoder.deveco.decode([Session].self, from: data), !cached.isEmpty {
            sessions = cached
        }
        if let id = UserDefaults.standard.string(forKey: Self.cacheSelectedKey),
           sessions.contains(where: { $0.id == id }) {
            selectedSessionID = id
            // Restore the composer pick for the session we reopen on launch.
            // Without this the selection is only in `modelsBySession` and the
            // first render falls back to the server default until a switch.
            applySelectedConfiguration(
                model: restoredModel(for: id),
                variant: variantsBySession[id].flatMap { $0.isEmpty ? nil : $0 },
                agent: agentsBySession[id].flatMap { $0.isEmpty ? nil : $0 }
            )
            draft = draftsBySession[id] ?? ""
        }
        eventStream.onEvent = { [weak self] event in
            // A socket can close while its delegate queue has already queued
            // frames for delivery. Capture the generation here so a stale
            // frame cannot mutate a newly connected server's state (e.g. a
            // queued `session.deleted` deleting a restored session with the
            // same id).
            let generation = self?.connectionGeneration
            Task { @MainActor in
                guard let self, generation == self.connectionGeneration else { return }
                self.handle(event)
            }
        }
        eventStream.onDisconnect = { [weak self] in
            Task { @MainActor in self?.scheduleReconnect() }
        }
        eventStream.onStalled = { [weak self] in
            Task { @MainActor in
                guard let self, self.api != nil else { return }
                // Force a fresh socket without clearing the session list:
                // a silent SSE connection is the classic "app froze" symptom.
                self.eventStream.shutdown()
                self.scheduleReconnect()
            }
        }
        eventStream.onFatalResponse = { [weak self] status, contentType in
            Task { @MainActor in
                guard let self else { return }
                self.streamRejected = true
                self.isReconnecting = false
                self.reconnectGeneration &+= 1
                self.retryTask?.cancel()
                self.retryTask = nil
                let code = status.map(String.init) ?? "?"
                let type = contentType.isEmpty ? "—" : contentType
                self.errorMessage = String(
                    format: NSLocalizedString(
                        "Event stream rejected (HTTP %@, %@). Check the server connection, then retry.",
                        comment: "SSE fatal response diagnosis"
                    ),
                    code, type
                )
            }
        }
        // Keep the observer tokens: without them the registrations outlive the
        // store (the blocks capture `self` weakly, so nothing keeps the store
        // alive, but NotificationCenter keeps the blocks forever).
        observerBag.add(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.recheckConnectionIfNeeded() }
            }
        )
        // 设置页撤销权限后，服务端规则是唯一真相，同步刷新本地缓存。
        observerBag.add(
            NotificationCenter.default.addObserver(
                forName: .savedPermissionsDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.savedPermissionRules = AppSettings.savedPermissionRules
                    self?.deniedPermissionRules = AppSettings.deniedPermissionRules
                }
            }
        )
    }

    func connect(baseURL: URL) {
        if let api, api.baseURL == baseURL, eventStream.isConnected { return }
        let serverChanged = api?.baseURL != baseURL
        // A pending reconnect from the previous server must not wake up later
        // and tear down this freshly connected stream.
        retryTask?.cancel()
        retryTask = nil
        reconnectGeneration &+= 1
        // A refresh from the previous API client may still be in flight; its
        // snapshot belongs to the old server and must not replace this one.
        refreshGeneration &+= 1
        connectionGeneration &+= 1
        // Switching to another server must drop per-process state (deleted
        // tombstones, run markers, errors, diff/VCS data) just like
        // `retryStreamConnection()` and `disconnect()`.
        if serverChanged {
            clearStaleServerState()
            // Pending cards are bound to request ids on the previous server.
            // Keeping them visible while the new server's refresh is in flight
            // lets the user answer a request the new process never issued.
            pendingPermissions = []
            pendingQuestions = []
            questionDrafts = [:]
        }
        api = APIClient(baseURL: baseURL)
        // A snapshot task from the previous server would otherwise be reused
        // by the next loadMessages() call (tasks are coalesced by session id)
        // and paint the old server's transcript into the new connection.
        messageLoadTasks.values.forEach { $0.cancel() }
        messageLoadTasks = [:]
        clearPendingDeltas()
        deltaFlushGeneration &+= 1
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        reconnectAttempts = 0
        isReconnecting = false
        streamRejected = false
        eventStream.connect(baseURL: baseURL)
        applyDefaultModelOnConnectIfNeeded()
        Task { await refresh() }
        Task { await refreshPendingRequests() }
        Task { await loadBranch() }
        Task { await loadUsage() }
        Task { await loadCommands() }
        Task { await loadAgreement() }
        Task { await syncSavedPermissionsFromServer() }
    }

    /// Applies the app-wide model only when no explicit per-session choice
    /// exists. An empty per-session entry is the user's deliberate
    /// "Server default" pick and must survive a reconnect.
    func applyDefaultModelOnConnectIfNeeded() {
        if selectedModel == nil {
            // An explicit "Server default" pick is stored as an empty entry
            // for the selected session. Do not let the app-wide default turn
            // that deliberate choice into a concrete model on reconnect.
            let explicitlyUsesServerDefault = selectedSessionID.map {
                modelsBySession[$0] == ""
            } ?? false
            let preferred = AppSettings.defaultSessionModel
            if !explicitlyUsesServerDefault, !preferred.isEmpty {
                applySelectedModel(preferred)
            }
        }
    }

    /// Manual recovery from a rejected SSE response (e.g. the user fixed the
    /// server or provider configuration and wants to resume without relaunch).
    func retryStreamConnection() {
        // The server may have restarted on a new port while waiting for the
        // user to retry. `api.baseURL` is the rejected URL from before that
        // restart, so use the current one whenever the server is running.
        if let currentURL = currentServerBaseURL {
            api = APIClient(baseURL: currentURL)
        }
        guard let api else { return }
        // The server may have restarted as a new process on the same port.
        // Snapshots requested from the old process must not be reused or
        // painted into the new connection.
        connectionGeneration &+= 1
        refreshGeneration &+= 1
        // The new process may have restored the same data directory. Clear the
        // tombstones and per-session run state just like `disconnect()` does,
        // otherwise deleted sessions stay invisible and abandoned runs never
        // retry until the user performs a full reconnect.
        clearStaleServerState()
        // Still-generating sessions lose their run marker when the stale
        // state is cleared. Re-arm it from the last known status so a later
        // idle event still marks unread and refreshes the cached transcript.
        let rearmed = Self.restorableActiveSessionIDs(
            statuses: sessionStatuses,
            sessions: sessions
        )
        activeSessionIDs.formUnion(rearmed)
        // Their true wall-clock start is unknown after a reconnect (the new
        // server may have restored mid-run), so seed `.distantPast`: any
        // completed tail may finish the run. Without this, the cleared marker
        // makes `completionBelongsToCurrentRun` return false and the fallback
        // self-heal never fires — the session stays "generating" forever.
        for id in rearmed where runStartedAtBySession[id] == nil {
            runStartedAtBySession[id] = .distantPast
        }
        // `clearStaleServerState()` cancelled every fallback poll task. Re-arm
        // polling for the selected busy session or a later lost idle event can
        // leave the transcript stuck in "generating" forever.
        if let selected = selectedSessionID {
            ensureFallbackPolling(for: selected)
        }
        messageLoadTasks.values.forEach { $0.cancel() }
        messageLoadTasks = [:]
        clearPendingDeltas()
        deltaFlushGeneration &+= 1
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        streamRejected = false
        errorMessage = nil
        isReconnecting = false
        reconnectAttempts = 0
        retryTask?.cancel()
        retryTask = nil
        reconnectGeneration &+= 1
        eventStream.connect(baseURL: api.baseURL)
        Task { await refresh() }
        Task { await loadMessages() }
        Task { await refreshPendingRequests() }
    }

    /// The live server's URL is published by ServerManager; SessionStore does
    /// not retain that dependency, so the address is shared through a small
    /// nonisolated hook installed by ContentView. It lets manual recovery
    /// follow a server that restarted on a different port.
    var currentServerBaseURLProvider: (() -> URL?)?
    private var currentServerBaseURL: URL? { currentServerBaseURLProvider?() }

    /// 以服务端 /api/permission/saved 为准刷新本地"Always allow"缓存，
    /// 避免设置页撤销后客户端仍按旧规则自动放行。
    private func syncSavedPermissionsFromServer() async {
        guard let api else { return }
        let generation = connectionGeneration
        do {
            let response: SavedPermissionResponse = try await api.get("api/permission/saved")
            guard generation == connectionGeneration, api === self.api else { return }
            applySavedPermissions(response.data ?? [])
        } catch {
            // 服务端不可用时保留上次缓存，不阻塞连接。
        }
    }

    /// Applies a readable saved-permission payload to both the durable cache
    /// and the published mirrors. An unreadable payload keeps the local rules
    /// instead of erasing them.
    private func applySavedPermissions(_ saved: [SavedPermission]) {
        guard let rules = SavedPermission.rules(from: saved) else { return }
        AppSettings.applyServerSavedRules(rules)
        savedPermissionRules = AppSettings.savedPermissionRules
        deniedPermissionRules = AppSettings.deniedPermissionRules
    }

    /// State that only has meaning for one live server process. Both a full
    /// disconnect and a manual stream retry must clear it: a restored data
    /// directory can reuse the same session/request ids, and leaving a
    /// tombstone behind makes those ids permanently invisible.
    private func clearStaleServerState() {
        deletedSessionIDs.removeAll()
        vanishedSelectedSessionID = nil
        notifiedPermissionIDs.removeAll()
        activeSessionIDs = []
        abortingSessionIDs = []
        abortRequestsBySession.removeAll()
        pollTasksBySession.values.forEach { $0.cancel() }
        pollTasksBySession = [:]
        autoRetryCountBySession = [:]
        autoRetryTasksBySession.values.forEach { $0.cancel() }
        autoRetryTasksBySession = [:]
        // `runStartedAtBySession` marks the wall-clock start of a run on a
        // specific server process. A server restart reuses the same session
        // ids, so a stale start time would make `completionBelongsToCurrentRun`
        // reject the new run's reply (fallback self-heal never fires) or accept
        // the previous turn's finished reply as this run's completion.
        runStartedAtBySession.removeAll()
        abortGenerationBySession.removeAll()
        dismissedQuestionIDs.removeAll()
        dismissedPermissionIDs.removeAll()
        inlineErrorsBySession = [:]
        // Retry badges belong to a specific server process: a stale
        // "Network error — retrying…" would otherwise survive a manual
        // stream retry forever (the cancelled auto-retry tasks were the
        // only code path that removed them).
        retryInfoBySession = [:]
        // Changed-file badges are derived from this server process's
        // `session.diff` traffic; a restart must not leave stale counts on rows
        // whose ids happen to survive.
        changedFileCountBySession = [:]
        diffLineTotalsBySession = [:]
        fileChangeSummaryBySession = [:]
        // The VCS working-tree listing belongs to the previous server/project
        // too. Leaving it behind paints the old server's status and diffs in the
        // new connection's VCS tab until the user re-selects a session.
        diffStore.clearAll()
    }

    /// `clearStaleServerState()` also drops tombstones, so a deleted session's
    /// stale `busy` status would otherwise be re-armed after a manual stream
    /// retry and keep polling/send guards alive for a conversation that is no
    /// longer in the local list.
    nonisolated static func restorableActiveSessionIDs(
        statuses: [String: String],
        sessions: [Session]
    ) -> Set<String> {
        let known = Set(sessions.map(\.id))
        return Set(statuses.compactMap { id, status in
            status != "idle" && known.contains(id) ? id : nil
        })
    }

    func disconnect() {
        // Persist the live composer before the state below clears it.
        flushDrafts()
        api = nil
        eventStream.shutdown()
        // In-flight responses from the old server must not repopulate the UI
        // after the connection is gone (the next server may reuse the same
        // session ids from a restored data directory).
        refreshGeneration &+= 1
        connectionGeneration &+= 1
        clearStaleServerState()
        selectedSessionID = nil
        invalidateBlankNewSessionState()
        errorMessage = nil
        compactingSessionIDs.removeAll()
        syncIsCompacting()
        needsConsent = false
        productAgreement = nil
        isAcceptingConsent = false
        autoTitleInFlight.removeAll()
        generatedTitleInFlight.removeAll()
        generatedTitleIDsBySession.removeAll()
        asideTextByID.removeAll()
        generatedTitleRequestsByAsideID.removeAll()
        clientAutoTitlesBySession = AppSettings.clientAutoTitles
        manuallyRenamedSessionIDs = Set(AppSettings.manuallyRenamedSessionIDs)
        workPanelOpenBySession = [:]
        workPanelTabBySession = [:]
        workPanelTab = .review
        isReconnecting = false
        streamRejected = false
        retryTask?.cancel()
        retryTask = nil
        messageLoadTasks.values.forEach { $0.cancel() }
        messageLoadTasks = [:]
        clearPendingDeltas()
        lastDeltaFlush = .distantPast
        deltaFlushGeneration &+= 1
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        lastStreamActivity = Date()
        lastStreamActivityBySession.removeAll()
        runStartedAtBySession.removeAll()
        draft = ""
        attachments = []
        queuedPrompts = []
        queuesBySession = [:]
        attachmentsBySession = [:]
        sessionStatuses = [:]
        lastSentPromptBySession = [:]
        clearMessageCache()
        messages = []
        isLoadingMessages = false
        pendingPermissions = []
        pendingQuestions = []
        questionDrafts = [:]
        unreadSessionIDs = []
        todos = []
        // Clears the diff list and invalidates any in-flight `loadDiff`, whose
        // `defer` would otherwise leave the Review spinner stuck on because
        // `selectedSessionID` is nil by the time it completes.
        diffStore.clearAll()
        childSessions = []
        retryInfoBySession = [:]
        vcsBranch = nil
        usageStore.reset()
        commands = []
        bumpDraftToken()
    }

    var selectedSession: Session? {
        guard let selectedSessionID else { return nil }
        if let live = sessions.first(where: { $0.id == selectedSessionID }) {
            return live
        }
        // The row can be missing from a temporarily short server snapshot
        // while its draft is still open. Keep a placeholder so the composer
        // and its per-session state do not collapse to "no session selected".
        return Session(
            id: selectedSessionID,
            title: NSLocalizedString("Recovered draft", comment: ""),
            directory: nil,
            time: nil,
            revert: nil
        )
    }

    /// After a selected row reappears in the server list, `refresh()` must
    /// re-fetch its transcript only when nothing is painted and no snapshot
    /// is already in flight. Reloading over a live transcript would flash the
    /// cached copy; reloading while loading would duplicate the request.
    nonisolated static func shouldReloadAfterRecovery(
        recovered: String,
        selected: String?,
        messagesEmpty: Bool,
        isLoading: Bool
    ) -> Bool {
        recovered == selected && messagesEmpty && !isLoading
    }

    func refresh() async {
        guard let api else { return }
        refreshGeneration &+= 1
        let generation = refreshGeneration
        do {
            let fetched: [Session] = try await api.get("session")
            // An older response may have been read before a deletion or a
            // newer refresh; never let it replace the current list.
            guard generation == refreshGeneration, api === self.api else { return }
            let previousIDs = Set(sessions.map(\.id))
            sessions = fetched.filter { !isDeleted($0.id) }
            var changedClientTitles = false
            for index in sessions.indices where !isPlaceholderTitle(sessions[index].title) {
                if clientAutoTitlesBySession.removeValue(forKey: sessions[index].id) != nil {
                    changedClientTitles = true
                }
            }
            if changedClientTitles { AppSettings.clientAutoTitles = clientAutoTitlesBySession }
            reconcileClientTitles()
            let ids = Set(sessions.map(\.id))
            // The session came back (restore, slow snapshot): the placeholder
            // guard must stop blocking sends.
            var recoveredSelectedSession: String?
            if let vanished = vanishedSelectedSessionID, ids.contains(vanished) {
                vanishedSelectedSessionID = nil
                recoveredSelectedSession = vanished
            }
            // A session can vanish without a local delete: removed in another
            // client, or the server's data directory was restored. Its run
            // state, polling loop and unread badge must not outlive the row.
            for id in previousIDs.subtracting(ids) {
                forgetVanishedSession(id)
            }
            sessionStatuses = sessionStatuses.filter { ids.contains($0.key) }
            lastStreamActivityBySession = lastStreamActivityBySession.filter { ids.contains($0.key) }
            unreadSessionIDs.formIntersection(ids)
            inlineErrorsBySession = inlineErrorsBySession.filter { ids.contains($0.key) }
            // A row missing from one short snapshot may return after a
            // restart/restore, just like its draft. Explicit deletion already
            // removes these entries in `applyDeletion`; pruning them here made
            // a transiently short list silently discard the user's choices.
            // A session that never had an explicit local pick follows the
            // model the server remembered for it. Re-apply that after refresh
            // so reopening the app does not silently fall back to the global
            // default (the user reported this as "model not saved").
            if let id = selectedSessionID {
                applyServerModelIfUnpicked(
                    sessions.first(where: { $0.id == id })?.model?.modelID,
                    for: id
                )
            }
            // A selected session that is missing from this snapshot keeps the
            // selection and composer draft: the list can be briefly short
            // (server restart, paginated refresh) and dropping the draft here
            // threw away what the user was typing. `forgetVanishedSession`
            // already cleared its transcript and run state.
            if selectedSessionID == nil {
                autoSelectRecentSession()
            }
            // `forgetVanishedSession` blanked the transcript when the row was
            // missing. Nothing else reloads it after the row returns, so the
            // pane would keep showing "Start a conversation" for a session
            // that still has history.
            if let recovered = recoveredSelectedSession,
               Self.shouldReloadAfterRecovery(
                   recovered: recovered,
                   selected: selectedSessionID,
                   messagesEmpty: messages.isEmpty,
                   isLoading: isLoadingMessages
               ) {
                Task { await loadMessages(for: recovered) }
            }
            // Persist only after the selection points at a live session.
            persistCache()
            Task { await loadUsage() }
        } catch {
            guard generation == refreshGeneration, api === self.api else { return }
            guard case .status(404, _) = error as? APIError else {
                errorMessage = UserFacingError.message(error)
                return
            }
        }
    }

    /// Re-fetches permission/question requests that fired while the app was
    /// closed (SSE is only live while connected, so restarts miss them).
    func refreshPendingRequests() async {
        guard let api else { return }
        let generation = connectionGeneration
        let questionsAtStart = Set(pendingQuestions.map(\.id))
        let permissionsAtStart = Set(pendingPermissions.map(\.id))
        do {
            let pending: [UserQuestionRequest] = try await api.get("question")
            guard generation == connectionGeneration, api === self.api else { return }
            // The server may still report a request for a session deleted
            // locally while this fetch was in flight.
            let visibleQuestions = pending.filter { request in
                guard !isDeleted(request.sessionID) else { return false }
                guard let dismissedAt = dismissedQuestionIDs[request.id] else { return true }
                return Date().timeIntervalSince(dismissedAt) >= Self.questionTombstoneTTL
            }
            pendingQuestions = Self.reconcilePendingRequests(
                existing: pendingQuestions,
                fetched: visibleQuestions,
                arrivedDuringFetch: Set(pendingQuestions.map(\.id))
                    .subtracting(questionsAtStart)
            )
        } catch {
            // Non-fatal: the stream will deliver new asks, and the transcript
            // still shows the tool call awaiting an answer.
        }
        do {
            let pending: [PermissionRequest] = try await api.get("permission")
            guard generation == connectionGeneration, api === self.api else { return }
            let visible = pending.filter { request in
                guard !isDeleted(request.sessionID) else { return false }
                guard let dismissedAt = dismissedPermissionIDs[request.id] else { return true }
                return Date().timeIntervalSince(dismissedAt) >= Self.permissionTombstoneTTL
            }
            // Rules are client-side; a request restored from the server must
            // be answered automatically, just like an SSE ask.
            var actionable: [PermissionRequest] = []
            for request in visible {
                switch permissionRuleOutcome(request) {
                case .allow:
                    reply(to: request, reply: "once", recordDecision: false)
                case .deny:
                    reply(to: request, reply: "reject", recordDecision: false)
                case .ask:
                    actionable.append(request)
                }
            }
            let merged = Self.reconcilePendingRequests(
                existing: pendingPermissions,
                fetched: actionable,
                arrivedDuringFetch: Set(pendingPermissions.map(\.id))
                    .subtracting(permissionsAtStart)
            )
            let newRequests = merged.filter { request in
                !pendingPermissions.contains(where: { $0.id == request.id })
            }
            pendingPermissions = merged
            if let newest = newRequests.last {
                // A restored card the user can already see does not need a
                // delayed "permission needed" notification.
                if newest.sessionID != selectedSessionID {
                    schedulePermissionNotification(for: newest)
                }
            }
        } catch {
            // Same as above: SSE remains the primary path for new requests.
        }
    }

    /// The server list is authoritative, but an SSE event may insert a card
    /// while the fetch is in flight. Keep only those late arrivals; stale
    /// cards answered elsewhere disappear on refresh. Order is preserved and
    /// ids are de-duplicated.
    nonisolated static func reconcilePendingRequests<T: Identifiable>(
        existing: [T],
        fetched: [T],
        arrivedDuringFetch: Set<String>
    ) -> [T] where T.ID == String {
        var merged = existing.filter { arrivedDuringFetch.contains($0.id) }
        var seen = Set(merged.map(\.id))
        for request in fetched where seen.insert(request.id).inserted {
            merged.append(request)
        }
        return merged
    }

    /// Persists the session list and selection so restarts open instantly.
    private func persistCache() {
        if let data = try? JSONEncoder().encode(sessions) {
            UserDefaults.standard.set(data, forKey: Self.cacheSessionsKey)
        }
        UserDefaults.standard.set(selectedSessionID, forKey: Self.cacheSelectedKey)
    }

    /// Writes per-session draft text. Called on a short debounce while typing
    /// and synchronously on quit/session switch, so a crash or Cmd+Q cannot
    /// discard an in-progress message.
    private func persistDrafts() {
        draftPersistTask?.cancel()
        draftPersistTask = nil
        let nonEmpty = draftsBySession.filter { !$0.value.isEmpty }
        AppSettings.sessionDrafts = nonEmpty
    }

    private func scheduleDraftPersist() {
        draftPersistTask?.cancel()
        draftPersistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.persistDrafts()
        }
    }

    private func draftDidChange(_ text: String) {
        guard let id = selectedSessionID else { return }
        draftsBySession[id] = text
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            selectedSessionIsBlankNewSession = false
        }
        scheduleDraftPersist()
    }

    /// Flushes pending draft text before the process exits.
    func flushDrafts() {
        // The debounce may not have fired yet, and `disconnect()` clears the
        // composer. Capture the live text first so a restart or server drop
        // cannot discard what is currently on screen.
        if let id = selectedSessionID {
            draftsBySession[id] = draft
        }
        persistDrafts()
    }

    /// Server snapshots (refresh, SSE, PATCH responses) are authoritative for
    /// every field except a title we generated from the user's first prompt.
    /// Keep that prompt title visible until the user explicitly renames.
    private func reconcileClientTitles() {
        var changed = false
        for index in sessions.indices {
            let id = sessions[index].id
            guard let promptTitle = clientAutoTitlesBySession[id],
                  !manuallyRenamedSessionIDs.contains(id),
                  isPlaceholderTitle(sessions[index].title) else { continue }
            if sessions[index].title != promptTitle {
                sessions[index].title = promptTitle
                changed = true
            }
        }
        if changed { persistCache() }
    }

    func createSession() {
        if canReuseBlankSessionForNewConversation() {
            draft = ""
            bumpDraftToken()
            requestComposerFocus()
            return
        }
        guard let api else {
            errorMessage = NSLocalizedString("Not connected yet — wait for the server to start.", comment: "")
            return
        }
        let generation = connectionGeneration
        let localizedTitle = NSLocalizedString("New session", comment: "")
        let body = ["title": localizedTitle]
        Task {
            do {
                var session: Session = try await api.post("session", body: try body.jsonData())
                // A reconnect may have swapped the API client while the POST
                // was in flight; the old server's session does not belong in
                // the new server's sidebar.
                guard generation == connectionGeneration, api === self.api else { return }
                // A list refresh that started before this POST cannot contain
                // the new session; letting it land would drop the row we are
                // about to select.
                refreshGeneration &+= 1
                if session.title != localizedTitle {
                    session.title = localizedTitle
                }
                // `session.created` can arrive over SSE before this POST
                // returns. Inserting unconditionally would leave two rows
                // with the same id in the sidebar.
                upsert(session)
                select(session.id)
                selectedSessionIsBlankNewSession = true
                let defaultAccessMode = AppSettings.defaultAccessMode
                if defaultAccessMode != .ask {
                    await setAccessMode(defaultAccessMode)
                }
                requestComposerFocus()
            } catch {
                guard generation == connectionGeneration, api === self.api else { return }
                errorMessage = UserFacingError.message(error)
            }
        }
    }

    /// A freshly created, untouched session is just an empty row: reusing it
    /// avoids stacking blank "New session" entries every time the user opens
    /// the composer. The server title is the single source of truth: once a
    /// prompt or rename gives it a real title, or the server drops the row,
    /// New Session creates a fresh one. A stale local draft alone does not
    /// make the server-side session meaningful.
    func canReuseBlankSessionForNewConversation() -> Bool {
        guard let id = selectedSessionID,
              !isSelectedSessionVanished,
              let session = sessions.first(where: { $0.id == id }),
              Session.displayTitleIsPlaceholder(session.title),
              draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              messages.isEmpty,
              todos.isEmpty,
              attachments.isEmpty,
              queuedPrompts.isEmpty,
              pendingPermissions.isEmpty,
              pendingQuestions.isEmpty,
              !isSending,
              !isLoadingMessages,
              pendingDeltaBytesForTesting(partID: "") == 0 else { return false }
        return true
    }

    private func invalidateBlankNewSessionState() {
        selectedSessionIsBlankNewSession = false
    }

    func setWorkPanelTab(_ tab: WorkPanelTab) {
        workPanelTab = tab
        if let id = selectedSessionID { workPanelTabBySession[id] = tab }
    }

    func select(_ id: String) {
        guard !isDeleted(id) else { return }
        guard selectedSessionID != id else { return }
        invalidateBlankNewSessionState()
        if vanishedSelectedSessionID != id { vanishedSelectedSessionID = nil }
        let oldDraft = draft
        if let old = selectedSessionID {
            // Background fallback polling only serves the visible transcript;
            // switching away would otherwise leave a 2s idle wakeup running.
            // select() restarts it when the session comes back.
            stopPolling(for: old)
            draftsBySession[old] = draft
            persistDrafts()
            queuesBySession[old] = queuedPrompts
            attachmentsBySession[old] = attachments
            workPanelTabBySession[old] = workPanelTab
            // 切走前保存当前会话的转写，供再次切回时秒显。
            if !messages.isEmpty { cacheMessages(messages, for: old) }
        }
        unreadSessionIDs.remove(id)
        selectedSessionID = id
        // The published flag follows the visible session; the per-session set
        // is untouched so a background compaction survives the switch.
        syncIsCompacting()
        lastStreamActivity = lastStreamActivityBySession[id] ?? Date()
        if let tab = workPanelTabBySession[id] { workPanelTab = tab }
        persistCache()
        // 后台会话空闲时已抓过快照，先展示它，避免空白闪烁。
        messages = messagesCacheBySession[id] ?? []
        isLoadingMessages = true
        todos = []
        diffs = []
        isLoadingDiff = false
        childSessions = []
        clearPendingDeltas()
        draft = draftsBySession[id] ?? ""
        if draft != oldDraft { bumpDraftToken() }
        queuedPrompts = queuesBySession[id] ?? []
        attachments = attachmentsBySession[id] ?? []
        // Restore this session's model/variant pick. Capture both BEFORE any
        // assignment: setting selectedModel cascades (didSet resets
        // selectedVariant, whose didSet re-stashes) and would otherwise
        // clobber the stored variant for the new session before it's read.
        //
        // "" entry = user explicitly chose "Server default" for this session;
        // no entry = fall back to the app-wide default model.
        applySelectedConfiguration(
            model: restoredModel(for: id),
            variant: variantsBySession[id].flatMap { $0.isEmpty ? nil : $0 },
            agent: agentsBySession[id].flatMap { $0.isEmpty ? nil : $0 }
        )
        Task { await loadMessages() }
        Task { await loadTodos() }
        if activeSessionIDs.contains(id), !abortingSessionIDs.contains(id) {
            startFallbackPolling(for: id)
        }
        flushQueue(for: id)
    }

    private func stashModelForSelectedSession() {
        guard let id = selectedSessionID else { return }
        modelsBySession[id] = selectedModel ?? ""
        AppSettings.sessionModels = modelsBySession
    }

    /// Resolves the model shown for a session without turning a computed
    /// fallback into an explicit local choice. A present-but-empty entry means
    /// the user deliberately chose "Server default" and must keep overriding
    /// both the app default and the server's remembered session model.
    private func restoredModel(for id: String) -> String? {
        let serverModel = sessions.first(where: { $0.id == id })?.model?.modelID
        if let stored = modelsBySession[id] {
            guard !stored.isEmpty else { return nil }
            return resolvedModel(stored)
                ?? resolvedModel(serverModel)
                ?? resolvedModel(globalDefaultModel)
        }
        return resolvedModel(serverModel) ?? resolvedModel(globalDefaultModel)
    }

    private var globalDefaultModel: String? {
        if !AppSettings.defaultSessionModel.isEmpty {
            return AppSettings.defaultSessionModel
        }
        return serverDefaultModel.isEmpty ? nil : serverDefaultModel
    }

    /// Applies model/variant/agent values computed by the store itself
    /// (launch restore or session switch) without persisting them as explicit
    /// user picks.
    private func applySelectedConfiguration(
        model: String?,
        variant: String?,
        agent: String?
    ) {
        isApplyingProgrammaticModel = true
        selectedModel = model
        selectedVariant = variant
        selectedAgent = agent
        isApplyingProgrammaticModel = false
    }

    /// Assigns a model the store computed itself (restored session pick,
    /// app/server default, or server-remembered session model) without
    /// recording it as an explicit local choice.
    private func applySelectedModel(_ model: String?) {
        isApplyingProgrammaticModel = true
        selectedModel = model
        isApplyingProgrammaticModel = false
    }

    /// Applies the server's remembered model only while the selected session
    /// still has no explicit local pick. Testable entry point for the
    /// `refresh()` rule.
    func applyServerModelIfUnpicked(_ serverModel: String?, for sessionID: String) {
        guard sessionID == selectedSessionID,
              modelsBySession[sessionID] == nil,
              let serverModel, !serverModel.isEmpty,
              selectedModel != serverModel else { return }
        applySelectedModel(serverModel)
    }

    /// Returns a usable model id: the requested one when the server still
    /// offers it, otherwise the server/app default. `nil` only when nothing
    /// is known yet (model list not loaded), so callers keep current behavior.
    func resolvedModel(_ candidate: String?) -> String? {
        guard let candidate, !candidate.isEmpty else { return nil }
        guard !availableModels.isEmpty else { return candidate }
        if availableModels.contains(candidate) { return candidate }
        // Some older saves prefixed the provider twice ("magpie/openrouter/…").
        // Match the model-id suffix so a valid saved pick is not treated as
        // stale and silently replaced by the global default.
        if let suffixMatch = availableModels.first(where: { candidate.hasSuffix($0) }) {
            return suffixMatch
        }
        let candidateSuffix = candidate.split(separator: "/", maxSplits: 1).last.map(String.init)
        if let candidateSuffix,
           let suffixMatch = availableModels.first(where: { $0.hasSuffix("/\(candidateSuffix)") }) {
            return suffixMatch
        }
        for fallback in [AppSettings.defaultSessionModel, serverDefaultModel] where !fallback.isEmpty {
            if availableModels.contains(fallback) { return fallback }
        }
        return nil
    }

    /// After the provider/model list loads, a session may still point at a
    /// model that no longer exists. Repair the visible pick and its stored
    /// value so the composer label and the next send agree.
    func repairStaleModelSelection() {
        guard !availableModels.isEmpty, let id = selectedSessionID else { return }
        guard let stored = modelsBySession[id], !stored.isEmpty else { return }
        guard !availableModels.contains(stored) else { return }
        let repaired = resolvedModel(stored)
        modelsBySession[id] = repaired ?? ""
        AppSettings.sessionModels = modelsBySession
        if selectedModel != repaired {
            selectedModel = repaired
        }
    }

    /// Applies a model-list snapshot without treating a partially loaded
    /// provider catalog as authoritative. `ProviderStore` publishes models
    /// from config, provider catalog, and `/api/model` at different moments;
    /// repairing during those intermediate states used to overwrite a valid
    /// per-session pick with the server default on app restart.
    func updateModelCatalog(_ models: Set<String>, isComplete: Bool) {
        availableModels = models
        guard isComplete else { return }
        repairStaleModelSelection()
    }

    private func stashVariantForSelectedSession() {
        guard let id = selectedSessionID else { return }
        variantsBySession[id] = selectedVariant ?? ""
        AppSettings.sessionVariants = variantsBySession
    }

    private func stashAgentForSelectedSession() {
        guard let id = selectedSessionID else { return }
        agentsBySession[id] = selectedAgent ?? ""
        AppSettings.sessionAgents = agentsBySession
    }

    func setAgent(_ agent: String?, for sessionID: String) {
        guard sessionID == selectedSessionID else { return }
        if selectedAgent != agent {
            selectedAgent = agent
        } else {
            stashAgentForSelectedSession()
        }
    }

    private func setModel(_ model: String?, for sessionID: String) {
        guard sessionID == selectedSessionID else { return }
        if selectedModel != model {
            selectedModel = model
        } else {
            stashModelForSelectedSession()
        }
    }

    private func setVariant(_ variant: String?, for sessionID: String) {
        guard sessionID == selectedSessionID else { return }
        if selectedVariant != variant {
            selectedVariant = variant
        } else {
            stashVariantForSelectedSession()
        }
    }

    func loadTodos() async {
        guard let api, let id = selectedSessionID else { return }
        guard !isDeleted(id) else { return }
        let generation = connectionGeneration
        do {
            let fetched: [TodoItem] = try await api.get("session/\(id)/todo")
            guard generation == connectionGeneration, api === self.api,
                  id == selectedSessionID, !isDeleted(id) else { return }
            todos = fetched
        } catch {
            // Todos are optional decoration; ignore fetch failures quietly.
        }
    }

    func loadChildSessions() async {
        guard let api, let id = selectedSessionID else { return }
        guard !isDeleted(id) else { return }
        let generation = connectionGeneration
        do {
            let query = APIClient.locationQuery(directory: currentDirectory, workspace: nil)
            let fetched: [Session] = try await api.get("session/\(id)/children", query: query)
            guard generation == connectionGeneration, api === self.api,
                  selectedSessionID == id, !isDeleted(id) else { return }
            childSessions = fetched
        } catch {
            // A stale failure for the previous conversation must not clear
            // the new conversation's child list or raise its own error.
            guard generation == connectionGeneration, api === self.api,
                  selectedSessionID == id, !isDeleted(id) else { return }
            childSessions = []
            errorMessage = UserFacingError.message(error)
        }
    }

    func summarizeSelectedSession() async {
        guard let api, let id = selectedSessionID,
              let model = selectedModel,
              let slash = model.firstIndex(of: "/") else { return }
        let generation = connectionGeneration
        let providerID = String(model[model.startIndex..<slash])
        let modelID = String(model[model.index(after: slash)...])
        guard !providerID.isEmpty, !modelID.isEmpty else { return }
        do {
            let request = SessionSummarizeRequest(
                providerID: providerID,
                modelID: modelID,
                auto: true
            )
            _ = try await api.post("session/\(id)/summarize", body: try request.jsonData()) as Bool
            guard generation == connectionGeneration,
                  api === self.api,
                  id == selectedSessionID,
                  !isDeleted(id) else { return }
            await loadMessages()
        } catch {
            guard generation == connectionGeneration,
                  api === self.api,
                  id == selectedSessionID,
                  !isDeleted(id) else { return }
            errorMessage = UserFacingError.message(error)
        }
    }

    func shareSelectedSession() async {
        guard let api, let id = selectedSessionID else { return }
        let generation = connectionGeneration
        do {
            let updated: Session = try await api.post("session/\(id)/share", body: nil)
            guard generation == connectionGeneration, api === self.api else { return }
            upsert(updated)
        } catch {
            guard generation == connectionGeneration,
                  api === self.api,
                  id == selectedSessionID,
                  !isDeleted(id) else { return }
            errorMessage = UserFacingError.message(error)
        }
    }

    func unshareSelectedSession() async {
        guard let api, let id = selectedSessionID else { return }
        let generation = connectionGeneration
        do {
            let updated: Session = try await api.delete("session/\(id)/share")
            guard generation == connectionGeneration, api === self.api else { return }
            upsert(updated)
        } catch {
            guard generation == connectionGeneration,
                  api === self.api,
                  id == selectedSessionID,
                  !isDeleted(id) else { return }
            errorMessage = UserFacingError.message(error)
        }
    }

    /// Compresses the conversation context (POST /session/{id}/compact).
    /// Verified live: only the bare route exists in deveco 0.3.0 — the /api/
    /// variant answers 503.
    func compact() async {
        guard let api, let id = selectedSessionID,
              !compactingSessionIDs.contains(id) else { return }
        let generation = connectionGeneration
        updateCompacting(true, for: id)
        defer { updateCompacting(false, for: id) }
        do {
            try await api.postNoContent("session/\(id)/compact")
            guard generation == connectionGeneration,
                  api === self.api,
                  !isDeleted(id) else { return }
            if id == selectedSessionID {
                await loadMessages()
            }
        } catch {
            guard generation == connectionGeneration,
                  api === self.api,
                  id == selectedSessionID,
                  !isDeleted(id) else { return }
            errorMessage = UserFacingError.message(error)
        }
    }

    /// Rolls the session back to just before the given message.
    @discardableResult
    func revert(to message: MessageRecord) async -> Bool {
        guard let api, let id = selectedSessionID else { return false }
        let generation = connectionGeneration
        do {
            let body = ["messageID": message.id]
            let updated: Session = try await api.post("session/\(id)/revert", body: try body.jsonData())
            guard generation == connectionGeneration, api === self.api else { return false }
            guard !isDeleted(id) else { return false }
            upsert(updated)
            guard id == selectedSessionID else { return true }
            await loadMessages()
            // The rollback changes the file set; stale diffs/todos mislead.
            Task { await loadDiff() }
            Task { await loadTodos() }
            return true
        } catch {
            guard generation == connectionGeneration,
                  api === self.api,
                  id == selectedSessionID,
                  !isDeleted(id) else { return false }
            errorMessage = UserFacingError.message(error)
            return false
        }
    }

    func unrevert() async {
        guard let api, let id = selectedSessionID else { return }
        let generation = connectionGeneration
        do {
            try await api.postNoContent("session/\(id)/unrevert")
            guard generation == connectionGeneration,
                  api === self.api,
                  !isDeleted(id) else { return }
            await refresh()
            guard id == selectedSessionID, !isDeleted(id) else { return }
            await loadMessages()
        } catch {
            guard generation == connectionGeneration,
                  api === self.api,
                  id == selectedSessionID,
                  !isDeleted(id) else { return }
            errorMessage = UserFacingError.message(error)
        }
    }

    /// Writes the session transcript as Markdown to the given file URL.
    func markdown(for session: Session) async throws -> String {
        guard let api else {
            throw NSError(
                domain: "Export",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: NSLocalizedString(
                    "Cannot export while the server is not connected.",
                    comment: ""
                )]
            )
        }
        let messages: [MessageRecord] = try await api.get("session/\(session.id)/message")
        return TranscriptExporter.markdown(session: session, messages: messages)
    }

    func export(_ session: Session, to url: URL) async throws {
        let markdown = try await markdown(for: session)
        try markdown.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: Agent questions

    /// Replies to a question request; one array of selected labels per question.
    func answer(_ request: UserQuestionRequest, answers: [[String]]) async {
        guard let api else { return }
        let generation = connectionGeneration
        let draft = questionDrafts[request.id]
        removePendingQuestion(request.id)
        do {
            let body = ["answers": answers]
            try await api.postNoContent("question/\(request.id)/reply", body: body.jsonData())
        } catch {
            guard generation == connectionGeneration, api === self.api else { return }
            guard !isDeleted(request.sessionID) else { return }
            if !pendingQuestions.contains(where: { $0.id == request.id }) {
                restorePendingQuestion(request, force: true)
                if let draft { questionDrafts[request.id] = draft }
            }
            errorMessage = UserFacingError.message(error)
        }
    }

    /// Skips a question request; the agent decides how to proceed.
    func rejectQuestion(_ request: UserQuestionRequest) async {
        guard let api else { return }
        let generation = connectionGeneration
        let draft = questionDrafts[request.id]
        removePendingQuestion(request.id)
        do {
            try await api.postNoContent("question/\(request.id)/reject")
        } catch {
            guard generation == connectionGeneration, api === self.api else { return }
            guard !isDeleted(request.sessionID) else { return }
            if !pendingQuestions.contains(where: { $0.id == request.id }) {
                restorePendingQuestion(request, force: true)
                if let draft { questionDrafts[request.id] = draft }
            }
            errorMessage = UserFacingError.message(error)
        }
    }

    /// Stale SSE replies can arrive after the user has answered a newer
    /// request with the same question text. Keep a short-lived tombstone so
    /// only the request the user actually answered stays dismissed.
    private func removePendingQuestion(_ id: String) {
        guard pendingQuestions.contains(where: { $0.id == id }) else { return }
        rememberDismissedQuestion(id)
        pendingQuestions.removeAll { $0.id == id }
        questionDrafts.removeValue(forKey: id)
    }

    /// A `question.replied` event from another client is authoritative even
    /// when the card is already gone locally. Remember it so a late
    /// `question.asked` replay or a reconnect snapshot cannot resurrect it.
    private func rememberDismissedQuestion(_ id: String) {
        dismissedQuestionIDs[id] = Date()
        let cutoff = Date().addingTimeInterval(-Self.questionTombstoneTTL)
        dismissedQuestionIDs = dismissedQuestionIDs.filter { $0.value > cutoff }
        if dismissedQuestionIDs.count > Self.maxQuestionTombstones,
           let oldest = dismissedQuestionIDs.min(by: { $0.value < $1.value })?.key {
            dismissedQuestionIDs.removeValue(forKey: oldest)
        }
    }

    private func restorePendingQuestion(_ request: UserQuestionRequest, force: Bool = false) {
        if force { dismissedQuestionIDs.removeValue(forKey: request.id) }
        if let dismissedAt = dismissedQuestionIDs[request.id],
           Date().timeIntervalSince(dismissedAt) < Self.questionTombstoneTTL { return }
        pendingQuestions.append(request)
    }

    /// A refresh can be in flight while the user answers a permission card.
    /// Remember the reply briefly so the server's older snapshot cannot put
    /// the answered request back on screen.
    private func rememberDismissedPermission(_ id: String) {
        dismissedPermissionIDs[id] = Date()
        let cutoff = Date().addingTimeInterval(-Self.permissionTombstoneTTL)
        dismissedPermissionIDs = dismissedPermissionIDs.filter { $0.value > cutoff }
        if dismissedPermissionIDs.count > Self.maxPermissionTombstones,
           let oldest = dismissedPermissionIDs.min(by: { $0.value < $1.value })?.key {
            dismissedPermissionIDs.removeValue(forKey: oldest)
        }
    }

    // MARK: Project-level info

    func loadBranch() async {
        guard let api else { return }
        let generation = connectionGeneration
        do {
            let info: VcsInfo = try await api.get("vcs")
            guard generation == connectionGeneration, api === self.api else { return }
            vcsBranch = info.branch
        } catch {
            // Non-git projects are fine; leave the branch hidden.
        }
    }

    func loadUsage() async {
        guard let api else { return }
        let generation = connectionGeneration
        await usageStore.load(api: api) { [weak self] in
            guard let self else { return false }
            return generation == self.connectionGeneration && api === self.api
        }
    }

    func loadCommands() async {
        guard let api else { return }
        let generation = connectionGeneration
        async let commandFetch: [DevCommand] = api.get("command")
        let fetched = await (try? commandFetch) ?? []
        guard generation == connectionGeneration, api === self.api else { return }
        let skills = await toolingSkillsSnapshot()
        guard generation == connectionGeneration, api === self.api else { return }
        let commandNames = Set(fetched.map(\.name))
        let skillCommands = skills
            .filter { !commandNames.contains($0.name) }
            .map { DevCommand(name: $0.name, description: $0.description, source: "skill") }
        commands = (fetched + skillCommands).sorted { $0.name < $1.name }
    }

    func refreshCommandsWithToolingSkills(_ skills: [SkillInfo]) {
        guard !skills.isEmpty else { return }
        let commandNames = Set(commands.map(\.name))
        let additions = skills
            .filter { !commandNames.contains($0.name) }
            .map { DevCommand(name: $0.name, description: $0.description, source: "skill") }
        guard !additions.isEmpty else { return }
        commands = (commands + additions).sorted { $0.name < $1.name }
    }

    func insertSkillFromSettings(_ name: String) {
        guard let command = commands.first(where: { $0.isSkill && $0.name == name }) else { return }
        let insertion = command.mentionText
        AppSettings.rememberRecentSkill(command.name)
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let oldDraft = draft
        if trimmed.isEmpty {
            draft = insertion
        } else {
            draft = oldDraft + (oldDraft.hasSuffix(" ") ? "" : " ") + insertion
        }
        if draft != oldDraft { bumpDraftToken() }
    }

    private func toolingSkillsSnapshot() async -> [SkillInfo] {
        await withCheckedContinuation { continuation in
            Task { @MainActor in
                continuation.resume(returning: AppDelegate.sharedTooling?.skills ?? [])
            }
        }
    }

    func loadAgreement() async {
        guard let api else { return }
        let generation = connectionGeneration
        do {
            let agreement: ProductAgreement = try await api.get("global/product-agreement")
            guard generation == connectionGeneration, api === self.api else { return }
            productAgreement = agreement
            needsConsent = agreement.accepted == false
        } catch {
            // Older servers may not expose the endpoint; don't nag.
        }
    }

    #if DEBUG
    func applyProductAgreementForTesting(_ agreement: ProductAgreement?) {
        productAgreement = agreement
    }
    #endif

    /// Accepts the product agreement via the deveco CLI, then re-checks.
    func acceptConsent() async {
        guard !isAcceptingConsent else { return }
        isAcceptingConsent = true
        defer { isAcceptingConsent = false }
        let ok = await Task.detached {
            ServerManager.acceptProductAgreement()
        }.value
        if ok {
            await loadAgreement()
            guard needsConsent == false else { return }
            // The blocked request never reached a model. Re-send the exact
            // prompt after acceptance so the turn completes without asking the
            // user to notice a vanished error card and press send again.
            retryLastPrompt()
        } else {
            errorMessage = NSLocalizedString(
                "Consent failed — run `deveco auth consent --accept` in a terminal.",
                comment: ""
            )
        }
    }

    /// 加载会话消息。传入 `sessionID` 用于后台会话快照（只写缓存，不覆盖 UI）；
    /// 不传则加载当前选中会话并更新 `messages`。
    func loadMessages(for sessionID: String? = nil) async {
        guard api != nil, let id = sessionID ?? selectedSessionID else {
            if sessionID == nil { isLoadingMessages = false }
            return
        }
        let generation = connectionGeneration
        guard !isDeleted(id) else {
            if sessionID == nil { isLoadingMessages = false }
            return
        }
        // Coalesce concurrent refreshes for the same session. They would all
        // write the same snapshot and repeatedly clear buffered deltas.
        if let existing = messageLoadTasks[id], !existing.isCancelled {
            await existing.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.loadMessagesUncoalesced(sessionID: id)
        }
        messageLoadTasks[id] = task
        await task.value
        if messageLoadTasks[id] == task,
           generation == connectionGeneration {
            messageLoadTasks.removeValue(forKey: id)
        }
    }

    private func loadMessagesUncoalesced(sessionID id: String) async {
        guard let api else { return }
        let generation = connectionGeneration
        var selectedToken: Int?
        if id == selectedSessionID {
            selectedMessageLoadGeneration &+= 1
            selectedToken = selectedMessageLoadGeneration
            isLoadingMessages = true
        }
        // Visibility is re-evaluated when the response lands, not here: a
        // background snapshot started before the user selected this session
        // would otherwise only warm the cache, leaving the visible transcript
        // empty and the loading spinner on forever. Only the latest visible
        // load may clear the spinner; a cancelled request from before a
        // reconnect finishing late must not hide the replacement's spinner.
        defer {
            if id == selectedSessionID,
               selectedToken == nil || selectedToken == selectedMessageLoadGeneration {
                isLoadingMessages = false
            }
        }
        do {
            let fetched: [MessageRecord] = try await api.get("session/\(id)/message")
            guard generation == connectionGeneration, api === self.api else { return }
            // The delete can land while the snapshot is in flight; a late
            // response must not re-cache a transcript for a removed session.
            guard !isDeleted(id) else { return }
            applyMessageSnapshot(fetched, sessionID: id)
        } catch {
            guard generation == connectionGeneration, api === self.api else { return }
            guard !isDeleted(id) else { return }
            // A background snapshot that failed is not worth surfacing, but a
            // failure for the conversation the user is now looking at is.
            guard id == selectedSessionID else { return }
            if case .status(404, _) = error as? APIError {
                // The selected session vanished on the server (deleted in
                // another client). Clear the dead selection instead of
                // showing a raw "Session not found" banner forever.
                applyDeletion(of: id)
                return
            }
            errorMessage = UserFacingError.message(error)
        }
    }

    /// Paints a fetched transcript, or caches it when its session is not the
    /// visible one. Called after the network await so a session that became
    /// selected mid-request still gets its snapshot.
    private func applyMessageSnapshot(_ fetched: [MessageRecord], sessionID id: String) {
        guard !isDeleted(id) else { return }
        syncSnapshotErrors(fetched, sessionID: id)
        guard id == selectedSessionID else {
            // 后台快照：只缓存，绝不触碰当前 UI 状态。
            cacheMessages(fetched, for: id)
            // Still reconcile a background session's stale inline error: a
            // failure anchored to a now-superseded tail has recovered, so drop
            // the card even though the user is not looking at this session.
            clearInlineErrorIfTranscriptMovedPast(fetched, sessionID: id)
            return
        }
        // The server reads its snapshot before this response arrives. An SSE
        // `part.updated` that landed in that window is a complete part which
        // the snapshot cannot contain, and its buffered deltas were already
        // cleared by the event handler. Preserve those parts across the
        // assignment instead of letting the streamed text disappear. An SSE
        // card whose whole message is still missing is kept only while this
        // session is actively streaming: the snapshot can lag a live turn,
        // but a settled session's snapshot is authoritative and must not
        // resurrect a message removed by a revert or another client.
        var previousPartsByKey: [DeltaKey: Part] = [:]
        for message in messages {
            for part in message.parts {
                previousPartsByKey[DeltaKey(messageID: message.id, partID: part.id)] = part
            }
        }
        let fetchedPartIDs = Set(
            fetched.flatMap { message in
                message.parts.map { DeltaKey(messageID: message.id, partID: $0.id) }
            }
        )
        var supersededParts: [(messageID: String, part: Part)] = []
        var supersededMessages: [MessageRecord] = []
        let keepUnsavedLocalMessages = activeSessionIDs.contains(id)
        for message in messages {
            let localParts = message.parts.filter {
                !fetchedPartIDs.contains(DeltaKey(messageID: message.id, partID: $0.id))
            }
            if localParts.isEmpty { continue }
            if fetched.contains(where: { $0.id == message.id }) {
                supersededParts.append(contentsOf: localParts.map { (message.id, $0) })
            } else if keepUnsavedLocalMessages {
                supersededMessages.append(
                    MessageRecord(info: message.info, parts: localParts)
                )
            }
        }

        // The GET snapshot and SSE deltas race in both directions. A snapshot
        // can predate already-flushed deltas (so replacing the part would make
        // text jump backwards), or arrive after deltas were buffered (so
        // dropping those deltas would lose the newest tail). Reconcile the
        // three known copies per part before publishing the snapshot.
        var reconciled = fetched
        for messageIndex in reconciled.indices {
            for partIndex in reconciled[messageIndex].parts.indices {
                let part = reconciled[messageIndex].parts[partIndex]
                let key = DeltaKey(
                    messageID: reconciled[messageIndex].id,
                    partID: part.id
                )
                let pending = pendingDeltaByKey[key] ?? ""
                let localText = (activeSessionIDs.contains(id) || !pending.isEmpty)
                    ? (previousPartsByKey[key]?.text ?? "")
                    : ""
                guard part.text != nil || !localText.isEmpty || !pending.isEmpty else { continue }
                let merged = Self.reconcileSnapshotText(
                    snapshot: part.text ?? "",
                    local: localText,
                    pending: pending
                )
                if part.text != merged {
                    reconciled[messageIndex].parts[partIndex].text = merged
                }
            }
        }
        messages = reconciled
        if !supersededParts.isEmpty {
            for item in supersededParts {
                guard let index = messages.firstIndex(where: { $0.id == item.messageID }),
                      !messages[index].parts.contains(where: { $0.id == item.part.id }) else { continue }
                messages[index].parts.append(item.part)
            }
        }
        if !supersededMessages.isEmpty {
            messages.append(contentsOf: supersededMessages)
        }
        cacheMessages(messages, for: id)
        clearInlineErrorIfTranscriptMovedPast(fetched, sessionID: id)
        // The snapshot supersedes every buffered delta: the server writes
        // state before emitting events, so anything still buffered is
        // already included in `fetched`. Keeping it would append the same
        // text twice (the fallback poll runs every 2s mid-stream).
        // Keep only deltas for parts that are not in the snapshot yet:
        // SSE can deliver a delta between the server's snapshot read and
        // this assignment, and dropping it loses streamed text.
        // Key by (messageID, partID): part ids are only unique within one
        // message. A snapshot supersedes deltas for parts it already has,
        // while deltas for parts not yet saved survive.
        let snapshotPartIDs = Set(
            fetched.flatMap { message in
                message.parts.map { DeltaKey(messageID: message.id, partID: $0.id) }
            }
        )
        let supersededKeys = pendingDeltaByKey.keys.filter { snapshotPartIDs.contains($0) }
        for key in supersededKeys {
            pendingDeltaByKey.removeValue(forKey: key)
            pendingDeltaAttemptsByKey.removeValue(forKey: key)
        }
        autoTitleFromFirstMessageIfNeeded()
    }

    /// Combines a server snapshot with text already visible locally and any
    /// still-buffered deltas. Prefix-compatible values keep the furthest one;
    /// when the local part is missing, an incremental delta is appended unless
    /// the snapshot already ends with that prefix.
    nonisolated static func reconcileSnapshotText(
        snapshot: String,
        local: String,
        pending: String
    ) -> String {
        if pending.isEmpty {
            if local.hasPrefix(snapshot) { return local }
            if snapshot.hasPrefix(local) { return snapshot }
            return snapshot
        }
        let known = local + pending
        if snapshot == known { return snapshot }
        if known.hasPrefix(snapshot) { return known }
        if snapshot.hasPrefix(known) { return snapshot }

        let pendingCharacters = Array(pending)
        let maxOverlap = min(snapshot.count, pendingCharacters.count)
        let overlap = maxOverlap > 0
            ? longestSuffixPrefixOverlap(
                snapshotTail: Array(snapshot.suffix(maxOverlap)),
                pending: pendingCharacters
            )
            : 0
        if overlap > 0 {
            return snapshot + String(pendingCharacters.dropFirst(overlap))
        }
        // With no local copy, pending deltas are incremental additions to the
        // snapshot's prior value; keep them instead of discarding the tail.
        return local.isEmpty ? snapshot + pending : snapshot
    }

    /// KMP prefix-function match: longest prefix of `pending` that is also a
    /// suffix of `snapshotTail`. Runs in linear time for large tool outputs.
    private nonisolated static func longestSuffixPrefixOverlap(
        snapshotTail: [Character],
        pending: [Character]
    ) -> Int {
        guard !snapshotTail.isEmpty, !pending.isEmpty else { return 0 }
        var prefix = [Int](repeating: 0, count: pending.count)
        var matched = 0
        for index in 1..<pending.count {
            while matched > 0, pending[index] != pending[matched] {
                matched = prefix[matched - 1]
            }
            if pending[index] == pending[matched] {
                matched += 1
            }
            prefix[index] = matched
        }
        matched = 0
        for character in snapshotTail {
            while matched > 0, character != pending[matched] {
                matched = prefix[matched - 1]
            }
            if character == pending[matched] {
                matched += 1
                if matched == pending.count { break }
            }
        }
        return matched
    }

    /// Test seam: exercises the cache-vs-paint decision without a live server.
    func applyMessageSnapshotForTesting(_ fetched: [MessageRecord], sessionID: String) {
        applyMessageSnapshot(fetched, sessionID: sessionID)
    }

    /// Returns whether a prompt was actually submitted, so the composer can
    /// arm its one-shot "send in flight" guard only when the draft was cleared
    /// by a real send. A blocked send must not swallow the next Enter.
    @discardableResult
    func send() -> Bool {
        guard let sessionID = selectedSessionID else { return false }
        guard api != nil else {
            // Selecting a retained row while the server is down used to leave
            // the send button enabled and drop the prompt silently.
            errorMessage = NSLocalizedString(
                "Not connected yet — wait for the server to start.",
                comment: ""
            )
            return false
        }
        guard vanishedSelectedSessionID != sessionID else {
            // The row is a placeholder: the server no longer lists this
            // session. Keep the draft instead of clearing it for a POST that
            // can only fail.
            reportVanishedSessionSendBlocked()
            return false
        }
        var state = composerState(for: sessionID)
        guard let submission = state.submit(
            model: selectedModel,
            variant: selectedVariant,
            agent: selectedAgent,
            isBusy: isSending
        ) else { return false }
        applyComposerState(state, for: sessionID)
        invalidateBlankNewSessionState()
        let prompt = submission.snapshot
        recordHistory(prompt.text)

        // While the session generates (or an abort is still landing), prompts
        // join a queue that flushes on idle.
        if submission.queued {
            enqueue(QueuedPrompt(prompt: prompt), for: sessionID)
            return true
        }
        if !performSend(prompt, sessionID: sessionID) {
            enqueue(QueuedPrompt(prompt: prompt), for: sessionID)
        }
        return true
    }

    private func reportVanishedSessionSendBlocked() {
        errorMessage = NSLocalizedString(
            "This conversation is no longer available on the server. Your draft was kept — start a new session to send it.",
            comment: "send blocked because the selected session vanished from the server"
        )
    }

    func removeQueued(_ prompt: QueuedPrompt) {
        guard let id = selectedSessionID else { return }
        var state = composerState(for: id)
        state.removeQueued(id: prompt.id)
        setQueue(state.queue, for: id)
    }

    /// Pulls a queued prompt back into the input for editing. Any draft the
    /// user has already typed is re-queued instead of being overwritten.
    func editQueued(_ prompt: QueuedPrompt) {
        guard let id = selectedSessionID else { return }
        var state = composerState(for: id)
        let restoredModel = prompt.model
        let restoredVariant = prompt.prompt.variant
        // The draft being displaced into the queue keeps the model/variant the
        // composer is currently on. Passing the edited prompt's model here made
        // it inherit a pick the user had already changed away from.
        state.editQueued(prompt, model: selectedModel, variant: selectedVariant, agent: selectedAgent)
        applyComposerState(state, for: id)
        setModel(restoredModel, for: id)
        setVariant(restoredVariant, for: id)
        setAgent(prompt.agent, for: id)
    }

    /// Aborts the current generation (keeping the rest of the queue) and
    /// sends this queued prompt immediately. Waits for the abort response so
    /// the server is idle before prompt_async lands.
    func sendQueuedNow(_ prompt: QueuedPrompt) async {
        guard let id = selectedSessionID else { return }
        var state = composerState(for: id)
        state.removeQueued(id: prompt.id)
        setQueue(state.queue, for: id)
        let outcome = await performAbort(sessionID: id, clearQueue: false, flushAfter: false)
        // The delete may have landed while the abort was in flight. There is
        // no session left to send to, and re-queuing would recreate state.
        guard !isDeleted(id) else { return }
        let decision = sendNowDecision(
            isLatest: outcome.isLatest,
            latestClearsQueue: outcome.latestClearsQueue,
            isAborting: abortingSessionIDs.contains(id),
            isVanished: vanishedSelectedSessionID == id
        )
        switch decision {
        case .send:
            // Do not require the session to still be selected: the user may
            // switch away during the awaited abort, and returning here would
            // silently drop the prompt we already removed from the queue.
            // Only skip when an idle flush already put it back, to avoid
            // sending it twice.
            guard !queue(for: id).contains(where: { $0.id == prompt.id }) else { return }
            if !performSend(prompt.prompt, sessionID: id) {
                enqueue(prompt, for: id, atFront: true)
            }
        case .requeue:
            if !queue(for: id).contains(where: { $0.id == prompt.id }) {
                enqueue(prompt, for: id, atFront: true)
            }
        case .vanished:
            if !queue(for: id).contains(where: { $0.id == prompt.id }) {
                enqueue(prompt, for: id, atFront: true)
            }
            reportVanishedSessionSendBlocked()
        case .drop:
            // A newer abort (usually Stop) superseded this "send now". Its
            // queue clear already removed the snapshot; re-adding it would
            // let the Stop's final flush send a cancelled prompt.
            break
        }
    }

    /// Reorders the queue: moves `id` directly before `targetID`.
    func moveQueued(_ id: UUID, before targetID: UUID) {
        guard let sessionID = selectedSessionID else { return }
        var state = composerState(for: sessionID)
        state.moveQueued(id: id, before: targetID)
        setQueue(state.queue, for: sessionID)
    }

    /// Moves one queued prompt one slot toward the head/tail. The queue UI
    /// uses these so the second-to-last item can still move down.
    func moveQueuedUp(_ id: UUID) {
        guard let sessionID = selectedSessionID else { return }
        var state = composerState(for: sessionID)
        state.moveQueuedUp(id: id)
        setQueue(state.queue, for: sessionID)
    }

    func moveQueuedDown(_ id: UUID) {
        guard let sessionID = selectedSessionID else { return }
        var state = composerState(for: sessionID)
        state.moveQueuedDown(id: id)
        setQueue(state.queue, for: sessionID)
    }

    private func composerState(for sessionID: String) -> ComposerState {
        var state = ComposerState()
        state.draft = sessionID == selectedSessionID ? draft : (draftsBySession[sessionID] ?? "")
        state.attachments = sessionID == selectedSessionID
            ? attachments
            : (attachmentsBySession[sessionID] ?? [])
        state.queue = queue(for: sessionID)
        return state
    }

    private func applyComposerState(_ state: ComposerState, for sessionID: String) {
        let oldDraft = draft
        guard sessionID == selectedSessionID else {
            draftsBySession[sessionID] = state.draft
            attachmentsBySession[sessionID] = state.attachments
            setQueue(state.queue, for: sessionID)
            return
        }
        draft = state.draft
        attachments = state.attachments
        attachmentsBySession[sessionID] = state.attachments
        setQueue(state.queue, for: sessionID)
        if !state.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !state.attachments.isEmpty
            || !state.queue.isEmpty {
            invalidateBlankNewSessionState()
        }
        if draft != oldDraft { bumpDraftToken() }
    }

    /// Builds the `POST /session/{id}/command` body. The deveco schema differs
    /// from `prompt_async` in three ways (verified against GET /doc and the
    /// live server): `arguments` is required even when empty, `model` is a
    /// plain "providerID/modelID" string, and `parts` accepts FILE parts only.
    nonisolated static func commandRequestBody(
        command: String,
        arguments: String?,
        model: String?,
        variant: String?,
        agent: String? = nil,
        attachments: [PendingAttachment]
    ) -> Data? {
        var body: [String: Any] = [
            "command": command,
            "arguments": arguments ?? "",
        ]
        if let model {
            body["model"] = model
        }
        if let variant {
            body["variant"] = variant
        }
        if let agent, !agent.isEmpty {
            body["agent"] = agent
        }
        if !attachments.isEmpty {
            body["parts"] = fileParts(attachments)
        }
        return try? JSONSerialization.data(withJSONObject: body)
    }

    /// Builds the `POST /session/{id}/prompt_async` body.
    nonisolated static func promptRequestBody(_ prompt: PromptSnapshot) -> Data? {
        var body: [String: Any] = ["parts": promptParts(prompt)]
        if let model = prompt.model, let object = modelObject(from: model) {
            body["model"] = object
        }
        if let variant = prompt.variant {
            body["variant"] = variant
        }
        if let agent = prompt.agent, !agent.isEmpty {
            body["agent"] = agent
        }
        return try? JSONSerialization.data(withJSONObject: body)
    }

    nonisolated private static func modelObject(from id: String) -> [String: String]? {
        let pieces = id.split(separator: "/", maxSplits: 1)
        guard pieces.count == 2 else { return nil }
        return ["providerID": String(pieces[0]), "modelID": String(pieces[1])]
    }

    nonisolated private static func fileParts(
        _ attachments: [PendingAttachment]
    ) -> [[String: Any]] {
        attachments.map { attachment in
            var part: [String: Any] = [
                "type": "file",
                "mime": attachment.mime,
                "url": attachment.url,
            ]
            if let filename = attachment.filename {
                part["filename"] = filename
            }
            return part
        }
    }

    nonisolated private static func promptParts(
        _ prompt: PromptSnapshot
    ) -> [[String: Any]] {
        var parts = fileParts(prompt.attachments)
        // Attachment-only prompts have no text part. The server accepts an
        // empty one, but it renders as a blank bubble line above the chip.
        if !prompt.text.isEmpty {
            parts.append(["type": "text", "text": prompt.text])
        }
        return parts
    }

    /// Sends one immutable prompt to a specific session. Returns false if it
    /// was rejected (mid-abort, already generating, disconnected) — callers
    /// MUST put the snapshot back somewhere visible.
    @discardableResult
    private func performSend(
        _ prompt: PromptSnapshot,
        sessionID id: String,
        isAutoRetry: Bool = false
    ) -> Bool {
        // A user-initiated send supersedes any pending automatic retry: the
        // 2s timer would otherwise wake mid-send, get rejected as busy and
        // paint a forged "Network error" card onto the fresh run (anchored to
        // the tail message, so it cannot self-clear) whose Retry button then
        // duplicates the message. Cancelling must happen before the busy guard
        // below so that even a rejected manual send kills the stale timer.
        if !isAutoRetry {
            autoRetryTasksBySession.removeValue(forKey: id)?.cancel()
            autoRetryCountBySession.removeValue(forKey: id)
        }
        guard let api,
              !isDeleted(id),
              vanishedSelectedSessionID != id,
              !activeSessionIDs.contains(id),
              !abortingSessionIDs.contains(id) else {
            return false
        }
        var prompt = prompt
        // A stale per-session pick (e.g. a provider removed from config) must
        // not be sent verbatim: the server rejects it with a provider error
        // that leaves the conversation stuck. Swap in a live model instead.
        let model = resolvedModel(prompt.model)
        if model != prompt.model {
            prompt = PromptSnapshot(
                text: prompt.text,
                model: model,
                variant: prompt.variant,
                agent: prompt.agent,
                attachments: prompt.attachments
            )
            if id == selectedSessionID {
                selectedModel = model
            }
            modelsBySession[id] = model ?? ""
            AppSettings.sessionModels = modelsBySession
        }
        activeSessionIDs.insert(id)
        // Remember when this turn began. The fallback self-heal must only
        // trust a `time.completed` marker created after this point: right
        // after a reconnect the snapshot can still end on the previous
        // assistant reply while the new one has not been written yet.
        runStartedAtBySession[id] = Date()
        // A new run starts a fresh stall window; the previous turn's activity
        // may be minutes old and would otherwise show "stalled" immediately.
        noteStreamActivity(for: id)
        inlineErrorsBySession.removeValue(forKey: id)
        lastSentPromptBySession[id] = prompt
        autoTitleIfNeeded(
            sessionID: id,
            prompt: prompt.text,
            attachmentName: prompt.attachments.first?.filename
        )
        // draft is a plain @Published value: bump once for every code-driven
        // replacement so the NSTextView can clear exactly once per send.
        bumpDraftToken()

        // POST continuations must be tied to both the connection generation
        // and the exact API instance. A server restart (or manual retry) can
        // reuse the same session id; without this guard an old response can
        // paint a snapshot into the new connection or kill its live run.
        let generation = connectionGeneration
        let sendAPI = api
        let sendIsCurrent: () -> Bool = { [weak self] in
            guard let self else { return false }
            return generation == self.connectionGeneration && sendAPI === self.api
        }

        // "/name args…" matching a registered command goes to the dedicated
        // command endpoint (same routing the official TUI/client does).
        if prompt.text.hasPrefix("/"), let slash = parseSlashCommand(prompt.text) {
            Task {
                do {
                    let data = Self.commandRequestBody(
                        command: slash.name,
                        arguments: slash.arguments,
                        model: prompt.model,
                        variant: prompt.variant,
                        agent: prompt.agent,
                        attachments: prompt.attachments
                    )
                    let _: EmptyResponse = try await sendAPI.post("session/\(id)/command", body: data)
                    guard sendIsCurrent(), !isDeleted(id) else { return }
                    await refreshMessagesIfSelected(id)
                    startFallbackPolling(for: id)
                } catch {
                    let kind = failureKind(for: error)
                    guard sendIsCurrent(), !isDeleted(id) else { return }
                    if kind != .aborted {
                        recordSessionFailure(id, message: UserFacingError.message(error), kind: kind)
                    }
                    finishRun(id)
                    // The command never reached the server; surface it with
                    // Retry instead of silently dropping the text.
                }
            }
            return true
        }

        let data = Self.promptRequestBody(prompt)
        Task {
            do {
                let _: EmptyResponse = try await sendAPI.post("session/\(id)/prompt_async", body: data)
                guard sendIsCurrent(), !isDeleted(id) else { return }
                await refreshMessagesIfSelected(id)
                startFallbackPolling(for: id)
                // The session stays active until the server reports idle.
            } catch {
                let kind = failureKind(for: error)
                // A delete while the request was in flight is the expected
                // outcome, not a failure to surface or retry.
                guard sendIsCurrent(), !isDeleted(id) else { return }
                if kind != .aborted {
                    recordSessionFailure(id, message: UserFacingError.message(error), kind: kind)
                }
                finishRun(id)
                // The prompt never reached the server; keep it recoverable
                // via the inline Retry instead of silently losing the text.
            }
        }
        return true
    }

    private func queue(for sessionID: String) -> [QueuedPrompt] {
        if sessionID == selectedSessionID {
            return queuedPrompts
        }
        return queuesBySession[sessionID] ?? []
    }

    private func setQueue(_ queue: [QueuedPrompt], for sessionID: String) {
        queuesBySession[sessionID] = queue
        if sessionID == selectedSessionID {
            queuedPrompts = queue
        }
    }

    private func enqueue(_ prompt: QueuedPrompt, for sessionID: String, atFront: Bool = false) {
        guard !isDeleted(sessionID) else { return }
        var queue = queue(for: sessionID)
        if atFront {
            queue.insert(prompt, at: 0)
        } else {
            queue.append(prompt)
        }
        setQueue(queue, for: sessionID)
    }

    private func flushQueue(for sessionID: String) {
        guard !isDeleted(sessionID),
              !activeSessionIDs.contains(sessionID),
              !abortingSessionIDs.contains(sessionID) else { return }
        var queue = queue(for: sessionID)
        guard !queue.isEmpty else { return }
        let next = queue.removeFirst()
        setQueue(queue, for: sessionID)
        if !performSend(next.prompt, sessionID: sessionID) {
            // Rejected (racing an abort, or still busy): put it back at the
            // front so ordering is preserved and the next idle retries.
            enqueue(next, for: sessionID, atFront: true)
        }
    }

    /// Remembers recently sent prompts for Option+↑/↓ recall.
    private func recordHistory(_ text: String) {
        guard AppSettings.savePromptHistory else { return }
        // Attachment-only sends have no text; an empty history entry would
        // make Option+↑ clear the composer instead of recalling a prompt.
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        var history = AppSettings.promptHistory
        history.removeAll { $0 == text }
        history.append(text)
        AppSettings.promptHistory = history
    }

    /// Give brand-new sessions a recognizable title from the first prompt.
    private func autoTitleIfNeeded(
        sessionID: String,
        prompt: String,
        attachmentName: String? = nil
    ) {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }
        guard isPlaceholderTitle(session.title) else { return }
        // With no text, fall back to the attached filename. Otherwise the
        // server's injected "Called the Read tool…" text becomes the title.
        guard let title = titleSeed(from: prompt)
                ?? attachmentName.flatMap({ titleSeed(from: $0) }) else { return }
        applyAutoTitle(title, to: session)
    }

    /// Covers sessions created before auto-title existed, or a send-time
    /// rename that failed transiently: once messages load, fill the
    /// placeholder title from the first user message.
    private func autoTitleFromFirstMessageIfNeeded() {
        guard let id = selectedSessionID,
              let session = sessions.first(where: { $0.id == id }),
              isPlaceholderTitle(session.title) else { return }
        let firstPrompt = messages
            .first(where: { $0.info.role == "user" })?
            .parts
            .filter { $0.type == "text" && !$0.isInjected }
            .compactMap(\.text)
            .joined(separator: "\n") ?? ""
        guard let title = titleSeed(from: firstPrompt) else { return }
        applyAutoTitle(title, to: session)
    }

    private func isPlaceholderTitle(_ title: String?) -> Bool {
        Session.displayTitleIsPlaceholder(title)
    }

    func titleSeed(from text: String) -> String? {
        let firstLine = text
            .split(whereSeparator: \.isNewline)
            .first
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        guard !firstLine.isEmpty, !firstLine.hasPrefix("/") else { return nil }
        // Use a character-aware 48-glyph cap. Countable UTF-16 prefixes can
        // slice a surrogate pair in half, leaving Chinese prompts with a
        // replacement character at the end of auto-generated titles.
        let characters = Array(firstLine)
        return characters.count > 48 ? String(characters.prefix(48)) + "…" : firstLine
    }

    /// Test seam for seeding the client-title authority without a live server.
    func setClientTitle(_ title: String, for sessionID: String) {
        clientAutoTitlesBySession[sessionID] = title
        manuallyRenamedSessionIDs.remove(sessionID)
        if sessionID == selectedSessionID { invalidateBlankNewSessionState() }
        AppSettings.clientAutoTitles = clientAutoTitlesBySession
        AppSettings.manuallyRenamedSessionIDs = Array(manuallyRenamedSessionIDs)
    }

    /// Test seam for simulating an explicit user rename.
    func markManuallyRenamed(_ sessionID: String) {
        manuallyRenamedSessionIDs.insert(sessionID)
        clientAutoTitlesBySession.removeValue(forKey: sessionID)
        if sessionID == selectedSessionID { invalidateBlankNewSessionState() }
        AppSettings.manuallyRenamedSessionIDs = Array(manuallyRenamedSessionIDs)
        AppSettings.clientAutoTitles = clientAutoTitlesBySession
    }

    /// Test seam for reading one session without reaching into published state.
    func session(for id: String) -> Session? {
        sessions.first { $0.id == id }
    }

    private func applyAutoTitle(_ title: String, to session: Session) {
        guard !autoTitleInFlight.contains(session.id) else { return }
        autoTitleInFlight.insert(session.id)
        clientAutoTitlesBySession[session.id] = title
        manuallyRenamedSessionIDs.remove(session.id)
        AppSettings.clientAutoTitles = clientAutoTitlesBySession
        AppSettings.manuallyRenamedSessionIDs = Array(manuallyRenamedSessionIDs)
        var optimistic = session
        optimistic.title = title
        upsert(optimistic)
        persistCache()
        Task {
            await rename(session, to: title, isAutomatic: true)
            autoTitleInFlight.remove(session.id)
        }
    }

    func applyAutoTitleForTesting(_ title: String, to session: Session) {
        applyAutoTitle(title, to: session)
    }

    /// Codex-style automatic naming: after the first turn finishes, ask the
    /// model for a short title using `btw`, a tool-less side completion that
    /// does not enter the transcript or change the session status.
    private func generateTitleIfNeeded(sessionID: String) {
        guard let api,
              !isDeleted(sessionID),
              sessions.contains(where: { $0.id == sessionID }),
              !manuallyRenamedSessionIDs.contains(sessionID),
              !generatedTitleInFlight.contains(where: { generatedTitleIDsBySession[$0] == sessionID }),
              let prompt = lastSentPromptBySession[sessionID]?.text,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let transcript = messagesCacheBySession[sessionID] ?? (sessionID == selectedSessionID ? messages : [])
        let answer = transcript
            .filter { $0.info.role == "assistant" }
            .flatMap(\.parts)
            .filter { $0.type == "text" && !$0.isInjected }
            .compactMap(\.text)
            .joined(separator: "\n")
        let context = String(prompt.prefix(600)) + "\n\n" + String(answer.prefix(600))
        let request = SessionAsideRequest(
            asideID: "title_\(sessionID)_\(UUID().uuidString)",
            text: "请为下面的会话生成一个简短中文标题：只输出标题本身，不超过 12 个汉字，不要解释、不要引号、不要使用「标题：」。\n\n\(context)"
        )
        generatedTitleInFlight.insert(request.asideID)
        generatedTitleIDsBySession[request.asideID] = sessionID
        generatedTitleRequestsByAsideID[request.asideID] = "标题："
        asideTextByID[request.asideID] = ""
        let generation = connectionGeneration
        Task {
            do {
                let _: SessionAsideAck = try await api.post(
                    "session/\(sessionID)/btw",
                    body: try request.jsonData()
                )
                guard generation == connectionGeneration, api === self.api else { return }
            } catch {
                guard generation == connectionGeneration, api === self.api else { return }
                generatedTitleInFlight.remove(request.asideID)
                generatedTitleIDsBySession.removeValue(forKey: request.asideID)
                generatedTitleRequestsByAsideID.removeValue(forKey: request.asideID)
                asideTextByID.removeValue(forKey: request.asideID)
            }
        }
    }

    private func normalizedGeneratedTitle(_ raw: String) -> String? {
        var title = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["标题：", "标题:", "Title:", "title:"] {
            if title.hasPrefix(prefix) {
                title = String(title.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let quoteScalars: Set<Unicode.Scalar> = ["\"", "'", "“", "”", "‘", "’", "`", "*", "_", "#"]
        title = String(String.UnicodeScalarView(title.unicodeScalars.drop(while: { quoteScalars.contains($0) })))
        let trailingDropped = String.UnicodeScalarView(title.unicodeScalars.reversed().drop(while: { quoteScalars.contains($0) }).reversed())
        title = String(trailingDropped).trimmingCharacters(in: .whitespacesAndNewlines)
        let characters = Array(title)
        guard !characters.isEmpty else { return nil }
        return characters.count > 24 ? String(characters.prefix(24)) + "…" : String(characters)
    }

    func normalizedGeneratedTitleForTesting(_ raw: String) -> String? {
        normalizedGeneratedTitle(raw)
    }

    private func applyGeneratedTitle(_ title: String, to sessionID: String) async {
        guard let session = sessions.first(where: { $0.id == sessionID }),
              !manuallyRenamedSessionIDs.contains(sessionID) else { return }
        await rename(session, to: title, isAutomatic: true)
    }

    struct SessionAsideRequest: Encodable {
        let asideID: String
        let text: String
    }

    struct SessionAsideAck: Decodable {
        let asideID: String?
    }

    /// File search for @-mentions (paths relative to the project root).
    /// An empty query lists files too, so "@" alone shows the picker.
    func findFiles(query: String) async -> [FsEntry] {
        guard let api else { return [] }
        do {
            let response: FsFindResponse = try await api.get("api/fs/find", query: ["query": query])
            return (response.data ?? []).filter {
                ($0.type == "file" || $0.mime != nil) && Self.isSearchablePath($0.path)
            }
        } catch {
            return []
        }
    }

    /// Paths the @ picker should not offer: anything inside a dot-directory
    /// (.git, .build), node_modules, plus log/temp dumps the server surfaces.
    nonisolated static func isSearchablePath(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        if components.contains(where: { $0.hasPrefix(".") || $0 == "node_modules" }) { return false }
        return !path.hasSuffix(".log") && !path.hasSuffix(".tmp")
    }

    /// Edits a past user message: reverts the session to just before it and
    /// prefills the input with its text for re-sending.
    func editMessage(_ message: MessageRecord) async {
        guard let api, let id = selectedSessionID, message.info.role == "user" else { return }
        let generation = connectionGeneration
        let text = message.parts
            .filter { $0.type == "text" && !$0.isInjected }
            .compactMap { $0.text }
            .joined(separator: "\n")
        // The prompt may have been attachment-only; re-attach its files so
        // "Edit & resend" does not silently drop the image or document.
        let restored = message.parts.compactMap { part -> PendingAttachment? in
            guard part.type == "file", let url = part.url else { return nil }
            return PendingAttachment(
                mime: part.mime ?? "application/octet-stream",
                filename: part.filename,
                url: url,
                // Without a thumbnail a restored screenshot showed up as a
                // generic file chip instead of the image it is.
                thumbnail: Self.attachmentThumbnail(url: url, mime: part.mime)
            )
        }
        do {
            let body = ["messageID": message.info.id]
            let updated: Session = try await api.post("session/\(id)/revert", body: try body.jsonData())
            guard generation == connectionGeneration, api === self.api else { return }
            guard !isDeleted(id) else { return }
            upsert(updated)
            // The user may have switched conversations while the revert was
            // in flight; only prefill the composer if that session is still
            // the visible one, otherwise the old message's text would land in
            // an unrelated session's draft.
            guard id == selectedSessionID else { return }
            await loadMessages()
            // The user may have switched or deleted the session while the
            // refresh was in flight; the old message text must not land in
            // another conversation's composer.
            guard !isDeleted(id), id == selectedSessionID else { return }
            Task { await loadDiff() }
            Task { await loadTodos() }
            let oldDraft = draft
            draft = text
            if !restored.isEmpty {
                // Keep anything the user already attached to the composer;
                // only add the files this message carried.
                let existingURLs = Set(attachments.map(\.url))
                let added = restored.filter { !existingURLs.contains($0.url) }
                if !added.isEmpty {
                    attachments.append(contentsOf: added)
                    attachmentsBySession[id] = attachments
                }
            }
            if draft != oldDraft { bumpDraftToken() }
            // The user asked to edit this message; put the caret in the
            // composer so Enter resends without an extra click.
            requestComposerFocus()
        } catch {
            guard generation == connectionGeneration, api === self.api else { return }
            guard !isDeleted(id) else { return }
            errorMessage = UserFacingError.message(error)
        }
    }

    private struct SlashCommand {
        let name: String
        let arguments: String?
    }

    private func parseSlashCommand(_ text: String) -> SlashCommand? {
        let parts = text.dropFirst().split(separator: " ", maxSplits: 1)
        guard let first = parts.first else { return nil }
        let name = String(first)
        guard commands.contains(where: { $0.name == name }) else { return nil }
        return SlashCommand(name: name, arguments: parts.count > 1 ? String(parts[1]) : nil)
    }

    /// Duplicates a session server-side (POST /session/{id}/fork) and selects it.
    func fork(_ session: Session) async {
        guard let api else { return }
        let generation = connectionGeneration
        do {
            let newSession: Session = try await api.post("session/\(session.id)/fork", body: nil)
            guard generation == connectionGeneration,
                  api === self.api,
                  !isDeleted(session.id),
                  !isDeleted(newSession.id) else { return }
            // Same as createSession: a refresh that started before the fork
            // does not know about the new conversation.
            refreshGeneration &+= 1
            upsert(newSession)
            select(newSession.id)
        } catch {
            guard generation == connectionGeneration,
                  api === self.api,
                  !isDeleted(session.id) else { return }
            errorMessage = UserFacingError.message(error)
        }
    }

    func rename(_ session: Session, to title: String) async {
        await rename(session, to: title, isAutomatic: false)
    }

    private func rename(_ session: Session, to title: String, isAutomatic: Bool) async {
        guard let api else { return }
        let generation = connectionGeneration
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // `applyAutoTitle` installs the optimistic title locally before this
        // task starts. Comparing against the caller's stale `session.title`
        // made the automatic PATCH early-return in that exact case, leaving
        // the server title as "New session"/"新建会话" forever. Manual renames
        // still skip a no-op against the current local title.
        if !isAutomatic,
           sessions.first(where: { $0.id == session.id })?.title == trimmed {
            return
        }
        if !isAutomatic {
            manuallyRenamedSessionIDs.insert(session.id)
            clientAutoTitlesBySession.removeValue(forKey: session.id)
            AppSettings.manuallyRenamedSessionIDs = Array(manuallyRenamedSessionIDs)
            AppSettings.clientAutoTitles = clientAutoTitlesBySession
        }
        do {
            let body = ["title": trimmed]
            let updated: Session = try await api.patch("session/\(session.id)", body: try body.jsonData())
            // An automatic title PATCH can outlive a delete; a 404 or a late
            // response must not recreate or re-error a removed session.
            guard generation == connectionGeneration, api === self.api else { return }
            guard !isDeleted(session.id) else { return }
            if autoTitleInFlight.contains(session.id),
               let local = sessions.first(where: { $0.id == session.id }),
               local.title == trimmed {
                persistCache()
            } else {
                upsert(updated)
            }
            reconcileClientTitles()
        } catch {
            guard generation == connectionGeneration, api === self.api else { return }
            guard !isDeleted(session.id) else { return }
            errorMessage = UserFacingError.message(error)
        }
    }

    func setArchived(_ session: Session, _ archived: Bool) async {
        guard let api else { return }
        let generation = connectionGeneration
        let stamp: Double = archived ? Date().timeIntervalSince1970 * 1000 : 0
        do {
            let body = ["time": ["archived": stamp]]
            let updated: Session = try await api.patch("session/\(session.id)", body: try body.jsonData())
            guard generation == connectionGeneration, api === self.api else { return }
            upsert(updated)
        } catch {
            guard generation == connectionGeneration,
                  api === self.api,
                  !isDeleted(session.id) else { return }
            errorMessage = UserFacingError.message(error)
        }
    }

    func deleteSession(_ session: Session) async {
        guard let api else { return }
        let generation = connectionGeneration
        do {
            try await api.delete("session/\(session.id)")
            guard generation == connectionGeneration, api === self.api else { return }
            applyDeletion(of: session.id)
        } catch {
            guard generation == connectionGeneration, api === self.api else { return }
            if case .status(404, _) = error as? APIError {
                // Already gone on the server (deleted elsewhere). The local
                // state must still go away; surfacing "Session not found"
                // leaves a dead row the user can never remove.
                applyDeletion(of: session.id)
                return
            }
            errorMessage = UserFacingError.message(error)
        }
    }

    /// Current composer access mode for the selected session.
    var accessMode: SessionAccessMode {
        SessionAccessMode.current(for: selectedSession?.permission)
    }

    /// Switches the session's approval behavior by appending the full gated
    /// rule set. The server appends rules, and the last matching rule wins,
    /// so re-sending the set flips the mode in either direction.
    func setAccessMode(_ mode: SessionAccessMode) async {
        guard let api, let id = selectedSessionID else { return }
        let generation = connectionGeneration
        guard mode != accessMode else {
            // Re-selecting the current mode still records it as the default
            // for sessions created later.
            AppSettings.defaultAccessMode = mode
            return
        }
        struct Body: Encodable { let permission: [PermissionRule] }
        do {
            let updated: Session = try await api.patch(
                "session/\(id)",
                body: try Body(permission: mode.rules).jsonData()
            )
            guard generation == connectionGeneration,
                  api === self.api,
                  id == selectedSessionID,
                  !isDeleted(id) else { return }
            upsert(updated)
            AppSettings.defaultAccessMode = mode
        } catch {
            guard generation == connectionGeneration,
                  api === self.api,
                  id == selectedSessionID,
                  !isDeleted(id) else { return }
            errorMessage = UserFacingError.message(error)
        }
    }

    /// Pins or unpins a session; pinning puts it at the top of the list.
    func togglePinned(_ id: String, pinned: Bool? = nil) {
        var ids = pinnedSessionIDs
        let isPinned = ids.contains(id)
        let target = pinned ?? !isPinned
        if target == isPinned { return }
        if target {
            ids.removeAll { $0 == id }
            ids.insert(id, at: 0)
        } else {
            ids.removeAll { $0 == id }
        }
        pinnedSessionIDs = ids
        AppSettings.pinnedSessionIDs = ids
    }

    /// Opens the most recent non-archived session when nothing is selected.
    private func autoSelectRecentSession() {
        guard selectedSessionID == nil, !sessions.isEmpty else { return }
        let recent = sessions
            .filter { !$0.isArchived }
            .max { ($0.updatedAt ?? .distantPast) < ($1.updatedAt ?? .distantPast) }
        if let recent {
            select(recent.id)
        }
    }

    /// Selects the newest unread session, cycling through them on repeat.
    /// Returns false when nothing is unread so menus can stay disabled.
    @discardableResult
    func selectNextUnreadSession() -> Bool {
        let unread = sessions
            .filter { unreadSessionIDs.contains($0.id) && !$0.isArchived && !$0.isSubagent }
            .sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        guard !unread.isEmpty else { return false }
        let next = unread.first(where: { $0.id != selectedSessionID }) ?? unread.first
        if let next { select(next.id) }
        return true
    }

    /// Clears every per-session value that only makes sense while the row is
    /// live: timers, run bookkeeping, badges, abort state and transient
    /// cards. Deletion and vanish share this list so a new dictionary only
    /// has to be wired once; `perSessionRuntimeKeysForTesting()` enumerates
    /// the same collections to catch future omissions.
    private func purgeRuntimeState(_ id: String) {
        stopPolling(for: id)
        messageLoadTasks.removeValue(forKey: id)?.cancel()
        autoRetryTasksBySession.removeValue(forKey: id)?.cancel()
        autoRetryCountBySession.removeValue(forKey: id)
        activeSessionIDs.remove(id)
        abortingSessionIDs.remove(id)
        abortRequestsBySession.removeValue(forKey: id)
        retryInfoBySession.removeValue(forKey: id)
        unreadSessionIDs.remove(id)
        inlineErrorsBySession.removeValue(forKey: id)
        sessionStatuses.removeValue(forKey: id)
        lastStreamActivityBySession.removeValue(forKey: id)
        runStartedAtBySession.removeValue(forKey: id)
        // Compaction belongs to a row that no longer exists; leaving the
        // marker behind would keep `isCompacting` true if the same id is
        // selected again (or the row returns after a restore), permanently
        // disabling the Compact button.
        updateCompacting(false, for: id)
        // The snapshot can hold pasted-image `data:` URLs (megabytes each);
        // a row the server no longer lists must not keep them alive. It also
        // cannot be retried while vanished, so the text is not lost from the
        // user's point of view — the draft is kept separately.
        lastSentPromptBySession.removeValue(forKey: id)
        // The changed-file badge is derived from session.diff; a row that no
        // longer exists must not keep a stale count alive.
        changedFileCountBySession.removeValue(forKey: id)
        diffLineTotalsBySession.removeValue(forKey: id)
        fileChangeSummaryBySession.removeValue(forKey: id)
        // The abort counter belongs to the row too; keeping it would leak one
        // key per session that disappears without a local delete.
        abortGenerationBySession.removeValue(forKey: id)
        // A rename in flight is keyed by session; the task removes it again
        // when it finishes, so dropping it here only unblocks a recreated row.
        autoTitleInFlight.remove(id)
        generatedTitleIDsBySession.filter { $0.value == id }.keys.forEach {
            generatedTitleInFlight.remove($0)
            generatedTitleRequestsByAsideID.removeValue(forKey: $0)
            asideTextByID.removeValue(forKey: $0)
        }
        generatedTitleIDsBySession = generatedTitleIDsBySession.filter { $0.value != id }
    }

    /// Drops run state for a session the server no longer lists. Unlike
    /// `applyDeletion` this is not a user delete, so drafts and cached
    /// transcripts are left alone (the row may come back after a restore);
    /// only timers, badges and error cards are cleaned up.
    private func forgetVanishedSession(_ id: String) {
        purgeRuntimeState(id)
        // Permission/question cards belong to a session the server no longer
        // lists. Keeping them lets the user answer a request whose endpoint
        // can only 404. Question drafts are deliberately kept: if the row
        // returns, the refreshed card restores the user's selections.
        for request in pendingPermissions where request.sessionID == id {
            notifiedPermissionIDs.remove(request.id)
        }
        pendingPermissions.removeAll { $0.sessionID == id }
        pendingQuestions.removeAll { $0.sessionID == id }
        // The transcript belongs to a row that is gone from the server, so it
        // must not stay painted on the right. The selection and the draft are
        // kept on purpose: a refresh can be temporarily short (server restart,
        // slow pagination) and a user who was typing must not lose their text
        // or be bounced to a different conversation.
        if selectedSessionID == id {
            vanishedSelectedSessionID = id
            messages = []
            isLoadingMessages = false
            todos = []
            diffs = []
            childSessions = []
            isLoadingDiff = false
            clearPendingDeltas()
        }
    }

    private func applyDeletion(of id: String) {
        // Record the tombstone before touching anything else: a queued
        // `performSend`/retry continuation may run as soon as this method
        // yields, and it must see the session as gone.
        deletedSessionIDs.insert(id)
        if selectedSessionID == id { invalidateBlankNewSessionState() }
        if vanishedSelectedSessionID == id { vanishedSelectedSessionID = nil }
        sessions.removeAll { $0.id == id }
        workPanelOpenBySession.removeValue(forKey: id)
        workPanelTabBySession.removeValue(forKey: id)
        if selectedSessionID == id { workPanelTab = .review }
        for request in pendingPermissions where request.sessionID == id {
            notifiedPermissionIDs.remove(request.id)
            rememberDismissedPermission(request.id)
        }
        pendingPermissions.removeAll { $0.sessionID == id }
        for request in pendingQuestions where request.sessionID == id {
            questionDrafts.removeValue(forKey: request.id)
        }
        pendingQuestions.removeAll { $0.sessionID == id }
        draftsBySession.removeValue(forKey: id)
        persistDrafts()
        queuesBySession.removeValue(forKey: id)
        attachmentsBySession.removeValue(forKey: id)
        messageCacheCharacters -= cachedMessageCharacters(for: id)
        messagesCacheBySession.removeValue(forKey: id)
        messageCacheOrder.removeValue(forKey: id)
        if selectedSessionID == id {
            // Buffered deltas belong to the deleted transcript; leaving them
            // would let a later flush append into the next session.
            clearPendingDeltas()
        }
        purgeRuntimeState(id)
        clientAutoTitlesBySession.removeValue(forKey: id)
        manuallyRenamedSessionIDs.remove(id)
        AppSettings.clientAutoTitles = clientAutoTitlesBySession
        AppSettings.manuallyRenamedSessionIDs = Array(manuallyRenamedSessionIDs)
        if pinnedSessionIDs.contains(id) {
            togglePinned(id, pinned: false)
        }
        modelsBySession.removeValue(forKey: id)
        variantsBySession.removeValue(forKey: id)
        agentsBySession.removeValue(forKey: id)
        AppSettings.sessionModels = modelsBySession
        AppSettings.sessionVariants = variantsBySession
        AppSettings.sessionAgents = agentsBySession
        if selectedSessionID == id {
            selectedSessionID = nil
            selectedAgent = nil
            messages = []
            isLoadingMessages = false
            todos = []
            diffs = []
            childSessions = []
            isLoadingDiff = false
            draft = ""
            attachments = []
            queuedPrompts = []
            bumpDraftToken()
            autoSelectRecentSession()
        }
        // Persist after the selection has been cleared or moved; writing
        // earlier would cache the deleted id as the launch selection.
        persistCache()
    }

    /// Aborts the current generation and cancels queued prompts — "stop"
    /// means stop everything.
    func abort(clearQueue: Bool = true) {
        guard let id = selectedSessionID else { return }
        Task { await performAbort(sessionID: id, clearQueue: clearQueue) }
    }

    /// Abort sequence the caller can wait for, so a follow-up prompt_async
    /// (e.g. "send queued prompt now") is not racing the server-side abort.
    @discardableResult
    private func performAbort(
        sessionID id: String,
        clearQueue: Bool,
        flushAfter: Bool = true
    ) async -> AbortOutcome {
        guard !isDeleted(id) else {
            return AbortOutcome(isLatest: false, latestClearsQueue: clearQueue)
        }
        // Cancel the pending auto-retry before inserting the abort flag: the
        // timer wakes on a 2s delay, and finishRun clears the flag below, so
        // without this the retry would resend the prompt after Stop.
        autoRetryTasksBySession.removeValue(forKey: id)?.cancel()
        abortGenerationBySession[id, default: 0] &+= 1
        abortingSessionIDs.insert(id)
        retryInfoBySession.removeValue(forKey: id)
        // Stop means stop everything for this turn, including questions that
        // are waiting for an answer and permissions that are still queued.
        for request in pendingQuestions where request.sessionID == id {
            questionDrafts.removeValue(forKey: request.id)
            // Mirror the permission branch: a refresh or a replayed
            // `question.asked` frame must not put back a card whose run the
            // user just stopped.
            rememberDismissedQuestion(request.id)
        }
        pendingQuestions.removeAll { $0.sessionID == id }
        for request in pendingPermissions where request.sessionID == id {
            notifiedPermissionIDs.remove(request.id)
            rememberDismissedPermission(request.id)
        }
        pendingPermissions.removeAll { $0.sessionID == id }
        if clearQueue {
            setQueue([], for: id)
        }
        let generation = connectionGeneration
        let requestAPI = api
        let sequence = beginAbortRequest(id, clearQueue: clearQueue)
        defer {
            // A reconnect clears the old abort bookkeeping. A late completion
            // from the old request must not decrement a newer abort state for
            // the same session id on the replacement connection.
            if generation == connectionGeneration {
                endAbortRequest(id)
            }
        }
        guard let api = requestAPI else {
            finishRun(id)
            let isLatest = isLatestAbortRequest(id, sequence: sequence)
            let isLast = (abortRequestsBySession[id]?.pendingCount ?? 0) <= 1
            if isLast {
                abortingSessionIDs.remove(id)
            }
            return AbortOutcome(isLatest: isLatest, latestClearsQueue: clearQueue)
        }
        var abortFailed = false
        do {
            let _: EmptyResponse = try await api.post("session/\(id)/abort", body: nil)
        } catch {
            guard generation == connectionGeneration, api === self.api else {
                return AbortOutcome(isLatest: false, latestClearsQueue: clearQueue)
            }
            let kind = failureKind(for: error)
            if kind != .aborted, !isDeleted(id) {
                recordSessionFailure(id, message: UserFacingError.message(error), kind: kind)
                abortFailed = true
            }
        }
        guard generation == connectionGeneration, api === self.api else {
            return AbortOutcome(isLatest: false, latestClearsQueue: clearQueue)
        }
        if abortFailed {
            // The abort request never reached the server (or the server
            // rejected it), so the run may still be generating. Release the
            // abort flag for a later Stop/retry but keep the run active and do
            // not drain the queue into a still-busy server.
            let isLatest = isLatestAbortRequest(id, sequence: sequence)
            let latestClearsQueue = abortRequestsBySession[id]?.latestClearsQueue ?? clearQueue
            let isLast = (abortRequestsBySession[id]?.pendingCount ?? 0) <= 1
            if isLast {
                abortingSessionIDs.remove(id)
            }
            return AbortOutcome(isLatest: isLatest, latestClearsQueue: latestClearsQueue)
        }
        // Only the abort request's own completion releases the abort flag.
        // An SSE `session.error(aborted)` or `session.idle` that lands first
        // must not open the queue while the server is still aborting.
        finishRun(id)
        let isLatest = isLatestAbortRequest(id, sequence: sequence)
        let latestClearsQueue = abortRequestsBySession[id]?.latestClearsQueue ?? clearQueue
        let isLast = (abortRequestsBySession[id]?.pendingCount ?? 0) <= 1
        if isLast {
            abortingSessionIDs.remove(id)
            // The abort response means the server is idle again (or stopped
            // on its own). A newer SendNow still owns the queue even if an
            // older Stop is the last POST to return; a newer Stop already
            // cleared it, so the older request must not resurrect anything.
            if flushAfter, !isDeleted(id), isLatest || !latestClearsQueue {
                flushQueue(for: id)
            }
        }
        return AbortOutcome(isLatest: isLatest, latestClearsQueue: latestClearsQueue)
    }

    /// - Parameter recordDecision: `false` for the automatic path (a saved
    ///   rule already answered this request). Re-recording there would fire a
    ///   server revoke on every auto-denied call and rewrite the same rules
    ///   over and over.
    func reply(to request: PermissionRequest, reply: String, recordDecision: Bool = true) {
        let generation = connectionGeneration
        pendingPermissions.removeAll { $0.id == request.id }
        rememberDismissedPermission(request.id)
        questionDrafts.removeValue(forKey: request.id)
        notifiedPermissionIDs.remove(request.id)
        guard let api else {
            // Nothing reached the server. Do not leave a tombstone behind:
            // the reconnect's pending-request refresh must be able to show
            // this card again.
            dismissedPermissionIDs.removeValue(forKey: request.id)
            errorMessage = NSLocalizedString("Not connected yet — wait for the server to start.", comment: "")
            return
        }
        let body = ["response": reply]
        Task {
            do {
                let _: EmptyResponse = try await api.post(
                    "session/\(request.sessionID)/permissions/\(request.id)",
                    body: try body.jsonData()
                )
                guard generation == connectionGeneration, api === self.api else { return }
                // Persist the decision only after the server accepted the
                // reply; a failed POST must not silently change future calls.
                guard recordDecision else { return }
                if reply == "always" {
                    recordPermissionRule(from: request, allow: true)
                } else if reply == "reject" {
                    recordPermissionRule(from: request, allow: false)
                    await revokeServerAllowRules(
                        for: permissionRuleKeys(request),
                        generation: generation
                    )
                }
            } catch {
                guard generation == connectionGeneration, api === self.api else { return }
                guard !isDeleted(request.sessionID) else { return }
                dismissedPermissionIDs.removeValue(forKey: request.id)
                if !pendingPermissions.contains(where: { $0.id == request.id }) {
                    pendingPermissions.append(request)
                }
                // The failed reply restored the card; re-arm its 10s nudge
                // (the send path cleared `notifiedPermissionIDs` up front and
                // never put it back, so the request could go un-nudged).
                schedulePermissionNotification(for: request)
                errorMessage = UserFacingError.message(error)
            }
        }
    }

    /// 服务端 /api/permission/saved 用 action/resource；事件里的
    /// PermissionRequest 把同类值放在 permission/action。统一为 action|resource。
    private func permissionKind(_ request: PermissionRequest) -> String {
        request.tool ?? ""
    }

    /// How a recorded rule answers an incoming permission request.
    enum PermissionRuleOutcome: Equatable {
        case allow
        case deny
        case ask
    }

    /// The "permission|pattern" keys this request would be remembered by.
    private func permissionRuleKeys(_ request: PermissionRequest) -> [String] {
        let kind = permissionKind(request)
        guard !kind.isEmpty else { return [] }
        let patterns = request.patterns ?? []
        return patterns.isEmpty ? ["\(kind)|"] : patterns.map { "\(kind)|\($0)" }
    }

    private func permissionRuleOutcome(_ request: PermissionRequest) -> PermissionRuleOutcome {
        let keys = permissionRuleKeys(request)
        guard !keys.isEmpty else { return .ask }
        // Deny wins on any pattern: the tool runs every pattern it asked for,
        // so one refusal has to block the whole call.
        if keys.contains(where: { deniedPermissionRules.contains($0) }) { return .deny }
        // Allow needs every pattern. Approving "ls" must not also approve a
        // later "rm -rf" just because both are `bash`.
        if keys.allSatisfy({ savedPermissionRules.contains($0) }) { return .allow }
        return .ask
    }

    /// Records the user's latest decision for these patterns. A key lives in
    /// at most one list, so switching allow → deny (or back) takes effect
    /// instead of leaving an older rule that would answer first.
    private func recordPermissionRule(from request: PermissionRequest, allow: Bool) {
        let keys = permissionRuleKeys(request)
        guard !keys.isEmpty else { return }
        var allowRules = savedPermissionRules.filter { !keys.contains($0) }
        var denyRules = deniedPermissionRules.filter { !keys.contains($0) }
        if allow {
            allowRules.append(contentsOf: keys.filter { !allowRules.contains($0) })
        } else {
            denyRules.append(contentsOf: keys.filter { !denyRules.contains($0) })
        }
        savedPermissionRules = allowRules
        AppSettings.savedPermissionRules = allowRules
        deniedPermissionRules = denyRules
        AppSettings.deniedPermissionRules = denyRules
    }

    /// A deny must also clear any server-side allow for the same keys.
    /// Otherwise the next `/api/permission/saved` refresh (on connect, or
    /// after revoking anything in Settings) would put the allow rule back and
    /// silently override the user's newer refusal.
    private func revokeServerAllowRules(for keys: [String], generation: UInt64) async {
        guard let api, !keys.isEmpty, generation == connectionGeneration else { return }
        guard let response: SavedPermissionResponse = try? await api.get("api/permission/saved") else { return }
        guard generation == connectionGeneration, api === self.api else { return }
        var removed = false
        for entry in response.data ?? [] {
            guard let key = entry.ruleKey, keys.contains(key) else { continue }
            try? await api.delete("api/permission/saved/\(entry.id)")
            removed = true
        }
        if removed {
            NotificationCenter.default.post(name: .savedPermissionsDidChange, object: nil)
        }
    }

    /// Removes one client-side "always deny" rule (Settings → Permissions).
    func revokeDeniedPermissionRule(_ rule: String) {
        guard deniedPermissionRules.contains(rule) else { return }
        deniedPermissionRules.removeAll { $0 == rule }
        AppSettings.deniedPermissionRules = deniedPermissionRules
    }

    /// Removes every client-side "always deny" rule.
    func clearDeniedPermissionRules() {
        guard !deniedPermissionRules.isEmpty else { return }
        deniedPermissionRules = []
        AppSettings.deniedPermissionRules = []
    }

    // MARK: - Permission rule test seams

    private func permissionRequestForTesting(
        tool: String,
        patterns: [String]
    ) -> PermissionRequest {
        PermissionRequest(
            id: "test-\(UUID().uuidString)",
            sessionID: "test-session",
            permission: nil,
            patterns: patterns,
            action: tool
        )
    }

    func recordPermissionDecisionForTesting(tool: String, patterns: [String], allow: Bool) {
        recordPermissionRule(
            from: permissionRequestForTesting(tool: tool, patterns: patterns),
            allow: allow
        )
    }

    func permissionOutcomeForTesting(tool: String, patterns: [String]) -> PermissionRuleOutcome {
        permissionRuleOutcome(
            permissionRequestForTesting(tool: tool, patterns: patterns)
        )
    }

    func applySavedPermissionsForTesting(_ saved: [SavedPermission]) {
        applySavedPermissions(saved)
    }

    /// Per-session fallback snapshot refresh. The SSE stream remains the
    /// primary source of truth; this only keeps the visible transcript honest
    /// while its session still has an active run.
    /// Starts polling only when the session is active and has no live poll
    /// task; repeated busy heartbeats must not reset the 6s stall timer.
    private func ensureFallbackPolling(for sessionID: String) {
        guard activeSessionIDs.contains(sessionID),
              !abortingSessionIDs.contains(sessionID),
              pollTasksBySession[sessionID] == nil else { return }
        startFallbackPolling(for: sessionID)
    }

    private func startFallbackPolling(for sessionID: String) {
        stopPolling(for: sessionID)
        pollTasksBySession[sessionID] = Task { [weak self] in
            // No hard iteration cap: finishRun cancels the loop when the run
            // ends, so very long generations keep their fallback refresh.
            while !Task.isCancelled {
                // The SSE stream normally carries every update; only hit the
                // API while reconnecting (fast tick) or when output stalled
                // (slow tick). Healthy streaming stays fully silent.
                let reconnecting = self?.isReconnecting ?? false
                try? await Task.sleep(nanoseconds: reconnecting ? 2_000_000_000 : 6_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard self.activeSessionIDs.contains(sessionID) else { return }
                // Per-session clock: the global `lastStreamActivity` only
                // tracks the visible session and is refreshed by other
                // sessions' traffic, which would hide a stuck background run.
                let stalled = self.isFallbackStalled(sessionID)
                if (reconnecting || stalled), sessionID == self.selectedSessionID {
                    await self.loadMessages()
                    self.reconcileCompletedRunIfNeeded(sessionID)
                }
            }
        }
    }

    /// Self-heal for a lost `session.idle`: the server marks the final
    /// assistant message with `time.completed` as soon as the run ends. If a
    /// snapshot already contains that marker while we still consider the
    /// session active, the idle event never reached us — finish the run here
    /// so the footer (tokens/duration) stops being suppressed as "streaming".
    private func reconcileCompletedRunIfNeeded(_ sessionID: String) {
        guard activeSessionIDs.contains(sessionID),
              sessionID == selectedSessionID,
              let last = messages.last(where: { $0.info.role == "assistant" }),
              last.info.time?.completed != nil,
              completionBelongsToCurrentRun(sessionID, message: last) else { return }
        finishRun(sessionID)
        sessionStatuses[sessionID] = "idle"
        flushDeltas()
        if !abortingSessionIDs.contains(sessionID) {
            flushQueue(for: sessionID)
        }
        Task { await loadUsage() }
    }

    /// A completed assistant message only proves *this* run ended when it was
    /// created after the prompt was sent. Right after a reconnect the fetched
    /// snapshot can still end on the previous turn's finished reply while the
    /// new one has not been written yet; treating that as completion cleared
    /// the busy state, drained the queue into a still-busy server and skipped
    /// the completion notification.
    private func completionBelongsToCurrentRun(
        _ sessionID: String,
        message: MessageRecord
    ) -> Bool {
        guard let started = runStartedAtBySession[sessionID] else { return false }
        if started == .distantPast { return true }
        guard let created = message.info.time?.created else { return false }
        // Server timestamps are milliseconds on the same machine (seconds on
        // older builds); `serverDate` normalizes either so this comparison does
        // not silently misjudge completion when the unit differs.
        let createdAt = serverDate(milliseconds: created)
        return createdAt >= started.addingTimeInterval(-2)
    }

    private func stopPolling(for sessionID: String) {
        pollTasksBySession[sessionID]?.cancel()
        pollTasksBySession.removeValue(forKey: sessionID)
    }

    private func finishRun(_ sessionID: String, resetRetryBudget: Bool = false) {
        activeSessionIDs.remove(sessionID)
        if !hasPendingAbortRequest(sessionID) {
            abortingSessionIDs.remove(sessionID)
        }
        // The bump exists to invalidate stale captured generations. When the
        // session is already gone (deleted mid-abort, vanished), cleanup
        // already removed the key and a `default: 0` bump would resurrect it
        // as a leak nobody clears; removeValue invalidates exactly the same
        // generations (nil never equals a captured value).
        if isDeleted(sessionID)
            || !sessions.contains(where: { $0.id == sessionID }) {
            abortGenerationBySession.removeValue(forKey: sessionID)
        } else {
            abortGenerationBySession[sessionID, default: 0] &+= 1
        }
        runStartedAtBySession.removeValue(forKey: sessionID)
        retryInfoBySession.removeValue(forKey: sessionID)
        autoRetryTasksBySession.removeValue(forKey: sessionID)?.cancel()
        if resetRetryBudget {
            autoRetryCountBySession.removeValue(forKey: sessionID)
        }
        stopPolling(for: sessionID)
    }

    private func refreshMessagesIfSelected(_ sessionID: String) async {
        guard sessionID == selectedSessionID else { return }
        await loadMessages()
    }

    /// The server writes usage (`tokens`, `time.completed`) after the last
    /// streamed delta, so an idle event alone leaves the final assistant
    /// message without its footer stats. Re-fetch the transcript once the run
    /// finishes; a short retry covers servers that persist stats a beat later.
    private func refreshTranscriptAfterIdle(_ sessionID: String) {
        guard sessionID == selectedSessionID else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.loadMessages()
            guard !self.isDeleted(sessionID),
                  let last = self.messages.last, last.info.role == "assistant",
                  last.info.tokens == nil || last.info.time?.completed == nil else { return }
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard sessionID == self.selectedSessionID,
                  !self.isDeleted(sessionID),
                  !self.isSending else { return }
            await self.loadMessages()
        }
    }

    /// Prefer the HTTP status carried by APIError over keyword guessing on a
    /// rendered message; the latter loses the status code and can mislabel.
    private func failureKind(for error: Error) -> FailureKind {
        if let apiError = error as? APIError { return apiError.kind }
        return FailureKind.classify(error.localizedDescription)
    }

    private func recordSessionFailure(_ sessionID: String, message: String, kind: FailureKind? = nil) {
        guard !isDeleted(sessionID) else { return }
        var error = InlineError(
            sessionID: sessionID,
            message: message,
            kind: kind ?? FailureKind.classify(message)
        )
        if sessionID == selectedSessionID {
            error.tailMessageID = messages.last?.id
        } else {
            // Anchor a background failure to its cached snapshot's tail so a
            // later background snapshot that has moved past it can clear the
            // card (see applyMessageSnapshot). Without an anchor it could
            // never be auto-cleared.
            error.tailMessageID = messagesCacheBySession[sessionID]?.last?.id
        }
        inlineErrorsBySession[sessionID] = error
    }

    /// Network-class send failures get exactly one automatic retry after a
    /// short backoff — transient connection resets recover on their own, and
    /// the ActivityBar shows progress via retryInfo. Anything else, a second
    /// failure, or a missing snapshot surfaces the inline error as before.
    private func maybeAutoRetry(_ sessionID: String, kind: FailureKind, message: String) {
        guard !isDeleted(sessionID) else { return }
        guard kind != .aborted else { return }
        guard kind == .network,
              (autoRetryCountBySession[sessionID] ?? 0) < 1 else {
            recordSessionFailure(sessionID, message: message, kind: kind)
            return
        }
        autoRetryCountBySession[sessionID] = 1
        retryInfoBySession[sessionID] = NSLocalizedString(
            "Network error — retrying…", comment: ""
        )
        let abortGeneration = abortGenerationBySession[sessionID] ?? 0
        // A server restart / manual retry replaces the API instance. A timer
        // started against the old service must not replay a prompt into the
        // new one, even if the abort generation happens to match.
        let generation = connectionGeneration
        let retryAPI = api
        autoRetryTasksBySession.removeValue(forKey: sessionID)?.cancel()
        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.autoRetryTasksBySession.removeValue(forKey: sessionID)
            self.retryInfoBySession.removeValue(forKey: sessionID)
            // Stop may have landed while the timer was waking up.
            guard !self.abortingSessionIDs.contains(sessionID),
                  !self.isDeleted(sessionID),
                  self.vanishedSelectedSessionID != sessionID,
                  self.abortGenerationBySession[sessionID] == abortGeneration,
                  generation == self.connectionGeneration,
                  retryAPI === self.api else { return }
            guard let prompt = self.lastSentPromptBySession[sessionID],
                  self.performSend(prompt, sessionID: sessionID, isAutoRetry: true) else {
                if !self.abortingSessionIDs.contains(sessionID),
                   !self.isDeleted(sessionID),
                   self.vanishedSelectedSessionID != sessionID,
                   self.abortGenerationBySession[sessionID] == abortGeneration {
                    self.recordSessionFailure(sessionID, message: message, kind: kind)
                }
                return
            }
        }
        autoRetryTasksBySession[sessionID] = task
    }

    private func scheduleReconnect() {
        guard api != nil else { return }
        guard !streamRejected else { return }
        isReconnecting = true
        reconnectGeneration &+= 1
        let generation = reconnectGeneration
        reconnectAttempts += 1
        // Exponential backoff: 1s, 2s, 4s, 8s, capped at 16s.
        let delay = min(pow(2.0, Double(min(reconnectAttempts - 1, 4))), 16.0)
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, let api = self.api else { return }
            guard self.reconnectGeneration == generation else { return }
            self.eventStream.connect(baseURL: api.baseURL)
            self.isReconnecting = false
            self.retryTask = nil
        }
    }

    /// Foreground re-probe: App Nap can suspend the reconnect Task while the
    /// app is in the background, leaving `isReconnecting` stuck forever.
    private func recheckConnectionIfNeeded() {
        guard let api else { return }
        reconnectGeneration &+= 1
        // A socket can be closed by the OS while the app sleeps without our
        // `onDisconnect` firing; re-open it instead of silently showing stale
        // transcripts forever.
        // A fatal HTTP response needs an explicit retry; reconnecting here
        // would just reproduce the same rejection every time the app activates.
        if !eventStream.isConnected && !streamRejected {
            reconnectAttempts = 0
            retryTask?.cancel()
            retryTask = nil
            eventStream.connect(baseURL: api.baseURL)
            isReconnecting = false
        }
        // The final usage lands just after the last delta; if we slept through
        // it, the tail keeps its "streaming" look until the next snapshot.
        if let last = messages.last(where: { $0.info.role == "assistant" }),
           last.info.tokens == nil || last.info.time?.completed == nil {
            Task { await loadMessages() }
        }
        guard isReconnecting else { return }
        guard retryTask == nil || retryTask?.isCancelled == true else { return }
        scheduleReconnect()
    }

    /// Routes one server event. Internal so tests can drive the pipeline.
    func handle(_ event: DevEvent) {
        Performance.signposter.emitEvent("SSE.frame.handled", "type=\(event.type)")
        switch event.type {
        case "btw.delta":
            if let asideID = event.property("asideID"),
               let delta = event.property("text"),
               generatedTitleInFlight.contains(asideID) {
                asideTextByID[asideID, default: ""].append(delta)
            }
            return
        case "btw.complete":
            guard let asideID = event.property("asideID"),
                  generatedTitleInFlight.remove(asideID) != nil,
                  let sessionID = generatedTitleIDsBySession.removeValue(forKey: asideID),
                  !isDeleted(sessionID) else { return }
            let prompt = generatedTitleRequestsByAsideID.removeValue(forKey: asideID) ?? ""
            let title = normalizedGeneratedTitle(prompt + (asideTextByID.removeValue(forKey: asideID) ?? ""))
            guard let title else { return }
            Task { await applyGeneratedTitle(title, to: sessionID) }
            return
        case "btw.error":
            if let asideID = event.property("asideID") {
                generatedTitleInFlight.remove(asideID)
                generatedTitleIDsBySession.removeValue(forKey: asideID)
                generatedTitleRequestsByAsideID.removeValue(forKey: asideID)
                asideTextByID.removeValue(forKey: asideID)
            }
            return
        default:
            break
        }
        // A session deleted locally may still have events in flight (its run
        // was active, or another client deleted it). Replaying them would
        // recreate per-session state — unread badges, completion
        // notifications, permission cards — for a conversation the user
        // already removed. Tombstones are cleared on disconnect, so a
        // restored data directory can reuse an id.
        if let eventSessionID = event.property("sessionID"), isDeleted(eventSessionID) {
            return
        }
        switch event.type {
        case "server.connected":
            // A scheduled reconnect must not fire after the stream is healthy
            // again; it would disconnect the live socket.
            reconnectGeneration &+= 1
            retryTask?.cancel()
            retryTask = nil
            reconnectAttempts = 0
            isReconnecting = false
            streamRejected = false
            errorMessage = nil
            Task { await refresh() }
            Task { await loadMessages() }
            Task { await loadBranch() }
            Task { await loadUsage() }
            Task { await loadCommands() }
            Task { await loadAgreement() }
            // A reconnect can miss the original ask while the socket was
            // down; re-sync pending cards so the agent is not left blocked.
            Task { await refreshPendingRequests() }
        case "session.created", "session.updated":
            guard let info = event.object("info"), let session: Session = decode(.object(info)) else { return }
            var incoming = session
            if let promptTitle = clientAutoTitlesBySession[session.id],
               !manuallyRenamedSessionIDs.contains(session.id),
               isPlaceholderTitle(session.title) {
                incoming.title = promptTitle
            } else if clientAutoTitlesBySession[session.id] != nil,
                      !manuallyRenamedSessionIDs.contains(session.id),
                      !isPlaceholderTitle(session.title) {
                clientAutoTitlesBySession.removeValue(forKey: session.id)
                AppSettings.clientAutoTitles = clientAutoTitlesBySession
            }
            guard let local = sessions.first(where: { $0.id == session.id }) else {
                upsert(incoming)
                return
            }
            // Avoid resetting a newer local title from a stale SSE snapshot:
            // the PATCH response can arrive after the stream echo.
            if autoTitleInFlight.contains(session.id),
               !isPlaceholderTitle(local.title),
               isPlaceholderTitle(incoming.title) {
                return
            }
            upsert(incoming)
        case "session.deleted":
            if let id = event.property("sessionID") {
                applyDeletion(of: id)
                Task { await loadUsage() }
            }
        case "session.idle":
            guard let sessionID = event.property("sessionID") else {
                Task { await loadUsage() }
                return
            }
            let wasGenerating = activeSessionIDs.contains(sessionID)
                || (sessionStatuses[sessionID].map { $0 != "idle" } ?? false)
            // The run may have been deleted locally while this idle event was
            // in flight; do not re-create status, unread, or notifications.
            guard !isDeleted(sessionID) else { return }
            sessionStatuses[sessionID] = "idle"
            // A successful idle must run the same teardown as every other
            // completion path: clear the run start, cancel a pending 2s
            // auto-retry, and reset its budget. A pure status event for a
            // session that never ran must not seed abort-generation state.
            let needsRunCleanup = wasGenerating
                || runStartedAtBySession[sessionID] != nil
                || autoRetryTasksBySession[sessionID] != nil
            if needsRunCleanup {
                finishRun(sessionID, resetRetryBudget: true)
            } else {
                stopPolling(for: sessionID)
            }
            if sessionID == selectedSessionID {
                flushDeltas()
            }
            refreshTranscriptAfterIdle(sessionID)
            // During an explicit abort, wait for the abort response before
            // draining the queue so prompt_async cannot race the server.
            if !abortingSessionIDs.contains(sessionID) {
                flushQueue(for: sessionID)
            }
            if wasGenerating {
                notifyCompletion(sessionID: sessionID)
            }
            generateTitleIfNeeded(sessionID: sessionID)
            // 后台会话的 SSE 增量被 upsert/append 的 selectedSessionID 守卫
            // 丢弃；空闲时抓一次快照存入缓存，切回时立即可见完整转写。
            if sessionID != selectedSessionID {
                Task { [weak self] in
                    await self?.loadMessages(for: sessionID)
                }
            }
            markUnreadIfNeeded(sessionID, wasGenerating: wasGenerating)
            Task { await loadUsage() }
        case "session.status":
            guard let sessionID = event.property("sessionID") else { return }
            guard !isDeleted(sessionID) else { return }
            // Status/heartbeat traffic is proof the run is alive even while a
            // long tool call emits no text, so it also resets the stall hint.
            noteStreamActivity(for: sessionID)
            let status = event.object("status")
            let statusType = status?["type"]?.stringValue ?? event.property("status")
            let wasGenerating = activeSessionIDs.contains(sessionID)
                || (sessionStatuses[sessionID].map { $0 != "idle" } ?? false)
            sessionStatuses[sessionID] = statusType
            if statusType == "idle" {
                let needsRunCleanup = wasGenerating
                    || runStartedAtBySession[sessionID] != nil
                    || autoRetryTasksBySession[sessionID] != nil
                if needsRunCleanup {
                    finishRun(sessionID, resetRetryBudget: true)
                } else {
                    stopPolling(for: sessionID)
                }
                if sessionID == selectedSessionID {
                    flushDeltas()
                }
                refreshTranscriptAfterIdle(sessionID)
                if !abortingSessionIDs.contains(sessionID) {
                    flushQueue(for: sessionID)
                }
                // Some servers report completion only via session.status.
                // Without this, a background session keeps the mid-stream
                // snapshot and switches back without final token/time stats.
                if sessionID != selectedSessionID {
                    Task { [weak self] in await self?.loadMessages(for: sessionID) }
                }
                // Servers that report completion only through session.status
                // would otherwise finish silently: no chime, no notification.
                if wasGenerating {
                    notifyCompletion(sessionID: sessionID)
                }
                generateTitleIfNeeded(sessionID: sessionID)
                markUnreadIfNeeded(sessionID, wasGenerating: wasGenerating)
                Task { await loadUsage() }
            } else if statusType == "retry" {
                // Schema: {type: "retry", attempt, message} — keep the
                // generating state and surface the reason.
                activeSessionIDs.insert(sessionID)
                let attempt = status?["attempt"]?.intValue
                let message = status?["message"]?.stringValue
                let info = [attempt.map { "attempt \($0)" }, message]
                    .compactMap { $0 }.joined(separator: " · ")
                if info.isEmpty {
                    retryInfoBySession.removeValue(forKey: sessionID)
                } else {
                    retryInfoBySession[sessionID] = info
                }
                if sessionID == selectedSessionID {
                    ensureFallbackPolling(for: sessionID)
                }
            } else if statusType == "busy" {
                activeSessionIDs.insert(sessionID)
                retryInfoBySession.removeValue(forKey: sessionID)
                if sessionID == selectedSessionID {
                    ensureFallbackPolling(for: sessionID)
                }
            }
        case "message.updated":
            guard let info = event.object("info"),
                  let sessionID = event.property("sessionID"),
                  let infoRecord: MessageInfo = decode(.object(info)) else { return }
            upsert(infoRecord, in: sessionID)
        case "message.part.updated":
            guard let partObject = event.object("part"),
                  let sessionID = event.property("sessionID"),
                  let part: Part = decode(.object(partObject)),
                  let messageID = partObject["messageID"]?.displayText else { return }
            // The server's part supersedes any buffered deltas for it.
            let key = DeltaKey(messageID: messageID, partID: part.id)
            pendingDeltaByKey.removeValue(forKey: key)
            pendingDeltaAttemptsByKey.removeValue(forKey: key)
            noteStreamActivity(for: sessionID)
            upsert(part, messageID: messageID, in: sessionID)
        case "message.part.delta":
            guard let sessionID = event.property("sessionID"),
                  let messageID = event.property("messageID"),
                  let partID = event.property("partID"),
                  let delta = event.property("delta") else { return }
            // The delta names the part field it modifies; only append text.
            // (Older servers omitted `field`, so treat nil as text too.)
            let field = event.property("field") ?? "text"
            guard field == "text" else { return }
            append(delta, to: partID, in: messageID, sessionID: sessionID)
        case "session.next.text.started", "session.next.reasoning.started":
            guard let sessionID = event.property("sessionID"),
                  let messageID = event.property("assistantMessageID"),
                  let partID = event.property("textID") ?? event.property("reasoningID") else { return }
            let partType = event.type.hasPrefix("session.next.reasoning") ? "reasoning" : "text"
            noteStreamActivity(for: sessionID)
            upsert(Part(id: partID, type: partType, text: ""), messageID: messageID, in: sessionID)
        case "session.next.text.delta", "session.next.reasoning.delta":
            guard let sessionID = event.property("sessionID"),
                  let messageID = event.property("assistantMessageID"),
                  let partID = event.property("textID") ?? event.property("reasoningID"),
                  let delta = event.property("delta") else { return }
            append(delta, to: partID, in: messageID, sessionID: sessionID)
        case "session.next.text.ended", "session.next.reasoning.ended":
            guard let sessionID = event.property("sessionID"),
                  let messageID = event.property("assistantMessageID"),
                  let partID = event.property("textID") ?? event.property("reasoningID"),
                  let text = event.property("text") else { return }
            let partType = event.type.hasPrefix("session.next.reasoning") ? "reasoning" : "text"
            noteStreamActivity(for: sessionID)
            upsert(Part(id: partID, type: partType, text: text), messageID: messageID, in: sessionID)
            clearPendingDeltas(for: DeltaKey(messageID: messageID, partID: partID))
        case "permission.asked", "permission.v2.asked":
            guard let properties = event.properties,
                  let request: PermissionRequest = decode(properties) else { return }
            guard !isDeleted(request.sessionID) else { return }
            // Keep the tombstone for its full TTL. Removing it here let a
            // second replayed frame revive the card and fire the notification
            // again; the question branch already returns without consuming it.
            guard !isPermissionDismissed(request.id) else { return }
            // A recorded rule answers the request without surfacing the
            // banner; otherwise the user decides.
            switch permissionRuleOutcome(request) {
            case .allow:
                reply(to: request, reply: "once", recordDecision: false)
                return
            case .deny:
                reply(to: request, reply: "reject", recordDecision: false)
                return
            case .ask:
                break
            }
            if !pendingPermissions.contains(where: { $0.id == request.id }) {
                pendingPermissions.append(request)
                schedulePermissionNotification()
            }
        case "permission.replied", "permission.v2.replied":
            // Different deveco builds report the id under different keys.
            let replyID = event.property("requestID") ?? event.property("permissionID")
                ?? event.property("id")
            if let replyID {
                pendingPermissions.removeAll { $0.id == replyID }
                notifiedPermissionIDs.remove(replyID)
                rememberDismissedPermission(replyID)
            }
        case "question.asked", "question.v2.asked":
            guard let properties = event.properties,
                  let request: UserQuestionRequest = decode(properties) else { return }
            guard !isDeleted(request.sessionID) else { return }
            if let dismissedAt = dismissedQuestionIDs[request.id],
               Date().timeIntervalSince(dismissedAt) < Self.questionTombstoneTTL { return }
            dismissedQuestionIDs.removeValue(forKey: request.id)
            if !pendingQuestions.contains(where: { $0.id == request.id }) {
                pendingQuestions.append(request)
            }
        case "question.replied", "question.v2.replied",
             "question.rejected", "question.v2.rejected":
            if let id = event.property("requestID") ?? event.property("id") {
                // The card may still be on screen (answered in another
                // client), and an in-flight refresh may still return it.
                rememberDismissedQuestion(id)
                pendingQuestions.removeAll { $0.id == id }
                questionDrafts.removeValue(forKey: id)
            }
        case "vcs.branch.updated":
            vcsBranch = event.property("branch")
        case "installation.update-available":
            updateAvailable = true
        case "session.error":
            // Schema: error is {name, data:{message, ...}} — the official web
            // client reads data.message; keep the string form as a fallback.
            var consentGate = false
            var errorText = ""
            if let error = event.object("error") {
                let name = error["name"]?.stringValue
                let message = error["data"]?.objectValue?["message"]?.stringValue
                let candidates = [name, message].compactMap { $0 }
                errorText = candidates.joined(separator: ": ")
                consentGate = candidates.contains { Self.isAgreementGateError($0) }
            } else if let message = event.property("error") {
                errorText = message
                consentGate = Self.isAgreementGateError(message)
            }
            if consentGate {
                handleAgreementGate(errorText: errorText, sessionID: event.property("sessionID"))
            } else if !errorText.isEmpty {
                // Session-scoped errors show inline in the conversation; server
                // level ones stay in the global banner. Both get a failure
                // category so the UI can suggest the next step.
                let kind = FailureKind.classify(errorText)
                if let sessionID = event.property("sessionID") {
                    guard !isDeleted(sessionID) else { return }
                    if kind == .aborted {
                        // A late abort echo must only release a run that was
                        // actually aborted. Calling finishRun unconditionally
                        // bumps the abort generation, cancelling an already
                        // queued network retry and silently dropping the
                        // prompt.
                        if hasPendingAbortRequest(sessionID) || abortingSessionIDs.contains(sessionID) {
                            finishRun(sessionID)
                            inlineErrorsBySession.removeValue(forKey: sessionID)
                        }
                        return
                    }
                    finishRun(sessionID)
                    maybeAutoRetry(sessionID, kind: kind, message: errorText)
                } else {
                    if kind != .aborted {
                        errorMessage = kind.label + ": " + errorText
                    }
                }
            }
        case "todo.updated":
            guard let sessionID = event.property("sessionID"),
                  sessionID == selectedSessionID,
                  let properties = event.properties,
                  let todosValue = properties.objectValue?["todos"] else { return }
            noteStreamActivity(for: sessionID)
            todos = decode(.array(todosValue.arrayValue ?? [])) ?? todos
        case "session.diff":
            guard let sessionID = event.property("sessionID"),
                  !isDeleted(sessionID),
                  let properties = event.properties,
                  let diffValue = properties.objectValue?["diff"] else { return }
            // Decode once. A malformed payload leaves the previous state intact
            // rather than showing an empty changes list.
            guard let incoming: [FileDiff] = decode(.array(diffValue.arrayValue ?? [])) else { return }
            // Track the count for every session so background work surfaces a
            // sidebar badge; only the selected session keeps the full diff list
            // that the Review panel renders.
            applyDiffSnapshot(incoming, for: sessionID)
        case "message.removed":
            guard sessionIDMatches(event), let messageID = event.property("messageID") else { return }
            messages.removeAll { $0.id == messageID }
        case "message.part.removed":
            guard sessionIDMatches(event), let messageID = event.property("messageID"),
                  let partID = event.property("partID") else { return }
            if let index = messages.firstIndex(where: { $0.id == messageID }) {
                messages[index].parts.removeAll { $0.id == partID }
            }
        default:
            break
        }
    }

    /// deveco has shipped two agreement-gate messages: the original
    /// "product agreement consent required" and the newer "service agreements
    /// changed". Both mean the same thing — no model call can proceed until the
    /// user accepts the current terms. Match them in one place so a wording
    /// change cannot silently fall through to the generic Retry card.
    private static func isAgreementGateError(_ text: String) -> Bool {
        let normalized = text.lowercased()
        return normalized.contains("product agreement")
            || normalized.contains("service agreement")
            || normalized.contains("agreements changed")
            || normalized.contains("auth consent")
    }

    /// `GET /session/{id}/message` carries `info.error` on failed turns. SSE
    /// can be missed during reconnect or replay, so snapshots must reconstruct
    /// the same user-visible state the live event would have produced.
    private static func messageErrorText(_ info: MessageInfo) -> String? {
        guard let error = info.error else { return nil }
        if case .string(let text) = error { return text }
        guard case .object(let object) = error else { return nil }
        let name = object["name"]?.stringValue
        let data = object["data"]?.objectValue
        let message = data?["message"]?.stringValue
            ?? data?["error"]?.stringValue
            ?? object["message"]?.stringValue
        let parts = [name, message].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ": ")
    }

    private static func messageErrorIsAgreementGate(_ info: MessageInfo) -> Bool {
        guard let error = info.error else { return false }
        if case .string(let text) = error { return isAgreementGateError(text) }
        guard case .object(let object) = error else { return false }
        let values = [object["name"]?.stringValue,
                      object["message"]?.stringValue,
                      object["data"]?.objectValue?["message"]?.stringValue]
        return values.compactMap { $0 }.contains { isAgreementGateError($0) }
    }

    private static func agreementNeedsServerUpload(_ agreement: ProductAgreement?) -> Bool {
        guard let state = agreement?.upload?.state?.lowercased(), !state.isEmpty else { return false }
        return state != "uploaded" && state != "accepted" && state != "complete" && state != "completed"
    }

    /// Agreement errors have two distinct causes. `accepted=false` needs an
    /// in-app consent card; `accepted=true` with a pending upload is already
    /// user-approved, so showing a consent card sends the user in a circle.
    /// Surface the server error immediately, then confirm with the latest
    /// agreement state when it arrives.
    private func handleAgreementGate(errorText: String, sessionID: String?) {
        if Self.agreementNeedsServerUpload(productAgreement) {
            needsConsent = false
            if let sessionID, !isDeleted(sessionID) {
                recordSessionFailure(sessionID, message: errorText, kind: .agreementPending)
            }
            return
        }
        needsConsent = true
        if let sessionID {
            inlineErrorsBySession.removeValue(forKey: sessionID)
        }
        Task { await loadAgreement() }
    }

    /// Reconstructs the UI state for failed turns present in a REST snapshot.
    /// An agreement gate wins over a generic inline card: the user needs to
    /// accept the updated terms, not retry the same blocked request.
    private func syncSnapshotErrors(_ fetched: [MessageRecord], sessionID id: String) {
        let failed = fetched.last { Self.messageErrorText($0.info) != nil }
        guard let failed, let text = Self.messageErrorText(failed.info) else {
            if id == selectedSessionID, inlineErrorsBySession[id]?.message.contains(
                "agreements changed"
            ) == true {
                inlineErrorsBySession.removeValue(forKey: id)
            }
            return
        }
        if Self.messageErrorIsAgreementGate(failed.info) {
            if Self.agreementNeedsServerUpload(productAgreement) {
                handleAgreementGate(errorText: text, sessionID: id)
            } else {
                handleAgreementGate(errorText: text, sessionID: id)
            }
            return
        }
        guard id == selectedSessionID, inlineErrorsBySession[id] == nil else { return }
        recordSessionFailure(id, message: text, kind: FailureKind.classify(text))
    }

    /// Posts a system notification and plays a sound when a session finishes
    /// generating — only for background sessions, like a mature chat client.
    private func notifyCompletion(sessionID: String?) {
        // Only background work deserves an audible nudge. Playing for the
        // conversation the user is watching is noise, despite the old comment.
        // NSApp is an IUO and is nil in headless test runs; optional chaining
        // keeps notification logic from crashing when no app is present.
        let appIsActive = NSApp?.isActive ?? false
        let isBackgroundSession = sessionID == nil || sessionID != selectedSessionID
        guard !appIsActive || isBackgroundSession else { return }
        guard AppSettings.notifyOnComplete else { return }
        // Sound is part of the completion notification, not a separate
        // channel: turning notifications off must also stop the bell.
        if AppSettings.playSoundOnComplete {
            NSSound(named: "Glass")?.play()
        }
        // "Only background sessions" is a user setting, not a function of
        // whether the app happens to be active. The first guard already
        // suppresses noise for the conversation the user is watching.
        if AppSettings.notifyOnlyWhenBackground, !isBackgroundSession { return }
        let title = sessions.first { $0.id == sessionID }?.displayTitle
            ?? NSLocalizedString("Session", comment: "")
        let content = UNMutableNotificationContent()
        content.title = NSLocalizedString("Generation finished", comment: "")
        content.body = String(
            format: NSLocalizedString("“%@” finished generating.", comment: ""),
            title
        )
        if let sessionID {
            content.userInfo = ["sessionID": sessionID]
        }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// A background run that reached idle is "new activity" until the user
    /// opens that conversation. If a queued prompt immediately started a new
    /// run, leave the session in busy state instead.
    private func markUnreadIfNeeded(_ sessionID: String, wasGenerating: Bool) {
        guard wasGenerating,
              sessionID != selectedSessionID,
              !activeSessionIDs.contains(sessionID) else { return }
        unreadSessionIDs.insert(sessionID)
    }

    /// If a permission request sits unanswered for 10s while the app is in
    /// the background, nudge with a notification (generation is blocked).
    /// Each request nudges at most once, even while others are still pending.
    private var notifiedPermissionIDs: Set<String> = []
    private static let maxNotifiedPermissionIDs = 128

    private func schedulePermissionNotification(for request: PermissionRequest? = nil) {
        guard AppSettings.notifyOnComplete else { return }
        guard let request = request ?? pendingPermissions.last,
              !notifiedPermissionIDs.contains(request.id) else { return }
        notifiedPermissionIDs.insert(request.id)
        if notifiedPermissionIDs.count > Self.maxNotifiedPermissionIDs {
            if let oldest = notifiedPermissionIDs.first {
                notifiedPermissionIDs.remove(oldest)
            }
        }
        let tool = request.title
        let permissionSessionID = request.sessionID
        Task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !isDeleted(permissionSessionID),
                  pendingPermissions.contains(where: { $0.id == request.id }),
                  notifiedPermissionIDs.contains(request.id),
                  !(NSApp?.isActive ?? false) else { return }
            let content = UNMutableNotificationContent()
            content.title = NSLocalizedString("Permission needed", comment: "")
            content.body = tool
            content.userInfo = ["sessionID": permissionSessionID]
            let request = UNNotificationRequest(identifier: "permission-\(UUID().uuidString)", content: content, trigger: nil)
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    private func decode<T: Decodable>(_ value: JSONValue) -> T? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder.deveco.decode(T.self, from: data)
    }

    private func sessionIDMatches(_ event: DevEvent) -> Bool {
        event.property("sessionID") == selectedSessionID
    }

    private func upsert(_ session: Session) {
        // `session.created`/`session.updated` name the id inside `info`
        // rather than as a top-level property, so the event-level tombstone
        // guard cannot see it. A late create echo must not re-add a session
        // the user just deleted.
        guard !isDeleted(session.id) else { return }
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[index] = session
        } else {
            sessions.insert(session, at: 0)
        }
        if session.id == selectedSessionID,
           !isPlaceholderTitle(session.title) {
            invalidateBlankNewSessionState()
        }
    }

    private func upsert(_ info: MessageInfo, in sessionID: String) {
        guard sessionID == selectedSessionID else { return }
        // A fresh assistant turn means the previous failure no longer
        // describes the tail of the conversation: drop the stale card even
        // when the retry was started outside this window.
        if info.role == "assistant" {
            clearStaleInlineError(in: sessionID)
        }
        if let index = messages.firstIndex(where: { $0.id == info.id }) {
            messages[index].info = info
        } else {
            messages.append(MessageRecord(info: info, parts: []))
        }
    }

    private func upsert(_ part: Part, messageID: String, in sessionID: String) {
        guard sessionID == selectedSessionID else { return }
        clearStaleInlineError(in: sessionID)
        if let messageIndex = messages.firstIndex(where: { $0.id == messageID }) {
            if let partIndex = messages[messageIndex].parts.firstIndex(where: { $0.id == part.id }) {
                messages[messageIndex].parts[partIndex] = part
            } else {
                messages[messageIndex].parts.append(part)
            }
        } else {
            messages.append(
                MessageRecord(
                    info: MessageInfo(id: messageID, role: "assistant", modelID: nil, providerID: nil),
                    parts: [part]
                )
            )
        }
    }

    /// Removes the inline failure once a newer turn starts producing output,
    /// so a recovered conversation never keeps an obsolete error card. The
    /// failure remembers the transcript tail it described; anything arriving
    /// beyond that tail supersedes it.
    private func clearStaleInlineError(in sessionID: String) {
        guard let error = inlineErrorsBySession[sessionID],
              let tail = error.tailMessageID,
              let index = messages.firstIndex(where: { $0.id == tail }),
              index < messages.count - 1
        else { return }
        inlineErrorsBySession.removeValue(forKey: sessionID)
    }

    /// Snapshot equivalent of `clearStaleInlineError`: the failure described a
    /// specific transcript tail, so a reload that no longer ends there means
    /// the conversation recovered and the card is obsolete.
    private func clearInlineErrorIfTranscriptMovedPast(_ snapshot: [MessageRecord], sessionID: String) {
        guard let error = inlineErrorsBySession[sessionID] else { return }
        // No anchor (the failure happened in a background session that had no
        // snapshot yet) means there is nothing to compare against; keep it.
        guard let tail = error.tailMessageID else { return }
        guard let index = snapshot.firstIndex(where: { $0.id == tail }) else {
            // The message the failure pointed at is gone (reverted, deleted or
            // replaced by a retry), so the card can no longer be attached.
            inlineErrorsBySession.removeValue(forKey: sessionID)
            return
        }
        if index < snapshot.count - 1 {
            inlineErrorsBySession.removeValue(forKey: sessionID)
        }
    }

    /// Buffers streaming deltas and flushes them to the published transcript
    /// at most every ~30ms — frequent enough to feel like continuous typing,
    /// still coalescing the bursts delivered by SSE frames.
    private func append(_ delta: String, to partID: String, in messageID: String, sessionID: String) {
        // Record activity before the visibility guard: a background run that
        // is streaming normally must not look stalled the moment the user
        // switches back to it.
        noteStreamActivity(for: sessionID)
        guard sessionID == selectedSessionID else { return }
        let key = DeltaKey(messageID: messageID, partID: partID)
        pendingDeltaByKey[key, default: ""] += delta
        if let buffered = pendingDeltaByKey[key],
           buffered.count > Self.maxPendingDeltaCharactersPerPart {
            pendingDeltaByKey[key] = String(buffered.suffix(Self.maxPendingDeltaCharactersPerPart))
        }
        // A fresh delta means the part may have just been created; retry from
        // a clean slate instead of inheriting the previous budget. Once the
        // deltas stop, the cap below still retires a part that never appears.
        pendingDeltaAttemptsByKey[key] = 0
        let buffered = pendingDeltaByKey[key]?.count ?? 0
        if Date().timeIntervalSince(lastDeltaFlush) >= 0.03 || buffered > 8_192 {
            flushDeltas()
        }
        scheduleDeltaFlush()
    }

    private func clearPendingDeltas() {
        pendingDeltaByKey.removeAll()
        pendingDeltaAttemptsByKey.removeAll()
    }

    private func clearPendingDeltas(for key: DeltaKey) {
        pendingDeltaByKey.removeValue(forKey: key)
        pendingDeltaAttemptsByKey.removeValue(forKey: key)
    }

    /// The 30ms batching timer was meant to drain the tail of a stream; it
    /// was scheduled nowhere, so a final short delta stayed buffered until
    /// the next event arrived. One coalesced timer per active burst.
    private func scheduleDeltaFlush() {
        guard !pendingDeltaByKey.isEmpty, deltaFlushTask == nil else { return }
        deltaFlushGeneration &+= 1
        let generation = deltaFlushGeneration
        deltaFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000)
            guard let self,
                  !Task.isCancelled,
                  self.deltaFlushGeneration == generation else { return }
            if !self.pendingDeltaByKey.isEmpty { self.flushDeltas() }
            // 只有当前注册的任务可以清理/续约；被 disconnect 取消或替换的
            // 旧任务醒来执行时不会清掉新任务的引用。
            guard self.deltaFlushGeneration == generation else { return }
            self.deltaFlushTask = nil
            if !self.pendingDeltaByKey.isEmpty { self.scheduleDeltaFlush() }
        }
    }

    /// How many trailing messages the delta flush looks at before falling back
    /// to indexing the whole transcript. A stream appends to the newest
    /// assistant message, so the first message is nearly always a hit.
    private static let deltaTailWindow = 4

    private func flushDeltas() {
        guard !pendingDeltaByKey.isEmpty else { return }
        // Resolve against the tail first, then index the rest only if a delta
        // really belongs to an older message. The previous version indexed
        // every part of the transcript on every flush — a 500-message session
        // paid a full walk up to 33 times a second to find one streaming part.
        var partLocations: [DeltaKey: (message: Int, part: Int)] = [:]
        var missing = pendingDeltaByKey
        let tailStart = max(0, messages.count - Self.deltaTailWindow)
        for messageIndex in stride(from: messages.count - 1, through: tailStart, by: -1)
        where !missing.isEmpty {
            for (partIndex, part) in messages[messageIndex].parts.enumerated() {
                let key = DeltaKey(messageID: messages[messageIndex].id, partID: part.id)
                if missing[key] != nil {
                    partLocations[key] = (messageIndex, partIndex)
                    missing.removeValue(forKey: key)
                }
            }
        }
        if !missing.isEmpty {
            for messageIndex in 0..<tailStart {
                let message = messages[messageIndex]
                for (partIndex, part) in message.parts.enumerated() {
                    let key = DeltaKey(messageID: message.id, partID: part.id)
                    if missing[key] != nil {
                        partLocations[key] = (messageIndex, partIndex)
                        missing.removeValue(forKey: key)
                    }
                }
            }
        }
        var mutated = false
        var mutatedParts = 0
        var unresolved: [DeltaKey: String] = [:]
        for (key, delta) in pendingDeltaByKey {
            if let location = partLocations[key] {
                messages[location.message].parts[location.part].text =
                    (messages[location.message].parts[location.part].text ?? "") + delta
                pendingDeltaAttemptsByKey.removeValue(forKey: key)
                mutated = true
                mutatedParts += 1
            } else {
                // The part hasn't been created yet; keep its deltas buffered
                // for a few flush cycles. A delta whose part never appears
                // (e.g. from a session we stopped following) used to be
                // requeued forever, keeping the 30ms timer awake.
                let attempts = (pendingDeltaAttemptsByKey[key] ?? 0) + 1
                if attempts >= Self.maxPendingDeltaAttempts {
                    pendingDeltaAttemptsByKey.removeValue(forKey: key)
                } else {
                    pendingDeltaAttemptsByKey[key] = attempts
                    unresolved[key] = (unresolved[key] ?? "") + delta
                }
            }
        }
        pendingDeltaByKey = unresolved
        lastDeltaFlush = Date()
        if mutated {
            Performance.signposter.emitEvent(
                "Transcript.deltaFlushed",
                "parts=\(mutatedParts) unresolved=\(unresolved.count)"
            )
            if let id = selectedSessionID {
                noteStreamActivity(for: id)
            }
        }
    }

    /// Re-sends the last prompt of the selected session (inline error Retry).
    func retryLastPrompt() {
        guard let id = selectedSessionID, let prompt = lastSentPromptBySession[id] else { return }
        guard vanishedSelectedSessionID != id else {
            reportVanishedSessionSendBlocked()
            return
        }
        inlineErrorsBySession.removeValue(forKey: id)
        if isSending {
            enqueue(QueuedPrompt(prompt: prompt), for: id)
            return
        }
        if !performSend(prompt, sessionID: id) {
            enqueue(QueuedPrompt(prompt: prompt), for: id)
        }
    }

    /// Rolls back the latest turn and re-sends the same prompt, keeping the
    /// model/variant and attachments that produced it. Used by the transcript's
    /// "Regenerate" action.
    func regenerateLastResponse() async {
        guard let id = selectedSessionID,
              let user = messages.last(where: { $0.info.role == "user" }) else { return }
        guard !isDeleted(id) else { return }
        guard vanishedSelectedSessionID != id else {
            reportVanishedSessionSendBlocked()
            return
        }
        let prompt = lastSentPromptBySession[id] ?? PromptSnapshot(
            text: user.parts
                .filter { $0.type == "text" && !$0.isInjected }
                .compactMap(\.text)
                .joined(separator: "\n"),
            model: selectedModel,
            variant: selectedVariant,
            agent: selectedAgent,
            attachments: user.parts.compactMap { part in
                guard part.type == "file", let url = part.url else { return nil }
                return PendingAttachment(
                    mime: part.mime ?? "application/octet-stream",
                    filename: part.filename,
                    url: url,
                    thumbnail: Self.attachmentThumbnail(url: url, mime: part.mime)
                )
            }
        )
        // Re-sending after a failed rollback would append a second turn
        // instead of regenerating the last one.
        guard await revert(to: user) else { return }
        guard selectedSessionID == id, !isDeleted(id) else { return }
        guard vanishedSelectedSessionID != id else {
            reportVanishedSessionSendBlocked()
            return
        }
        inlineErrorsBySession.removeValue(forKey: id)
        if !performSend(prompt, sessionID: id) {
            enqueue(QueuedPrompt(prompt: prompt), for: id)
        }
    }
}
