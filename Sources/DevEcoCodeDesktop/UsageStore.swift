import Foundation
import Combine

/// Owns the project-wide usage summary (`GET /stats/usage`).
///
/// This is low-frequency state (refreshed on idle / settings open) that used to
/// live directly on `SessionStore`. Extracting it is the first slice of breaking
/// up that type: the network fetch, the "is this response still current" guard
/// and the stored value all move here, while `SessionStore` keeps a thin
/// `usage` passthrough and forwards this object's `objectWillChange` so existing
/// views that observe `SessionStore` keep updating.
@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var summary: UsageSummary?
    /// Keeps two overlapping usage fetches from publishing out of order.
    private var loadToken = 0
    var loadOverrideForTesting: (@MainActor () async throws -> UsageSummary)?

    /// Fetches usage and stores it only if `isCurrent` still holds when the
    /// request lands. The caller supplies the predicate so this store needs no
    /// reference back into `SessionStore`'s connection/API identity; a stale
    /// response from a replaced `APIClient` is dropped exactly as before.
    func load(api: APIClient, isCurrent: @escaping () -> Bool) async {
        loadToken &+= 1
        let token = loadToken
        do {
            let fetched: UsageSummary
            if let override = loadOverrideForTesting {
                fetched = try await override()
            } else {
                fetched = try await api.get("stats/usage")
            }
            guard token == loadToken, isCurrent() else { return }
            summary = fetched
        } catch {
            // Usage is optional decoration; ignore fetch failures quietly.
        }
    }

    /// Clears the summary when the connection is torn down so a new server
    /// process does not inherit the previous one's totals.
    func reset() {
        loadToken &+= 1
        summary = nil
    }
}
