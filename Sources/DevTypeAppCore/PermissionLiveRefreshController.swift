import Foundation

/// Shared visibility-gated live refresh timer for permission windows (Onboarding and Recovery).
///
/// TCC grants and revocations can land without `applicationDidBecomeActive` firing (for example,
/// toggled in System Settings while DevType sits visibly behind it, or via `tccutil`). Polling on
/// `RunLoop.main` in `.common` mode keeps visible permission windows fresh while skipping hidden
/// windows and deduplicating unchanged render signatures so transient hints are never clobbered.
final class PermissionLiveRefreshController {
    /// Cadence shared by Onboarding and Recovery while visible.
    static let defaultInterval: TimeInterval = 1.5

    private let interval: TimeInterval
    private let isVisible: () -> Bool
    private let signatureProvider: () -> String
    private let onSignatureChanged: () -> Void

    private var timer: Timer?
    private var lastSignature: String?

    var isRunning: Bool {
        timer != nil
    }

    init(
        interval: TimeInterval = defaultInterval,
        isVisible: @escaping () -> Bool,
        signatureProvider: @escaping () -> String,
        onSignatureChanged: @escaping () -> Void
    ) {
        self.interval = interval
        self.isVisible = isVisible
        self.signatureProvider = signatureProvider
        self.onSignatureChanged = onSignatureChanged
    }

    deinit {
        stop()
    }

    func start() {
        stop()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            _ = self?.tick()
        }
        // Keep ticking during menu tracking and drag sessions while the permission window is open.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Records the latest rendered signature after an out-of-band render so the next timer tick
    /// only fires when observable state has actually changed.
    func recordSignature(_ signature: String) {
        lastSignature = signature
    }

    @discardableResult
    func tick(requireVisible: Bool = true) -> Bool {
        if requireVisible && !isVisible() {
            return false
        }
        let signature = signatureProvider()
        guard signature != lastSignature else {
            return false
        }
        lastSignature = signature
        onSignatureChanged()
        return true
    }

    @discardableResult
    func tickForTesting() -> Bool {
        tick(requireVisible: true)
    }
}
