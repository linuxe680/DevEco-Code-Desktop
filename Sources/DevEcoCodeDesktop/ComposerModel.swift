import Combine
import Foundation

/// Owns the composer text separately from `SessionStore`.
///
/// SwiftUI's `ObservableObject` granularity is per object, not per property:
/// while the draft lived in the store, every keystroke invalidated every view
/// observing the store. Keeping it here means typing only re-renders the
/// composer input, the palette and the send button. `SessionStore.draft`
/// forwards to this object so existing call sites and tests keep working.
final class ComposerModel: ObservableObject {
    @Published var draft = "" {
        didSet {
            guard oldValue != draft else { return }
            onChange?(draft)
        }
    }

    /// Called after a user-visible text change so the store can persist the
    /// per-session draft. The store owns the closure; the model stays free of
    /// networking and persistence.
    var onChange: ((String) -> Void)?
}
