import Foundation

/// Allows at most one selection overlay (region selector / window picker) at a
/// time, including the async gap while ScreenCaptureKit loads shareable
/// content before the overlay is shown.
///
/// A capture request while one is already preparing or presented does not
/// start a second overlay: it cancels the current one (pressing the shortcut
/// again acts as "cancel"). Tokens make late callbacks from a cancelled
/// attempt harmless.
struct CaptureOverlayGate: Equatable {
    enum State: Equatable {
        case idle
        case preparing(UInt64)
        case presenting(UInt64)
    }

    private(set) var state: State = .idle
    private var lastToken: UInt64 = 0

    var isBusy: Bool { state != .idle }

    private var currentToken: UInt64? {
        switch state {
        case .idle: return nil
        case .preparing(let t), .presenting(let t): return t
        }
    }

    /// Returns a token when a new overlay may start. Returns nil when an
    /// overlay was already in progress; the gate is then reset to idle and
    /// the caller must cancel whatever overlay is on screen.
    mutating func requestStart() -> UInt64? {
        guard state == .idle else {
            state = .idle
            return nil
        }
        lastToken += 1
        state = .preparing(lastToken)
        return lastToken
    }

    /// Call right before showing the overlay. False means the attempt was
    /// cancelled while preparing — do not show anything.
    mutating func present(_ token: UInt64) -> Bool {
        guard state == .preparing(token) else { return false }
        state = .presenting(token)
        return true
    }

    /// Marks the attempt finished (completed, cancelled, or failed). Returns
    /// true only if `token` was still the current attempt.
    @discardableResult
    mutating func finish(_ token: UInt64) -> Bool {
        guard currentToken == token else { return false }
        state = .idle
        return true
    }

    mutating func cancel() {
        state = .idle
    }
}
