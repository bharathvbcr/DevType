import ExpanderEngine

/// Edge-trigger policy between polled/runtime status and persistent activity. Repeated probes are
/// intentionally quiet, and free-form refusal reasons never participate in event identity.
struct ActivityTransitionTracker {
    private struct PermissionState: Equatable {
        let snapshot: PermissionSnapshot
        let tapRunning: Bool
    }

    /// Text expansion stopping or coming back after setup was finished.
    enum ExpansionLoss: Equatable {
        /// The permissions macOS no longer grants.
        case lost([PermissionKind])
        case restored
    }

    private enum InjectFailureState: Equatable {
        case refused
        case failed
    }

    private var lastPermissionState: PermissionState?
    private var lastInjectFailureState: InjectFailureState?
    private var lastSecureInputActive: Bool?
    private var lastExpansionBlocked: Bool?
    private var hasReportedExpansionLoss = false

    mutating func signals(for status: PermissionCoordinator.Status) -> [ActivitySignal] {
        var signals: [ActivitySignal] = []
        let permissionState = PermissionState(
            snapshot: status.snapshot,
            tapRunning: status.tapRunning
        )
        if permissionState != lastPermissionState {
            // Healthy startup is expected state, not an event. An unhealthy first observation and
            // every later transition are useful because they explain why expansion changed.
            if lastPermissionState != nil
                || !status.snapshot.isFullyCapable
                || !status.tapRunning {
                signals.append(
                    .permissionState(snapshot: status.snapshot, tapRunning: status.tapRunning)
                )
            }
            lastPermissionState = permissionState
        }

        let failureState: InjectFailureState?
        switch status.lastInjectOutcome {
        case .refused:
            failureState = .refused
        case .failedSilent:
            failureState = .failed
        case .succeeded, .postedUnverified, .degradedAXOnly, .none:
            failureState = nil
        }
        if failureState != lastInjectFailureState {
            switch failureState {
            case .refused: signals.append(.injectionRefused)
            case .failed: signals.append(.injectionFailed)
            case .none: break
            }
            lastInjectFailureState = failureState
        }
        return signals
    }

    /// Reports a permission that was taken away while DevType was running, and its return.
    ///
    /// Launch has its own recovery routing, so the first observation says nothing. Neither does an
    /// unfinished setup, where a missing permission is expected, nor Post Events alone, which
    /// limits insertion without stopping expansion. A return is reported only once the event tap
    /// runs: macOS can still refuse it to this process, and a paused engine leaves it stopped.
    mutating func expansionLoss(
        for status: PermissionCoordinator.Status,
        isSetupComplete: Bool
    ) -> ExpansionLoss? {
        let snapshot = status.snapshot
        let wasBlocked = lastExpansionBlocked
        let isBlocked = snapshot.blocksDefaultEventTap
        lastExpansionBlocked = isBlocked

        if isBlocked {
            guard wasBlocked == false, isSetupComplete else { return nil }
            hasReportedExpansionLoss = true
            var missing: [PermissionKind] = []
            if !snapshot.canUseAX { missing.append(.accessibility) }
            if !snapshot.canListenTap { missing.append(.inputMonitoring) }
            return .lost(missing)
        }
        guard hasReportedExpansionLoss, status.tapRunning else { return nil }
        hasReportedExpansionLoss = false
        return .restored
    }

    mutating func signalForSecureInput(active: Bool) -> ActivitySignal? {
        defer { lastSecureInputActive = active }
        guard let previous = lastSecureInputActive else {
            return active ? .secureInputChanged(active: true) : nil
        }
        guard previous != active else { return nil }
        return .secureInputChanged(active: active)
    }
}
