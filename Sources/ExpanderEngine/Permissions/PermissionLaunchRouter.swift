import Foundation

/// Persisted onboarding posture used by `PermissionLaunchRouter` to decide whether a missing
/// capability on launch should be surfaced modally or left to inline banners in Home.
public enum OnboardingPosture: String, Codable, Equatable, Sendable {
    /// First-run state: onboarding has neither been completed nor deferred.
    case notStarted
    /// User explicitly deferred setup into Limited Mode and has not completed onboarding.
    case deferred
    /// User completed onboarding with Accessibility granted while Input Monitoring was absent.
    case completedAccessibilityOnly
    /// User completed onboarding with both Accessibility and Input Monitoring granted.
    case completedFull

    public var isCompleted: Bool {
        self == .completedAccessibilityOnly || self == .completedFull
    }

    public var isDeferred: Bool {
        self == .deferred
    }
}

/// Launch-time permission presentation decision returned by `PermissionLaunchRouter`.
public enum PermissionLaunchDecision: Equatable, Sendable {
    /// No modal permission window should open; any remaining gaps surface inline in Home.
    case none
    /// Present the first-run onboarding wizard.
    case openOnboarding
    /// Present Permission Recovery because a required grant is missing after completed onboarding.
    case openRecovery
    /// Binary identity changed while required grants remained valid; refresh stored identity quietly.
    case reconcileIdentity
}

/// Pure policy engine for launch-time permission routing.
///
/// Kept free of AppKit so every combination of persisted onboarding posture, capability snapshot,
/// identity change, version change, and per-launch dismissal can be unit-tested headlessly.
public enum PermissionLaunchRouter {
    public static func decide(
        snapshot: PermissionSnapshot,
        posture: OnboardingPosture,
        identityChanged: Bool,
        versionChanged: Bool,
        onboardingDismissedThisLaunch: Bool
    ) -> PermissionLaunchDecision {
        switch posture {
        case .notStarted:
            return onboardingDismissedThisLaunch ? .none : .openOnboarding

        case .deferred:
            return .none

        case .completedAccessibilityOnly, .completedFull:
            let hasRequiredGrants = posture == .completedAccessibilityOnly
                ? snapshot.canUseAX
                : !snapshot.blocksDefaultEventTap
            if versionChanged && !hasRequiredGrants {
                return .openRecovery
            }
            if identityChanged {
                return hasRequiredGrants ? .reconcileIdentity : .openRecovery
            }
            return hasRequiredGrants ? .none : .openRecovery
        }
    }
}
