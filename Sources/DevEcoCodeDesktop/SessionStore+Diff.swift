import Foundation

/// Diff / VCS concerns live in `DiffStore`; these passthroughs keep the
/// existing `store.loadDiff()` / `loadVCS()` / `applyVCSPatch()` call sites
/// unchanged.
extension SessionStore {
    func loadDiff() async {
        await diffStore.loadDiff()
    }

    func loadVCS() async {
        await diffStore.loadVCS()
    }

    func applyVCSPatch(_ patch: String) async -> Bool {
        await diffStore.applyVCSPatch(patch)
    }

    /// Kept for callers/tests that build the VCS query directly; delegates to
    /// `DiffStore`, which owns the project-directory context.
    func vcsQuery(mode: String? = nil) -> [String: String] {
        diffStore.vcsQuery(mode: mode)
    }
}
