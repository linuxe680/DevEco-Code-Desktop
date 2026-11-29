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
}

/// Everything needed to send one prompt, captured at submission time.
/// Queueing and retrying must never read mutable composer state later.
struct PromptSnapshot {
    let text: String
    let model: String?
    let variant: String?
    let attachments: [PendingAttachment]
}

struct QueuedPrompt: Identifiable {
    let id: UUID
    let prompt: PromptSnapshot

    var text: String { prompt.text }
    var model: String? { prompt.model }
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
        attachments: [PendingAttachment] = []
    ) {
        self.id = id
        self.prompt = PromptSnapshot(
            text: text,
            model: model,
            variant: variant,
            attachments: attachments
        )
    }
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
    @Published private(set) var vcsStatus: [VcsStatus] = []
    @Published private(set) var vcsDiffs: [VcsDiff] = []
    @Published private(set) var childSessions: [Session] = []
    /// Durable "always allow" rules the client records itself; the deveco
    /// server only remembers them for the lifetime of one server process.
    @Published private(set) var savedPermissionRules: [String] = AppSettings.savedPermissionRules
    @Published private(set) var abortingSessionIDs: Set<String> = []
    var isSending: Bool {
        guard let id = selectedSessionID else { return false }
        return activeSessionIDs.contains(id) || abortingSessionIDs.contains(id)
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
    /// File changes of the selected session, from session.diff / GET session/{id}/diff.
    @Published var diffs: [FileDiff] = []
    @Published var isLoadingDiff = false
    @Published var isCompacting = false
    /// Pending "agent asks the user" requests, from question.asked events.
    @Published var pendingQuestions: [UserQuestionRequest] = [] {
        didSet { pendingRequestsRevision &+= 1 }
    }
    /// In-progress answers keyed by request id. Views are reused by SwiftUI;
    /// without this a second ask inherits the first ask's selections.
    private var questionDrafts: [String: QuestionDraft] = [:]

    func questionDraft(for id: String) -> QuestionDraft {
        questionDrafts[id] ?? QuestionDraft()
    }

    func updateQuestionDraft(for id: String, _ update: (inout QuestionDraft) -> Void) {
        var draft = questionDrafts[id] ?? QuestionDraft()
        update(&draft)
        questionDrafts[id] = draft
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
    /// Current git branch of the project (GET /vcs + vcs.branch.updated).
    @Published var vcsBranch: String?
    /// Aggregated usage for the project (GET /stats/usage).
    @Published var usage: UsageSummary?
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
    private static func thumbnailData(from data: Data) -> Data? {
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

    func removeAttachment(_ attachment: PendingAttachment) {
        guard let id = selectedSessionID else { return }
        attachments.removeAll { $0.id == attachment.id }
        attachmentsBySession[id] = attachments
    }

    private func appendAttachment(_ attachment: PendingAttachment) {
        guard let id = selectedSessionID else { return }
        attachments.append(attachment)
        attachmentsBySession[id] = attachments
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
    @Published private(set) var draftToken = UUID()
    @Published var draft = "" {
        didSet {
            guard oldValue != draft, let id = selectedSessionID else { return }
            draftsBySession[id] = draft
            scheduleDraftPersist()
        }
    }

    func bumpDraftToken() { draftToken = UUID() }
    @Published var selectedModel: String? {
        didSet {
            if oldValue != selectedModel {
                selectedVariant = nil
            }
            stashModelForSelectedSession()
        }
    }
    /// Reasoning-effort style variant for the selected model (nil = default).
    @Published var selectedVariant: String? {
        didSet {
            stashVariantForSelectedSession()
        }
    }
    /// Bumped whenever the transcript mutates; drives follow-scroll in the chat view.
    @Published private(set) var streamTick = 0

    private var api: APIClient?
    var apiForTools: APIClient? { api }
    func setToolError(_ message: String) { errorMessage = message }
    var fallbackDirectory: String?
    var currentDirectory: String? {
        if let directory = selectedSession?.directory, !directory.isEmpty { return directory }
        if let directory = fallbackDirectory, !directory.isEmpty { return directory }
        return nil
    }
    func vcsQuery(mode: String? = nil) -> [String: String] {
        var query = APIClient.locationQuery(directory: currentDirectory, workspace: nil)
        if let mode { query["mode"] = mode }
        return query
    }
    let eventStream = EventStream()

    private var retryTask: Task<Void, Never>?
    private var pollTasksBySession: [String: Task<Void, Never>] = [:]
    /// 后台会话在 idle 时抓取的消息快照。切回该会话时先展示缓存，
    /// 避免 SSE 增量因 `sessionID != selectedSessionID` 被丢弃后只显示空态。
    private var messagesCacheBySession: [String: [MessageRecord]] = [:]
    /// Message snapshots are only a fast first-paint cache. Keep the newest
    /// few; everything else is re-fetched from the server on demand instead
    /// of growing one full transcript copy per visited session.
    private static let maxMessageCacheEntries = 8
    private static let maxMessageCacheCharacters = 400_000
    private var messageCacheCharacters = 0

    private func cacheMessages(_ messages: [MessageRecord], for id: String) {
        let characters = messages.reduce(0) { total, message in
            total + message.parts.reduce(0) { $0 + ($1.text?.count ?? 0) }
        }
        if messagesCacheBySession[id] == nil {
            evictOldestMessageCache(keeping: id, requiredCharacters: characters)
        } else {
            messageCacheCharacters -= cachedMessageCharacters(for: id)
        }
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
            let candidate = messagesCacheBySession.keys.first { $0 != id }
            guard let candidate else { return }
            messageCacheCharacters -= cachedMessageCharacters(for: candidate)
            messagesCacheBySession.removeValue(forKey: candidate)
        }
    }

    private func clearMessageCache() {
        messagesCacheBySession.removeAll()
        messageCacheCharacters = 0
    }

    private var reconnectAttempts = 0
    /// Invalidates reconnect closures that were scheduled before a healthy
    /// connection or an explicit foreground check took over.
    private var reconnectGeneration = 0
    /// A Stop request must invalidate every already-scheduled retry even if
    /// `finishRun` clears the abort flag before the timer wakes up.
    private var abortGenerationBySession: [String: Int] = [:]
    /// Test-only hook: mirrors a scheduled auto retry without making a real
    /// network request. Returns whether the retry survived generation checks.
    func testAutoRetrySurvives(sessionID: String, generation: Int) -> Bool {
        !abortingSessionIDs.contains(sessionID)
            && abortGenerationBySession[sessionID] == generation
    }

    func pendingDeltaBytesForTesting(partID: String) -> Int {
        pendingDeltas[partID]?.utf8.count ?? 0
    }

    func appendForTesting(_ delta: String, partID: String) {
        append(delta, to: partID, in: "msg_test", sessionID: selectedSessionID ?? "test")
    }

    func testAbortGeneration(for sessionID: String) -> Int {
        abortGenerationBySession[sessionID] ?? 0
    }

    func finishRunForTesting(_ sessionID: String) {
        finishRun(sessionID)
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
    /// The server's configured default model ("providerID/modelID"), mirroring
    /// GET /config's `model`. Used when a session has no explicit pick so new
    /// sessions show (and send) the real model instead of "Server default".
    var serverDefaultModel = ""
    /// Every model id ("providerID/modelID") the server can currently run.
    /// A session's saved pick may point at a provider that has since been
    /// removed; sends must fall back instead of failing with a provider error.
    var availableModels: Set<String> = []
    private var autoTitleInFlight = Set<String>()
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
    private var pendingDeltas: [String: String] = [:]
    /// A single huge part can still hold tens of MB before it is flushed.
    /// Bound the buffered tail so a runaway server event cannot allocate
    /// without limit.
    private static let maxPendingDeltaBytesPerPart = 64 * 1024
    /// How many flush cycles each buffered part has gone unresolved. A delta
    /// for a part the snapshot never creates used to be re-queued forever,
    /// keeping the 30ms timer alive for the lifetime of the app.
    private var pendingDeltaAttempts: [String: Int] = [:]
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

    init() {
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
            let stored = modelsBySession[id].flatMap { $0.isEmpty ? nil : $0 }
                ?? sessions.first(where: { $0.id == id })?.model?.modelID
                ?? (AppSettings.defaultSessionModel.isEmpty ? nil : AppSettings.defaultSessionModel)
            selectedModel = stored
            selectedVariant = variantsBySession[id].flatMap { $0.isEmpty ? nil : $0 }
            draft = draftsBySession[id] ?? ""
        }
        eventStream.onEvent = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        eventStream.onDisconnect = { [weak self] in
            Task { @MainActor in self?.scheduleReconnect() }
        }
        eventStream.onStalled = { [weak self] in
            Task { @MainActor in
                guard let self, self.api != nil else { return }
                // Force a fresh socket without clearing the session list:
                // a silent SSE connection is the classic "app froze" symptom.
                self.eventStream.disconnect()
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
                }
            }
        )
    }

    func connect(baseURL: URL) {
        if let api, api.baseURL == baseURL, eventStream.isConnected { return }
        // A pending reconnect from the previous server must not wake up later
        // and tear down this freshly connected stream.
        retryTask?.cancel()
        retryTask = nil
        reconnectGeneration &+= 1
        api = APIClient(baseURL: baseURL)
        reconnectAttempts = 0
        isReconnecting = false
        streamRejected = false
        eventStream.connect(baseURL: baseURL)
        if selectedModel == nil {
            let preferred = AppSettings.defaultSessionModel
            if !preferred.isEmpty { selectedModel = preferred }
        }
        Task { await refresh() }
        Task { await refreshPendingRequests() }
        Task { await loadBranch() }
        Task { await loadUsage() }
        Task { await loadCommands() }
        Task { await loadAgreement() }
        Task { await syncSavedPermissionsFromServer() }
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
        streamRejected = false
        errorMessage = nil
        isReconnecting = false
        reconnectAttempts = 0
        retryTask?.cancel()
        retryTask = nil
        reconnectGeneration &+= 1
        eventStream.connect(baseURL: api.baseURL)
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
        do {
            let response: SavedPermissionResponse = try await api.get("api/permission/saved")
            let rules = (response.data ?? []).compactMap { saved -> String? in
                let action = saved.action ?? ""
                let resource = saved.resource ?? ""
                if action.isEmpty { return nil }
                return resource.isEmpty ? "\(action)|" : "\(action)|\(resource)"
            }
            savedPermissionRules = rules
            AppSettings.savedPermissionRules = rules
        } catch {
            // 服务端不可用时保留上次缓存，不阻塞连接。
        }
    }

    func disconnect() {
        api = nil
        eventStream.disconnect()
        selectedSessionID = nil
        errorMessage = nil
        isCompacting = false
        needsConsent = false
        productAgreement = nil
        isAcceptingConsent = false
        autoTitleInFlight.removeAll()
        clientAutoTitlesBySession = AppSettings.clientAutoTitles
        manuallyRenamedSessionIDs = Set(AppSettings.manuallyRenamedSessionIDs)
        workPanelOpenBySession = [:]
        workPanelTabBySession = [:]
        workPanelTab = .review
        isReconnecting = false
        streamRejected = false
        retryTask?.cancel()
        retryTask = nil
        pollTasksBySession.values.forEach { $0.cancel() }
        pollTasksBySession = [:]
        messageLoadTasks.values.forEach { $0.cancel() }
        messageLoadTasks = [:]
        pendingDeltas = [:]
        pendingDeltaAttempts = [:]
        lastDeltaFlush = .distantPast
        deltaFlushGeneration &+= 1
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        lastStreamActivity = Date()
        notifiedPermissionIDs.removeAll()
        activeSessionIDs = []
        abortingSessionIDs = []
        draft = ""
        attachments = []
        queuedPrompts = []
        queuesBySession = [:]
        attachmentsBySession = [:]
        sessionStatuses = [:]
        lastSentPromptBySession = [:]
        autoRetryCountBySession = [:]
        autoRetryTasksBySession.values.forEach { $0.cancel() }
        autoRetryTasksBySession = [:]
        clearMessageCache()
        sessions = []
        messages = []
        isLoadingMessages = false
        pendingPermissions = []
        pendingQuestions = []
        questionDrafts = [:]
        inlineErrorsBySession = [:]
        unreadSessionIDs = []
        todos = []
        diffs = []
        retryInfoBySession = [:]
        vcsBranch = nil
        usage = nil
        commands = []
        draftToken = UUID()
    }

    var selectedSession: Session? {
        sessions.first { $0.id == selectedSessionID }
    }

    func refresh() async {
        guard let api else { return }
        do {
            sessions = try await api.get("session")
            reconcileClientTitles()
            let ids = Set(sessions.map(\.id))
            sessionStatuses = sessionStatuses.filter { ids.contains($0.key) }
            unreadSessionIDs.formIntersection(ids)
            inlineErrorsBySession = inlineErrorsBySession.filter { ids.contains($0.key) }
            // Drop per-session picks for deleted sessions.
            if !modelsBySession.keys.allSatisfy(ids.contains)
                || !variantsBySession.keys.allSatisfy(ids.contains) {
                modelsBySession = modelsBySession.filter { ids.contains($0.key) }
                variantsBySession = variantsBySession.filter { ids.contains($0.key) }
                AppSettings.sessionModels = modelsBySession
                AppSettings.sessionVariants = variantsBySession
            }
            persistCache()
            // A session that never had an explicit local pick follows the
            // model the server remembered for it. Re-apply that after refresh
            // so reopening the app does not silently fall back to the global
            // default (the user reported this as "model not saved").
            if let id = selectedSessionID,
               modelsBySession[id] == nil,
               let serverModel = sessions.first(where: { $0.id == id })?.model?.modelID,
               !serverModel.isEmpty,
               selectedModel != serverModel {
                selectedModel = serverModel
            }
            // Open on the most recent conversation instead of a dead input.
            if selectedSessionID == nil || !ids.contains(selectedSessionID ?? "") {
                if sessions.isEmpty { selectedSessionID = nil }
                autoSelectRecentSession()
            }
            Task { await loadUsage() }
        } catch {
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
        do {
            let pending: [UserQuestionRequest] = try await api.get("question")
            pendingQuestions = pending
        } catch {
            // Non-fatal: the stream will deliver new asks, and the transcript
            // still shows the tool call awaiting an answer.
        }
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

    /// Flushes pending draft text before the process exits.
    func flushDrafts() {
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
                  !manuallyRenamedSessionIDs.contains(id) else { continue }
            if sessions[index].title != promptTitle {
                sessions[index].title = promptTitle
                changed = true
            }
        }
        if changed { persistCache() }
    }

    func createSession() {
        guard let api else {
            errorMessage = NSLocalizedString("Not connected yet — wait for the server to start.", comment: "")
            return
        }
        let localizedTitle = NSLocalizedString("New session", comment: "")
        let body = ["title": localizedTitle]
        Task {
            do {
                var session: Session = try await api.post("session", body: try body.jsonData())
                if session.title != localizedTitle {
                    session.title = localizedTitle
                }
                sessions.insert(session, at: 0)
                select(session.id)
            } catch {
                errorMessage = UserFacingError.message(error)
            }
        }
    }

    func setWorkPanelTab(_ tab: WorkPanelTab) {
        workPanelTab = tab
        if let id = selectedSessionID { workPanelTabBySession[id] = tab }
    }

    func select(_ id: String) {
        guard selectedSessionID != id else { return }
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
            modelsBySession[old] = selectedModel ?? ""
            variantsBySession[old] = selectedVariant ?? ""
            workPanelTabBySession[old] = workPanelTab
            // 切走前保存当前会话的转写，供再次切回时秒显。
            if !messages.isEmpty { cacheMessages(messages, for: old) }
        }
        unreadSessionIDs.remove(id)
        selectedSessionID = id
        if let tab = workPanelTabBySession[id] { workPanelTab = tab }
        persistCache()
        // 后台会话空闲时已抓过快照，先展示它，避免空白闪烁。
        messages = messagesCacheBySession[id] ?? []
        isLoadingMessages = true
        todos = []
        diffs = []
        pendingDeltas.removeAll()
        pendingDeltaAttempts.removeAll()
        draft = draftsBySession[id] ?? ""
        if draft != oldDraft { draftToken = UUID() }
        queuedPrompts = queuesBySession[id] ?? []
        attachments = attachmentsBySession[id] ?? []
        // Restore this session's model/variant pick. Capture both BEFORE any
        // assignment: setting selectedModel cascades (didSet resets
        // selectedVariant, whose didSet re-stashes) and would otherwise
        // clobber the stored variant for the new session before it's read.
        //
        // "" entry = user explicitly chose "Server default" for this session;
        // no entry = fall back to the app-wide default model.
        let restoredVariant = variantsBySession[id].flatMap { $0.isEmpty ? nil : $0 }
        let globalDefault: String? = {
            if !AppSettings.defaultSessionModel.isEmpty {
                return AppSettings.defaultSessionModel
            }
            return serverDefaultModel.isEmpty ? nil : serverDefaultModel
        }()
        let storedModel = modelsBySession[id].map { $0.isEmpty ? nil : $0 } ?? nil
        let restoredModel = resolvedModel(storedModel)
            ?? resolvedModel(sessions.first(where: { $0.id == id })?.model?.modelID)
            ?? resolvedModel(globalDefault)
        selectedModel = restoredModel
        selectedVariant = restoredVariant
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

    private func stashVariantForSelectedSession() {
        guard let id = selectedSessionID else { return }
        variantsBySession[id] = selectedVariant ?? ""
        AppSettings.sessionVariants = variantsBySession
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
        do {
            let fetched: [TodoItem] = try await api.get("session/\(id)/todo")
            guard id == selectedSessionID else { return }
            todos = fetched
        } catch {
            // Todos are optional decoration; ignore fetch failures quietly.
        }
    }

    func loadDiff() async {
        guard let api, let id = selectedSessionID else { return }
        isLoadingDiff = true
        defer { isLoadingDiff = false }
        do {
            let fetched: [FileDiff] = try await api.get("session/\(id)/diff")
            guard id == selectedSessionID else { return }
            diffs = fetched
        } catch {
            errorMessage = UserFacingError.message(error)
        }
    }

    func loadVCS() async {
        guard let api else { return }
        do {
            let status: [VcsStatus] = try await api.get("vcs/status", query: vcsQuery())
            let diffs: [VcsDiff] = try await api.get("vcs/diff", query: vcsQuery(mode: "git"))
            vcsStatus = status
            vcsDiffs = diffs
        } catch {
            errorMessage = UserFacingError.message(error)
        }
    }

    func applyVCSPatch(_ patch: String) async -> Bool {
        guard let api else { return false }
        do {
            let response: VcsApplyResponse = try await api.post(
                "vcs/apply",
                query: vcsQuery(),
                body: try VcsApplyRequest(patch: patch).jsonData()
            )
            guard response.applied else { return false }
            await loadVCS()
            await loadDiff()
            return true
        } catch {
            errorMessage = UserFacingError.message(error)
            return false
        }
    }

    func loadChildSessions() async {
        guard let api, let id = selectedSessionID else { return }
        do {
            let query = APIClient.locationQuery(directory: currentDirectory, workspace: nil)
            let fetched: [Session] = try await api.get("session/\(id)/children", query: query)
            guard selectedSessionID == id else { return }
            childSessions = fetched
        } catch {
            childSessions = []
            errorMessage = UserFacingError.message(error)
        }
    }

    func summarizeSelectedSession() async {
        guard let api, let id = selectedSessionID,
              let model = selectedModel,
              let slash = model.firstIndex(of: "/") else { return }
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
            await loadMessages()
        } catch {
            errorMessage = UserFacingError.message(error)
        }
    }

    func shareSelectedSession() async {
        guard let api, let id = selectedSessionID else { return }
        do {
            let updated: Session = try await api.post("session/\(id)/share", body: nil)
            upsert(updated)
        } catch {
            errorMessage = UserFacingError.message(error)
        }
    }

    func unshareSelectedSession() async {
        guard let api, let id = selectedSessionID else { return }
        do {
            let updated: Session = try await api.delete("session/\(id)/share")
            upsert(updated)
        } catch {
            errorMessage = UserFacingError.message(error)
        }
    }

    /// Compresses the conversation context (POST /session/{id}/compact).
    /// Verified live: only the bare route exists in deveco 0.3.0 — the /api/
    /// variant answers 503.
    func compact() async {
        guard let api, let id = selectedSessionID, !isCompacting else { return }
        isCompacting = true
        defer { isCompacting = false }
        do {
            try await api.postNoContent("session/\(id)/compact")
            await loadMessages()
        } catch {
            errorMessage = UserFacingError.message(error)
        }
    }

    /// Rolls the session back to just before the given message.
    func revert(to message: MessageRecord) async {
        guard let api, let id = selectedSessionID else { return }
        do {
            let body = ["messageID": message.id]
            let updated: Session = try await api.post("session/\(id)/revert", body: try body.jsonData())
            upsert(updated)
            await loadMessages()
            // The rollback changes the file set; stale diffs/todos mislead.
            Task { await loadDiff() }
            Task { await loadTodos() }
        } catch {
            errorMessage = UserFacingError.message(error)
        }
    }

    func unrevert() async {
        guard let api, let id = selectedSessionID else { return }
        do {
            try await api.postNoContent("session/\(id)/unrevert")
            await refresh()
            await loadMessages()
        } catch {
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
        removePendingQuestion(request.id)
        do {
            let body = ["answers": answers]
            try await api.postNoContent("question/\(request.id)/reply", body: body.jsonData())
        } catch {
            if !pendingQuestions.contains(where: { $0.id == request.id }) {
                restorePendingQuestion(request)
            }
            errorMessage = UserFacingError.message(error)
        }
    }

    /// Skips a question request; the agent decides how to proceed.
    func rejectQuestion(_ request: UserQuestionRequest) async {
        guard let api else { return }
        removePendingQuestion(request.id)
        do {
            try await api.postNoContent("question/\(request.id)/reject")
        } catch {
            if !pendingQuestions.contains(where: { $0.id == request.id }) {
                restorePendingQuestion(request)
            }
            errorMessage = UserFacingError.message(error)
        }
    }

    /// Stale SSE replies can arrive after the user has answered a newer
    /// request with the same question text. Keep a short-lived tombstone so
    /// only the request the user actually answered stays dismissed.
    private func removePendingQuestion(_ id: String) {
        guard pendingQuestions.contains(where: { $0.id == id }) else { return }
        dismissedQuestionIDs[id] = Date()
        let cutoff = Date().addingTimeInterval(-Self.questionTombstoneTTL)
        dismissedQuestionIDs = dismissedQuestionIDs.filter { $0.value > cutoff }
        if dismissedQuestionIDs.count > Self.maxQuestionTombstones,
           let oldest = dismissedQuestionIDs.min(by: { $0.value < $1.value })?.key {
            dismissedQuestionIDs.removeValue(forKey: oldest)
        }
        pendingQuestions.removeAll { $0.id == id }
        questionDrafts.removeValue(forKey: id)
    }

    private func restorePendingQuestion(_ request: UserQuestionRequest) {
        if let dismissedAt = dismissedQuestionIDs[request.id],
           Date().timeIntervalSince(dismissedAt) < Self.questionTombstoneTTL { return }
        pendingQuestions.append(request)
    }

    // MARK: Project-level info

    func loadBranch() async {
        guard let api else { return }
        do {
            let info: VcsInfo = try await api.get("vcs")
            vcsBranch = info.branch
        } catch {
            // Non-git projects are fine; leave the branch hidden.
        }
    }

    func loadUsage() async {
        guard let api else { return }
        do {
            usage = try await api.get("stats/usage")
        } catch {
            // Usage is optional decoration; ignore fetch failures quietly.
        }
    }

    func loadCommands() async {
        guard let api else { return }
        do {
            let fetched: [DevCommand] = try await api.get("command")
            commands = fetched.sorted { $0.name < $1.name }
        } catch {
            // Commands are optional decoration; ignore fetch failures quietly.
        }
    }

    func loadAgreement() async {
        guard let api else { return }
        do {
            let agreement: ProductAgreement = try await api.get("global/product-agreement")
            productAgreement = agreement
            needsConsent = agreement.accepted == false
        } catch {
            // Older servers may not expose the endpoint; don't nag.
        }
    }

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
        // Coalesce concurrent refreshes for the same session. They would all
        // write the same snapshot and repeatedly clear buffered deltas.
        if let existing = messageLoadTasks[id], !existing.isCancelled {
            await existing.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.loadMessagesUncoalesced(sessionID: id, isExplicit: sessionID == nil)
        }
        messageLoadTasks[id] = task
        await task.value
        if messageLoadTasks[id] == task { messageLoadTasks.removeValue(forKey: id) }
    }

    private func loadMessagesUncoalesced(sessionID id: String, isExplicit: Bool) async {
        guard let api else { return }
        let isVisible = id == selectedSessionID
        if isVisible { isLoadingMessages = true }
        defer {
            if isVisible && id == selectedSessionID { isLoadingMessages = false }
        }
        do {
            let fetched: [MessageRecord] = try await api.get("session/\(id)/message")
            if !isVisible {
                // 后台快照：只缓存，绝不触碰当前 UI 状态。
                cacheMessages(fetched, for: id)
                return
            }
            // Another select may have happened while the request was in flight.
            guard id == selectedSessionID else {
                cacheMessages(fetched, for: id)
                return
            }
            messages = fetched
            cacheMessages(fetched, for: id)
            clearInlineErrorIfTranscriptMovedPast(fetched, sessionID: id)
            // The snapshot supersedes every buffered delta: the server writes
            // state before emitting events, so anything still buffered is
            // already included in `fetched`. Keeping it would append the same
            // text twice (the fallback poll runs every 2s mid-stream).
            // Keep only deltas for parts that are not in the snapshot yet:
            // SSE can deliver a delta between the server's snapshot read and
            // this assignment, and dropping it loses streamed text.
            let snapshotPartIDs = Set(fetched.flatMap(\.parts).map(\.id))
            for partID in pendingDeltas.keys where snapshotPartIDs.contains(partID) {
                pendingDeltas.removeValue(forKey: partID)
                pendingDeltaAttempts.removeValue(forKey: partID)
            }
            autoTitleFromFirstMessageIfNeeded()
        } catch {
            guard isExplicit else { return }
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

    func send() {
        guard api != nil, let sessionID = selectedSessionID else { return }
        var state = composerState(for: sessionID)
        guard let submission = state.submit(
            model: selectedModel,
            variant: selectedVariant,
            isBusy: isSending
        ) else { return }
        applyComposerState(state, for: sessionID)
        let prompt = submission.snapshot
        recordHistory(prompt.text)

        // While the session generates (or an abort is still landing), prompts
        // join a queue that flushes on idle.
        if submission.queued {
            enqueue(QueuedPrompt(prompt: prompt), for: sessionID)
            return
        }
        if !performSend(prompt, sessionID: sessionID) {
            enqueue(QueuedPrompt(prompt: prompt), for: sessionID)
        }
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
        state.editQueued(prompt, model: restoredModel, variant: restoredVariant)
        applyComposerState(state, for: id)
        setModel(restoredModel, for: id)
        setVariant(restoredVariant, for: id)
    }

    /// Aborts the current generation (keeping the rest of the queue) and
    /// sends this queued prompt immediately. Waits for the abort response so
    /// the server is idle before prompt_async lands.
    func sendQueuedNow(_ prompt: QueuedPrompt) async {
        guard let id = selectedSessionID else { return }
        var state = composerState(for: id)
        state.removeQueued(id: prompt.id)
        setQueue(state.queue, for: id)
        await performAbort(sessionID: id, clearQueue: false, flushAfter: false)
        // Do not require the session to still be selected: the user may switch
        // away during the awaited abort, and returning here would silently drop
        // the prompt we already removed from the queue. Only skip when the
        // prompt is back in the queue (an idle flush raced us), to avoid
        // sending it twice.
        guard !queue(for: id).contains(where: { $0.id == prompt.id }) else { return }
        if !performSend(prompt.prompt, sessionID: id) {
            enqueue(prompt, for: id, atFront: true)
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
        if draft != oldDraft { draftToken = UUID() }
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
        parts.append(["type": "text", "text": prompt.text])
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
        guard let api,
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
                attachments: prompt.attachments
            )
            if id == selectedSessionID {
                selectedModel = model
            }
            modelsBySession[id] = model ?? ""
            AppSettings.sessionModels = modelsBySession
        }
        activeSessionIDs.insert(id)
        inlineErrorsBySession.removeValue(forKey: id)
        lastSentPromptBySession[id] = prompt
        // A user-initiated send earns a fresh automatic retry; the retry
        // itself must not reset the counter, or a flapping network could
        // retry forever.
        if !isAutoRetry {
            autoRetryCountBySession[id] = 0
        }
        autoTitleIfNeeded(sessionID: id, prompt: prompt.text)
        // draft is a plain @Published value: bump once for every code-driven
        // replacement so the NSTextView can clear exactly once per send.
        draftToken = UUID()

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
                        attachments: prompt.attachments
                    )
                    let _: EmptyResponse = try await api.post("session/\(id)/command", body: data)
                    await refreshMessagesIfSelected(id)
                    startFallbackPolling(for: id)
                } catch {
                    let kind = failureKind(for: error)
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
                let _: EmptyResponse = try await api.post("session/\(id)/prompt_async", body: data)
                await refreshMessagesIfSelected(id)
                startFallbackPolling(for: id)
                // The session stays active until the server reports idle.
            } catch {
                let kind = failureKind(for: error)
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
        var queue = queue(for: sessionID)
        if atFront {
            queue.insert(prompt, at: 0)
        } else {
            queue.append(prompt)
        }
        setQueue(queue, for: sessionID)
    }

    private func flushQueue(for sessionID: String) {
        guard !activeSessionIDs.contains(sessionID),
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
        var history = AppSettings.promptHistory
        history.removeAll { $0 == text }
        history.append(text)
        AppSettings.promptHistory = history
    }

    /// Give brand-new sessions a recognizable title from the first prompt.
    private func autoTitleIfNeeded(sessionID: String, prompt: String) {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }
        guard isPlaceholderTitle(session.title), let title = titleSeed(from: prompt) else { return }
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
            .filter { $0.type == "text" }
            .compactMap(\.text)
            .joined(separator: "\n") ?? ""
        guard let title = titleSeed(from: firstPrompt) else { return }
        applyAutoTitle(title, to: session)
    }

    private func isPlaceholderTitle(_ title: String?) -> Bool {
        let value = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value.isEmpty
            || value == "new session"
            || value == "untitled session"
            || value == NSLocalizedString("New session", comment: "").lowercased()
            || value == NSLocalizedString("Untitled session", comment: "").lowercased()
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
        AppSettings.clientAutoTitles = clientAutoTitlesBySession
        AppSettings.manuallyRenamedSessionIDs = Array(manuallyRenamedSessionIDs)
    }

    /// Test seam for simulating an explicit user rename.
    func markManuallyRenamed(_ sessionID: String) {
        manuallyRenamedSessionIDs.insert(sessionID)
        clientAutoTitlesBySession.removeValue(forKey: sessionID)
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
        let text = message.parts
            .filter { $0.type == "text" }
            .compactMap { $0.text }
            .joined(separator: "\n")
        do {
            let body = ["messageID": message.info.id]
            let updated: Session = try await api.post("session/\(id)/revert", body: try body.jsonData())
            upsert(updated)
            // The user may have switched conversations while the revert was
            // in flight; only prefill the composer if that session is still
            // the visible one, otherwise the old message's text would land in
            // an unrelated session's draft.
            guard id == selectedSessionID else { return }
            await loadMessages()
            Task { await loadDiff() }
            Task { await loadTodos() }
            let oldDraft = draft
            draft = text
            if draft != oldDraft { draftToken = UUID() }
        } catch {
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
        do {
            let newSession: Session = try await api.post("session/\(session.id)/fork", body: nil)
            upsert(newSession)
            select(newSession.id)
        } catch {
            errorMessage = UserFacingError.message(error)
        }
    }

    func rename(_ session: Session, to title: String) async {
        await rename(session, to: title, isAutomatic: false)
    }

    private func rename(_ session: Session, to title: String, isAutomatic: Bool) async {
        guard let api else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != session.title else { return }
        if !isAutomatic {
            manuallyRenamedSessionIDs.insert(session.id)
            clientAutoTitlesBySession.removeValue(forKey: session.id)
            AppSettings.manuallyRenamedSessionIDs = Array(manuallyRenamedSessionIDs)
            AppSettings.clientAutoTitles = clientAutoTitlesBySession
        }
        do {
            let body = ["title": trimmed]
            let updated: Session = try await api.patch("session/\(session.id)", body: try body.jsonData())
            if autoTitleInFlight.contains(session.id),
               let local = sessions.first(where: { $0.id == session.id }),
               local.title == trimmed {
                persistCache()
            } else {
                upsert(updated)
            }
            reconcileClientTitles()
        } catch {
            errorMessage = UserFacingError.message(error)
        }
    }

    func setArchived(_ session: Session, _ archived: Bool) async {
        guard let api else { return }
        let stamp: Double = archived ? Date().timeIntervalSince1970 * 1000 : 0
        do {
            let body = ["time": ["archived": stamp]]
            let updated: Session = try await api.patch("session/\(session.id)", body: try body.jsonData())
            upsert(updated)
        } catch {
            errorMessage = UserFacingError.message(error)
        }
    }

    func deleteSession(_ session: Session) async {
        guard let api else { return }
        do {
            try await api.delete("session/\(session.id)")
            applyDeletion(of: session.id)
        } catch {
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
        guard mode != accessMode else { return }
        struct Body: Encodable { let permission: [PermissionRule] }
        do {
            let updated: Session = try await api.patch(
                "session/\(id)",
                body: try Body(permission: mode.rules).jsonData()
            )
            upsert(updated)
        } catch {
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

    private func applyDeletion(of id: String) {
        sessions.removeAll { $0.id == id }
        workPanelOpenBySession.removeValue(forKey: id)
        workPanelTabBySession.removeValue(forKey: id)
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
        lastSentPromptBySession.removeValue(forKey: id)
        sessionStatuses.removeValue(forKey: id)
        activeSessionIDs.remove(id)
        abortingSessionIDs.remove(id)
        retryInfoBySession.removeValue(forKey: id)
        inlineErrorsBySession.removeValue(forKey: id)
        unreadSessionIDs.remove(id)
        stopPolling(for: id)
        autoRetryCountBySession.removeValue(forKey: id)
        autoRetryTasksBySession.removeValue(forKey: id)?.cancel()
        clientAutoTitlesBySession.removeValue(forKey: id)
        manuallyRenamedSessionIDs.remove(id)
        AppSettings.clientAutoTitles = clientAutoTitlesBySession
        AppSettings.manuallyRenamedSessionIDs = Array(manuallyRenamedSessionIDs)
        if pinnedSessionIDs.contains(id) {
            togglePinned(id, pinned: false)
        }
        modelsBySession.removeValue(forKey: id)
        variantsBySession.removeValue(forKey: id)
        AppSettings.sessionModels = modelsBySession
        AppSettings.sessionVariants = variantsBySession
        if selectedSessionID == id {
            selectedSessionID = nil
            messages = []
            isLoadingMessages = false
            todos = []
            diffs = []
            inlineErrorsBySession.removeValue(forKey: id)
            autoSelectRecentSession()
        }
    }

    /// Aborts the current generation and cancels queued prompts — "stop"
    /// means stop everything.
    func abort(clearQueue: Bool = true) {
        guard let id = selectedSessionID else { return }
        Task { await performAbort(sessionID: id, clearQueue: clearQueue) }
    }

    /// Abort sequence the caller can wait for, so a follow-up prompt_async
    /// (e.g. "send queued prompt now") is not racing the server-side abort.
    private func performAbort(sessionID id: String, clearQueue: Bool, flushAfter: Bool = true) async {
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
        }
        pendingQuestions.removeAll { $0.sessionID == id }
        for request in pendingPermissions where request.sessionID == id {
            notifiedPermissionIDs.remove(request.id)
        }
        pendingPermissions.removeAll { $0.sessionID == id }
        if clearQueue {
            setQueue([], for: id)
        }
        guard let api else {
            finishRun(id)
            return
        }
        do {
            let _: EmptyResponse = try await api.post("session/\(id)/abort", body: nil)
        } catch {
            let kind = failureKind(for: error)
            if kind != .aborted {
                recordSessionFailure(id, message: UserFacingError.message(error), kind: kind)
            }
        }
        finishRun(id)
        // The abort response means the server is idle again (or stopped on
        // its own); anything queued during the window can go out now.
        if flushAfter {
            flushQueue(for: id)
        }
    }

    func reply(to request: PermissionRequest, reply: String) {
        pendingPermissions.removeAll { $0.id == request.id }
        questionDrafts.removeValue(forKey: request.id)
        notifiedPermissionIDs.remove(request.id)
        guard let api else {
            errorMessage = NSLocalizedString("Not connected yet — wait for the server to start.", comment: "")
            return
        }
        let body = ["response": reply]
        if reply == "always" {
            savePermissionRule(from: request)
        }
        Task {
            do {
                let _: EmptyResponse = try await api.post(
                    "session/\(request.sessionID)/permissions/\(request.id)",
                    body: try body.jsonData()
                )
            } catch {
                if !pendingPermissions.contains(where: { $0.id == request.id }) {
                    pendingPermissions.append(request)
                }
                errorMessage = UserFacingError.message(error)
            }
        }
    }

    /// 服务端 /api/permission/saved 用 action/resource；事件里的
    /// PermissionRequest 把同类值放在 permission/action。统一为 action|resource。
    private func permissionKind(_ request: PermissionRequest) -> String {
        request.tool ?? ""
    }

    private func matchesSavedPermission(_ request: PermissionRequest) -> Bool {
        let kind = permissionKind(request)
        guard !kind.isEmpty else { return false }
        let patterns = request.patterns ?? []
        if patterns.isEmpty {
            return savedPermissionRules.contains("\(kind)|")
        }
        return patterns.allSatisfy { pattern in
            savedPermissionRules.contains("\(kind)|\(pattern)")
        }
    }

    private func savePermissionRule(from request: PermissionRequest) {
        let kind = permissionKind(request)
        guard !kind.isEmpty else { return }
        let patterns = request.patterns ?? []
        let newRules = patterns.isEmpty
            ? ["\(kind)|"]
            : patterns.map { "\(kind)|\($0)" }
        var rules = savedPermissionRules
        for rule in newRules where !rules.contains(rule) {
            rules.append(rule)
        }
        savedPermissionRules = rules
        AppSettings.savedPermissionRules = rules
    }

    /// Per-session fallback snapshot refresh. The SSE stream remains the
    /// primary source of truth; this only keeps the visible transcript honest
    /// while its session still has an active run.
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
                let stalled = Date().timeIntervalSince(self.lastStreamActivity) > 45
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
              last.info.time?.completed != nil else { return }
        finishRun(sessionID)
        sessionStatuses[sessionID] = "idle"
        flushDeltas()
        if !abortingSessionIDs.contains(sessionID) {
            flushQueue(for: sessionID)
        }
        Task { await loadUsage() }
    }

    private func stopPolling(for sessionID: String) {
        pollTasksBySession[sessionID]?.cancel()
        pollTasksBySession.removeValue(forKey: sessionID)
    }

    private func finishRun(_ sessionID: String) {
        activeSessionIDs.remove(sessionID)
        abortingSessionIDs.remove(sessionID)
        abortGenerationBySession[sessionID, default: 0] &+= 1
        retryInfoBySession.removeValue(forKey: sessionID)
        autoRetryTasksBySession.removeValue(forKey: sessionID)?.cancel()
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
            guard let last = self.messages.last, last.info.role == "assistant",
                  last.info.tokens == nil || last.info.time?.completed == nil else { return }
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard sessionID == self.selectedSessionID, !self.isSending else { return }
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
        var error = InlineError(
            sessionID: sessionID,
            message: message,
            kind: kind ?? FailureKind.classify(message)
        )
        if sessionID == selectedSessionID {
            error.tailMessageID = messages.last?.id
        }
        inlineErrorsBySession[sessionID] = error
    }

    /// Network-class send failures get exactly one automatic retry after a
    /// short backoff — transient connection resets recover on their own, and
    /// the ActivityBar shows progress via retryInfo. Anything else, a second
    /// failure, or a missing snapshot surfaces the inline error as before.
    private func maybeAutoRetry(_ sessionID: String, kind: FailureKind, message: String) {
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
        autoRetryTasksBySession.removeValue(forKey: sessionID)?.cancel()
        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.autoRetryTasksBySession.removeValue(forKey: sessionID)
            self.retryInfoBySession.removeValue(forKey: sessionID)
            // Stop may have landed while the timer was waking up.
            guard !self.abortingSessionIDs.contains(sessionID),
                  self.abortGenerationBySession[sessionID] == abortGeneration else { return }
            guard let prompt = self.lastSentPromptBySession[sessionID],
                  self.performSend(prompt, sessionID: sessionID, isAutoRetry: true) else {
                if !self.abortingSessionIDs.contains(sessionID),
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
        case "session.created", "session.updated":
            guard let info = event.object("info"), let session: Session = decode(.object(info)) else { return }
            var incoming = session
            if let promptTitle = clientAutoTitlesBySession[session.id],
               !manuallyRenamedSessionIDs.contains(session.id) {
                incoming.title = promptTitle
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
            sessionStatuses[sessionID] = "idle"
            activeSessionIDs.remove(sessionID)
            retryInfoBySession.removeValue(forKey: sessionID)
            stopPolling(for: sessionID)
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
            let status = event.object("status")
            let statusType = status?["type"]?.stringValue ?? event.property("status")
            let wasGenerating = activeSessionIDs.contains(sessionID)
                || (sessionStatuses[sessionID].map { $0 != "idle" } ?? false)
            sessionStatuses[sessionID] = statusType
            if statusType == "idle" {
                activeSessionIDs.remove(sessionID)
                retryInfoBySession.removeValue(forKey: sessionID)
                stopPolling(for: sessionID)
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
            } else if statusType == "busy" {
                activeSessionIDs.insert(sessionID)
                retryInfoBySession.removeValue(forKey: sessionID)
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
            pendingDeltas.removeValue(forKey: part.id)
            pendingDeltaAttempts.removeValue(forKey: part.id)
            lastStreamActivity = Date()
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
        case "permission.asked", "permission.v2.asked":
            guard let properties = event.properties,
                  let request: PermissionRequest = decode(properties) else { return }
            // A saved rule ("permission|pattern") approves the request without
            // surfacing the banner; otherwise the user decides.
            if matchesSavedPermission(request) {
                reply(to: request, reply: "once")
                return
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
            }
        case "question.asked", "question.v2.asked":
            guard let properties = event.properties,
                  let request: UserQuestionRequest = decode(properties) else { return }
            if let dismissedAt = dismissedQuestionIDs[request.id],
               Date().timeIntervalSince(dismissedAt) < Self.questionTombstoneTTL { return }
            dismissedQuestionIDs.removeValue(forKey: request.id)
            if !pendingQuestions.contains(where: { $0.id == request.id }) {
                pendingQuestions.append(request)
            }
        case "question.replied", "question.v2.replied",
             "question.rejected", "question.v2.rejected":
            if let id = event.property("requestID") {
                pendingQuestions.removeAll { $0.id == id }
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
                errorText = [name, message].compactMap { $0 }.joined(separator: ": ")
                if let message, message.lowercased().contains("product agreement") || message.contains("auth consent") {
                    consentGate = true
                }
            } else if let message = event.property("error") {
                errorText = message
                if message.lowercased().contains("product agreement") || message.contains("auth consent") {
                    consentGate = true
                }
            }
            if consentGate {
                needsConsent = true
                Task { await loadAgreement() }
            } else if !errorText.isEmpty {
                // Session-scoped errors show inline in the conversation; server
                // level ones stay in the global banner. Both get a failure
                // category so the UI can suggest the next step.
                let kind = FailureKind.classify(errorText)
                if let sessionID = event.property("sessionID") {
                    finishRun(sessionID)
                    if kind == .aborted {
                        inlineErrorsBySession.removeValue(forKey: sessionID)
                        return
                    }
                    maybeAutoRetry(sessionID, kind: kind, message: errorText)
                } else {
                    if kind != .aborted {
                        errorMessage = kind.label + ": " + errorText
                    }
                }
            }
        case "todo.updated":
            guard event.property("sessionID") == selectedSessionID,
                  let properties = event.properties,
                  let todosValue = properties.objectValue?["todos"] else { return }
            todos = decode(.array(todosValue.arrayValue ?? [])) ?? todos
        case "session.diff":
            guard event.property("sessionID") == selectedSessionID,
                  let properties = event.properties,
                  let diffValue = properties.objectValue?["diff"] else { return }
            diffs = decode(.array(diffValue.arrayValue ?? [])) ?? diffs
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
        if AppSettings.playSoundOnComplete {
            NSSound(named: "Glass")?.play()
        }
        guard AppSettings.notifyOnComplete, !appIsActive else { return }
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

    private func schedulePermissionNotification() {
        guard AppSettings.notifyOnComplete else { return }
        guard let request = pendingPermissions.last,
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
            guard pendingPermissions.contains(where: { $0.id == request.id }),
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
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[index] = session
        } else {
            sessions.insert(session, at: 0)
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
            streamTick += 1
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
        streamTick += 1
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
        guard sessionID == selectedSessionID else { return }
        lastStreamActivity = Date()
        pendingDeltas[partID, default: ""] += delta
        if let buffered = pendingDeltas[partID], buffered.utf8.count > Self.maxPendingDeltaBytesPerPart {
            pendingDeltas[partID] = String(buffered.suffix(Self.maxPendingDeltaBytesPerPart))
        }
        // A fresh delta means the part may have just been created; retry from
        // a clean slate instead of inheriting the previous budget. Once the
        // deltas stop, the cap below still retires a part that never appears.
        pendingDeltaAttempts[partID] = 0
        let buffered = pendingDeltas[partID]?.count ?? 0
        if Date().timeIntervalSince(lastDeltaFlush) >= 0.03 || buffered > 8_192 {
            flushDeltas()
        }
        scheduleDeltaFlush()
    }

    /// The 30ms batching timer was meant to drain the tail of a stream; it
    /// was scheduled nowhere, so a final short delta stayed buffered until
    /// the next event arrived. One coalesced timer per active burst.
    private func scheduleDeltaFlush() {
        guard !pendingDeltas.isEmpty, deltaFlushTask == nil else { return }
        deltaFlushGeneration &+= 1
        let generation = deltaFlushGeneration
        deltaFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000)
            guard let self,
                  !Task.isCancelled,
                  self.deltaFlushGeneration == generation else { return }
            if !self.pendingDeltas.isEmpty { self.flushDeltas() }
            // 只有当前注册的任务可以清理/续约；被 disconnect 取消或替换的
            // 旧任务醒来执行时不会清掉新任务的引用。
            guard self.deltaFlushGeneration == generation else { return }
            self.deltaFlushTask = nil
            if !self.pendingDeltas.isEmpty { self.scheduleDeltaFlush() }
        }
    }

    /// How many trailing messages the delta flush looks at before falling back
    /// to indexing the whole transcript. A stream appends to the newest
    /// assistant message, so the first message is nearly always a hit.
    private static let deltaTailWindow = 4

    private func flushDeltas() {
        guard !pendingDeltas.isEmpty else { return }
        // Resolve against the tail first, then index the rest only if a delta
        // really belongs to an older message. The previous version indexed
        // every part of the transcript on every flush — a 500-message session
        // paid a full walk up to 33 times a second to find one streaming part.
        var partLocations: [String: (message: Int, part: Int)] = [:]
        var missing = pendingDeltas
        let tailStart = max(0, messages.count - Self.deltaTailWindow)
        for messageIndex in stride(from: messages.count - 1, through: tailStart, by: -1)
        where !missing.isEmpty {
            for (partIndex, part) in messages[messageIndex].parts.enumerated()
            where missing[part.id] != nil {
                partLocations[part.id] = (messageIndex, partIndex)
                missing.removeValue(forKey: part.id)
            }
        }
        if !missing.isEmpty {
            for (messageIndex, message) in messages[0..<tailStart].enumerated() {
                for (partIndex, part) in message.parts.enumerated()
                where missing[part.id] != nil {
                    partLocations[part.id] = (messageIndex, partIndex)
                    missing.removeValue(forKey: part.id)
                }
            }
        }
        var mutated = false
        var unresolved: [String: String] = [:]
        for (partID, delta) in pendingDeltas {
            if let location = partLocations[partID] {
                messages[location.message].parts[location.part].text =
                    (messages[location.message].parts[location.part].text ?? "") + delta
                pendingDeltaAttempts.removeValue(forKey: partID)
                mutated = true
            } else {
                // The part hasn't been created yet; keep its deltas buffered
                // for a few flush cycles. A delta whose part never appears
                // (e.g. from a session we stopped following) used to be
                // requeued forever, keeping the 30ms timer awake.
                let attempts = (pendingDeltaAttempts[partID] ?? 0) + 1
                if attempts >= Self.maxPendingDeltaAttempts {
                    pendingDeltaAttempts.removeValue(forKey: partID)
                } else {
                    pendingDeltaAttempts[partID] = attempts
                    unresolved[partID] = (unresolved[partID] ?? "") + delta
                }
            }
        }
        pendingDeltas = unresolved
        lastDeltaFlush = Date()
        if mutated {
            lastStreamActivity = Date()
            streamTick += 1
        }
    }

    /// Re-sends the last prompt of the selected session (inline error Retry).
    func retryLastPrompt() {
        guard let id = selectedSessionID, let prompt = lastSentPromptBySession[id] else { return }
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
        let prompt = lastSentPromptBySession[id] ?? PromptSnapshot(
            text: user.parts
                .filter { $0.type == "text" }
                .compactMap(\.text)
                .joined(separator: "\n"),
            model: selectedModel,
            variant: selectedVariant,
            attachments: user.parts.compactMap { part in
                guard part.type == "file", let url = part.url else { return nil }
                return PendingAttachment(
                    mime: part.mime ?? "application/octet-stream",
                    filename: part.filename,
                    url: url,
                    thumbnail: nil
                )
            }
        )
        await revert(to: user)
        guard selectedSessionID == id else { return }
        inlineErrorsBySession.removeValue(forKey: id)
        if !performSend(prompt, sessionID: id) {
            enqueue(QueuedPrompt(prompt: prompt), for: id)
        }
    }
}
