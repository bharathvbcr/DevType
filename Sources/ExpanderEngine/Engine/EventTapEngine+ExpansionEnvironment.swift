import AppKit
import ApplicationServices
import Foundation

extension EventTapEngine {
    /// Every external system read `EventTapEngine`'s deferred expansion path makes: permissions,
    /// AX focus query, expand gate evaluation, Secure Input, pasteboard read, frontmost PID,
    /// shell-like check, focus retry policy, monotonic clock, and telemetry sink.
    ///
    /// Matches the shape of `TextInjectionPipeline.Environment` and `PasteboardBroker.Environment`.
    /// Production uses `.live`, which preserves the exact inline calls it replaced. Headless
    /// benchmarks and tests script the answers so the full trigger-to-delivery path runs without
    /// TCC prompts, live WindowServer focus, or user pasteboard side effects.
    struct ExpansionEnvironment {
        var permissionSnapshot: () -> PermissionSnapshot = { PermissionCoordinator.shared.cachedSnapshot }
        var queryFocusedElement: (_ attempt: Int) -> AXContextChecker.FocusQueryResult = { attempt in
            AXContextChecker.shared.queryFocusedElement(attempt: attempt)
        }

        var evaluateExpandGate: (
            _ canUseAX: Bool,
            _ canPostEvents: Bool,
            _ focus: AXContextChecker.FocusQueryResult
        ) -> AXContextChecker.ExpandGateDecision = { canUseAX, canPostEvents, focus in
            AXContextChecker.shared.evaluateExpandGate(
                canUseAX: canUseAX,
                canPostEvents: canPostEvents,
                focus: focus
            )
        }

        var secureInputActive: () -> Bool = { AXContextChecker.isSecureEventInputEnabledLive() }
        var clipboardString: () -> String? = { GuardedClipboardReader.readString() }
        var isSelectionCachingEnabled: () -> Bool = { SelectionMonitor.shared.isFeatureEnabled }
        var consumeCachedSelection: (_ focusedElement: AXUIElement?) -> String? = { focusedElement in
            SelectionMonitor.shared.consumeSelection(focusedElement: focusedElement)?.text
        }

        var frontmostPID: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        var isFrontmostShellLikeContext: (_ focus: FocusedElementSource) -> Bool = { focus in
            AXContextChecker.shared.isFrontmostShellLikeContext(focus: focus)
        }

        var expansionContextSnapshot: (
            _ frontmost: FrontmostContext,
            _ resolvedBrowserURL: String?
        ) -> ExpansionContextSnapshot = { frontmost, resolvedBrowserURL in
            ExpansionContextSnapshot(
                browserURL: resolvedBrowserURL ?? frontmost.browserURL,
                appName: frontmost.appName,
                appBundleID: frontmost.bundleID,
                windowTitle: frontmost.windowTitle,
                userFullName: NSFullUserName(),
                userShortName: NSUserName()
            )
        }

        var focusRetry: AXSettleRetry = .live
        var monotonicNow: () -> TimeInterval = InputClock.monotonicNow
        var telemetry: InjectTelemetryLog = .shared
        var recordInjectOutcome: (
            _ outcome: PermissionCoordinator.InjectOutcome,
            _ refuseContext: PermissionCoordinator.InjectRefuseProvenance?,
            _ path: String?
        ) -> Void = { outcome, refuseContext, path in
            PermissionCoordinator.shared.recordInjectOutcome(
                outcome,
                refuseContext: refuseContext,
                path: path
            )
        }

        static let live = ExpansionEnvironment()

        static func live(pasteboardBroker: PasteboardBroker) -> ExpansionEnvironment {
            var environment = ExpansionEnvironment()
            environment.clipboardString = { GuardedClipboardReader.readString(from: pasteboardBroker) }
            return environment
        }
    }
}
