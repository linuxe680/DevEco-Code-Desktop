import Foundation

/// Diff / VCS concerns split out of `SessionStore` to keep that file navigable.
///
/// These are methods only — the `@Published` state they touch (`diffs`,
/// `vcsStatus`, `vcsDiffs`, `isLoadingDiff`) still lives on `SessionStore`, so
/// SwiftUI observation is unchanged. The handful of members they read
/// (`api`, `connectionGeneration`, `isDeleted`) are `internal` for that reason.
extension SessionStore {
    func vcsQuery(mode: String? = nil) -> [String: String] {
        var query = APIClient.locationQuery(directory: currentDirectory, workspace: nil)
        if let mode { query["mode"] = mode }
        return query
    }

    func loadDiff() async {
        guard let api, let id = selectedSessionID else { return }
        guard !isDeleted(id) else { return }
        let generation = connectionGeneration
        isLoadingDiff = true
        defer {
            if id == selectedSessionID { isLoadingDiff = false }
        }
        do {
            let fetched: [FileDiff] = try await api.get("session/\(id)/diff")
            guard generation == connectionGeneration, api === self.api,
                  id == selectedSessionID, !isDeleted(id) else { return }
            applyDiffSnapshot(fetched, for: id)
        } catch {
            guard generation == connectionGeneration, api === self.api,
                  id == selectedSessionID, !isDeleted(id) else { return }
            errorMessage = UserFacingError.message(error)
        }
    }

    func loadVCS() async {
        guard let api else { return }
        let generation = connectionGeneration
        let directory = currentDirectory
        do {
            let status: [VcsStatus] = try await api.get("vcs/status", query: vcsQuery())
            let diffs: [VcsDiff] = try await api.get("vcs/diff", query: vcsQuery(mode: "git"))
            // A project/session switch while the request was in flight must
            // not show the previous project's working tree in this one.
            guard generation == connectionGeneration,
                  api === self.api,
                  directory == currentDirectory else { return }
            vcsStatus = status
            vcsDiffs = diffs
        } catch {
            guard generation == connectionGeneration,
                  api === self.api,
                  directory == currentDirectory else { return }
            errorMessage = UserFacingError.message(error)
        }
    }

    func applyVCSPatch(_ patch: String) async -> Bool {
        guard let api else { return false }
        let generation = connectionGeneration
        let directory = currentDirectory
        do {
            let response: VcsApplyResponse = try await api.post(
                "vcs/apply",
                query: vcsQuery(),
                body: try VcsApplyRequest(patch: patch).jsonData()
            )
            guard generation == connectionGeneration,
                  api === self.api,
                  directory == currentDirectory else { return false }
            guard response.applied else {
                // A rejected patch used to return false with no message, so
                // the Apply button looked like it did nothing. Say why.
                errorMessage = NSLocalizedString(
                    "The server did not apply this patch. Check for conflicting local changes and try again.",
                    comment: "VCS apply rejected"
                )
                return false
            }
            await loadVCS()
            await loadDiff()
            return true
        } catch {
            guard generation == connectionGeneration,
                  api === self.api,
                  directory == currentDirectory else { return false }
            errorMessage = UserFacingError.message(error)
            return false
        }
    }
}
