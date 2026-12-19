import Foundation
import Combine

/// Owns the diff / VCS review state that used to live on `SessionStore`:
/// the selected session's file diffs, the project working-tree status, and the
/// loading flag, plus the fetches that populate them.
///
/// `SessionStore` keeps thin computed passthroughs (`diffs`, `vcsStatus`,
/// `vcsDiffs`, `isLoadingDiff`) and forwards this store's `objectWillChange`,
/// so existing views that observe `SessionStore` keep updating. The back
/// reference is `weak` to avoid a retain cycle.
@MainActor
final class DiffStore: ObservableObject {
    @Published var diffs: [FileDiff] = []
    @Published var vcsStatus: [VcsStatus] = []
    @Published var vcsDiffs: [VcsDiff] = []
    @Published var isLoadingDiff = false

    weak var store: SessionStore?
    /// Invalidates the `defer` of an in-flight `loadDiff` when the connection
    /// is torn down or a newer load starts, so the spinner cannot stick on.
    private var loadToken = 0
    /// Separate token for the VCS working-tree pair. A manual refresh can
    /// overlap the refresh triggered by applying a patch; the older response
    /// must not replace the newer working-tree state.
    private var vcsLoadToken = 0
    var loadDiffOverrideForTesting: (@MainActor () async throws -> [FileDiff])?
    var loadVCSOverrideForTesting: (@MainActor () async throws -> ([VcsStatus], [VcsDiff]))?

    /// Clears every VCS/diff field. Used when the server process changes so the
    /// previous project's working tree is not painted in the new connection.
    func clearAll() {
        loadToken &+= 1
        vcsLoadToken &+= 1
        diffs = []
        vcsStatus = []
        vcsDiffs = []
        isLoadingDiff = false
    }

    func loadDiff() async {
        guard let store, let api = store.api, let id = store.selectedSessionID else { return }
        guard !store.isDeleted(id) else { return }
        let generation = store.connectionGeneration
        loadToken &+= 1
        let token = loadToken
        isLoadingDiff = true
        defer {
            if token == loadToken { isLoadingDiff = false }
        }
        do {
            let fetched: [FileDiff]
            if let override = loadDiffOverrideForTesting {
                fetched = try await override()
            } else {
                fetched = try await api.get("session/\(id)/diff")
            }
            guard token == loadToken,
                  generation == store.connectionGeneration, api === store.api,
                  id == store.selectedSessionID, !store.isDeleted(id) else { return }
            // Single source of truth: records the badge count and, for the
            // selected session, materializes the full list.
            store.applyDiffSnapshot(fetched, for: id)
        } catch {
            guard token == loadToken,
                  generation == store.connectionGeneration, api === store.api,
                  id == store.selectedSessionID, !store.isDeleted(id) else { return }
            store.errorMessage = UserFacingError.message(error)
        }
    }

    func loadVCS() async {
        guard let store, let api = store.api else { return }
        let generation = store.connectionGeneration
        let directory = store.currentDirectory
        vcsLoadToken &+= 1
        let token = vcsLoadToken
        do {
            let status: [VcsStatus]
            let diffs: [VcsDiff]
            if let override = loadVCSOverrideForTesting {
                (status, diffs) = try await override()
            } else {
                status = try await api.get("vcs/status", query: vcsQuery())
                diffs = try await api.get("vcs/diff", query: vcsQuery(mode: "git"))
            }
            // A project/session switch while the request was in flight must
            // not show the previous project's working tree in this one.
            guard token == vcsLoadToken,
                  generation == store.connectionGeneration,
                  api === store.api,
                  directory == store.currentDirectory else { return }
            vcsStatus = status
            vcsDiffs = diffs
        } catch {
            guard token == vcsLoadToken,
                  generation == store.connectionGeneration,
                  api === store.api,
                  directory == store.currentDirectory else { return }
            store.errorMessage = UserFacingError.message(error)
        }
    }

    func applyVCSPatch(_ patch: String) async -> Bool {
        guard let store, let api = store.api else { return false }
        let generation = store.connectionGeneration
        let directory = store.currentDirectory
        do {
            let response: VcsApplyResponse = try await api.post(
                "vcs/apply",
                query: vcsQuery(),
                body: try VcsApplyRequest(patch: patch).jsonData()
            )
            guard generation == store.connectionGeneration,
                  api === store.api,
                  directory == store.currentDirectory else { return false }
            guard response.applied else {
                // A rejected patch used to return false with no message, so
                // the Apply button looked like it did nothing. Say why.
                store.errorMessage = NSLocalizedString(
                    "The server did not apply this patch. Check for conflicting local changes and try again.",
                    comment: "VCS apply rejected"
                )
                return false
            }
            await loadVCS()
            await loadDiff()
            return true
        } catch {
            guard generation == store.connectionGeneration,
                  api === store.api,
                  directory == store.currentDirectory else { return false }
            store.errorMessage = UserFacingError.message(error)
            return false
        }
    }

    func vcsQuery(mode: String? = nil) -> [String: String] {
        var query = APIClient.locationQuery(directory: store?.currentDirectory, workspace: nil)
        if let mode { query["mode"] = mode }
        return query
    }
}
