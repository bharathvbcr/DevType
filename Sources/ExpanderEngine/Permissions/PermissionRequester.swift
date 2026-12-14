import ApplicationServices
import Cocoa
import CoreGraphics
import Foundation

/// Per-kind CG/AX request. Never auto-opens Settings. Uses temp `.regular` for LSUIElement prompts.
public final class PermissionRequester {
    public static let shared = PermissionRequester()

    /// Request never auto-opens Settings — Open is always a separate explicit user action.
    public static let autoOpensSettingsAfterRequest = false

    /// How long to keep `.regular` after Request so TCC sheets are not killed by an immediate `.accessory` restore.
    public static let activationPolicySettleInterval: TimeInterval = 1.5

    public struct RequestResult: Equatable {
        public let kind: PermissionKind
        public let apiReturnedTrue: Bool
        public let preflightGranted: Bool
        public let usedListenOnlyProbe: Bool

        public init(
            kind: PermissionKind,
            apiReturnedTrue: Bool,
            preflightGranted: Bool,
            usedListenOnlyProbe: Bool = false
        ) {
            self.kind = kind
            self.apiReturnedTrue = apiReturnedTrue
            self.preflightGranted = preflightGranted
            self.usedListenOnlyProbe = usedListenOnlyProbe
        }
    }

    private let probe = PermissionProbe()
    private let activationCoordinator: AppActivationPolicyCoordinator
    private let notificationCenter: NotificationCenter
    private let promptSettleInterval: TimeInterval
    private var restoreWorkItem: DispatchWorkItem?
    private var resignObserver: NSObjectProtocol?
    private let microphoneRequest: @Sendable () async -> Bool
    private let microphonePreflight: @Sendable () -> Bool
    private let speechRequest: @Sendable () async -> SpeechAuthorization.Status
    private let speechStatus: @Sendable () -> SpeechAuthorization.Status

    public convenience init() {
        self.init(
            activationCoordinator: .shared,
            notificationCenter: .default,
            promptSettleInterval: Self.activationPolicySettleInterval
        )
    }

    public convenience init(
        activationCoordinator: AppActivationPolicyCoordinator,
        notificationCenter: NotificationCenter = .default,
        promptSettleInterval: TimeInterval = PermissionRequester.activationPolicySettleInterval
    ) {
        self.init(
            microphoneRequest: { await DurableVoiceCapture.requestMicrophonePermission() },
            microphonePreflight: { DurableVoiceCapture.checkMicrophonePermission() },
            speechRequest: { await SpeechAuthorization.request() },
            speechStatus: { SpeechAuthorization.status() },
            activationCoordinator: activationCoordinator,
            notificationCenter: notificationCenter,
            promptSettleInterval: promptSettleInterval
        )
    }

    init(
        microphoneRequest: @escaping @Sendable () async -> Bool,
        microphonePreflight: @escaping @Sendable () -> Bool,
        speechRequest: @escaping @Sendable () async -> SpeechAuthorization.Status,
        speechStatus: @escaping @Sendable () -> SpeechAuthorization.Status,
        activationCoordinator: AppActivationPolicyCoordinator = .shared,
        notificationCenter: NotificationCenter = .default,
        promptSettleInterval: TimeInterval = PermissionRequester.activationPolicySettleInterval
    ) {
        self.microphoneRequest = microphoneRequest
        self.microphonePreflight = microphonePreflight
        self.speechRequest = speechRequest
        self.speechStatus = speechStatus
        self.activationCoordinator = activationCoordinator
        self.notificationCenter = notificationCenter
        self.promptSettleInterval = promptSettleInterval
    }

    /// Hold `.regular` for the Setup window lifetime (SnipKey-style Dock prompts without accessory-only Request dance).
    public func beginSetupActivation() {
        activationCoordinator.acquireHold(.setup, reason: "Setup")
        guard let app = NSApp else {
            // No NSApplication yet (tests, very early launch) — nothing to activate. Fail closed
            // rather than trap; Setup presentation itself will re-run this once the app exists.
            DevTypeLog.permission.notice("[Permission] beginSetupActivation without NSApplication — skipped")
            return
        }
        app.activate(ignoringOtherApps: true)
    }

    /// Release the Setup `.regular` hold when Setup closes / Finish / skip / dismiss.
    /// Restores `.accessory` only when no other titled windows or prompt holds remain active.
    public func endSetupActivation() {
        guard activationCoordinator.hasHold(.setup) else { return }
        activationCoordinator.releaseHold(.setup, reason: "Setup")
    }

    /// Temporarily hold `.regular`, activate, run `body`, then release the prompt hold after settle
    /// or when the app resigns active (whichever first) — not immediately in `defer`.
    /// While Setup or any titled window remains open, the coordinator keeps `.regular`.
    public func withPromptActivation<T>(_ body: () -> T) -> T {
        if activationCoordinator === AppActivationPolicyCoordinator.shared, NSApp == nil {
            // No NSApplication yet (tests, very early launch): skip the activation dance entirely and
            // just run the body — the prompt still happens, only the Dock/focus choreography is lost.
            DevTypeLog.permission.notice("[Permission] withPromptActivation without NSApplication — running body without activation")
            return body()
        }
        cancelPendingPromptHoldRelease()
        activationCoordinator.acquireHold(.prompt, reason: "TCC prompt")
        NSApp?.activate(ignoringOtherApps: true)
        let result = body()
        schedulePromptHoldRelease()
        return result
    }

    private func schedulePromptHoldRelease() {
        let release: () -> Void = { [weak self] in
            guard let self else { return }
            self.cancelPendingPromptHoldRelease()
            self.activationCoordinator.releaseHold(.prompt, reason: "TCC prompt settle/resign")
        }

        let work = DispatchWorkItem(block: release)
        restoreWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + promptSettleInterval,
            execute: work
        )

        resignObserver = notificationCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            release()
        }
    }

    private func cancelPendingPromptHoldRelease() {
        restoreWorkItem?.cancel()
        restoreWorkItem = nil
        if let resignObserver {
            notificationCenter.removeObserver(resignObserver)
            self.resignObserver = nil
        }
    }

    @discardableResult
    public func requestAccessibility() -> RequestResult {
        precondition(!Self.autoOpensSettingsAfterRequest)
        DevTypeLog.permission.info(
            "[Permission] request begin kind=\(DevTypeLog.kindName(.accessibility), privacy: .public)"
        )
        let before = probe.canUseAX()
        DevTypeLog.permission.info(
            "[Permission] check before request kind=Accessibility result=\(DevTypeLog.grantLabel(before), privacy: .public)"
        )
        return withPromptActivation {
            let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let options = [promptKey: true] as CFDictionary
            let trusted = AXIsProcessTrustedWithOptions(options)
            let granted = probe.canUseAX()
            let result = RequestResult(
                kind: .accessibility,
                apiReturnedTrue: trusted,
                preflightGranted: granted
            )
            DevTypeLog.permission.info(
                "[Permission] request result \(DevTypeLog.requestResultSummary(result), privacy: .public) api=AXIsProcessTrustedWithOptions(prompt)"
            )
            if !granted {
                DevTypeLog.permission.notice(
                    "[Permission] Accessibility still denied after prompt — enable in Settings or relaunch if toggle was just flipped"
                )
            }
            return result
        }
    }

    /// CGRequestListenEventAccess + short listenOnly probe when still denied (registration assist only).
    @discardableResult
    public func requestInputMonitoring() -> RequestResult {
        precondition(!Self.autoOpensSettingsAfterRequest)
        DevTypeLog.permission.info(
            "[Permission] request begin kind=\(DevTypeLog.kindName(.inputMonitoring), privacy: .public)"
        )
        let before = probe.canListenTap()
        DevTypeLog.permission.info(
            "[Permission] check before request kind=InputMonitoring result=\(DevTypeLog.grantLabel(before), privacy: .public)"
        )
        return withPromptActivation {
            var apiTrue = CGRequestListenEventAccess()
            var usedProbe = false
            var probeCreated = false
            DevTypeLog.permission.info(
                "[Permission] CGRequestListenEventAccess -> \(apiTrue, privacy: .public)"
            )

            if !probe.canListenTap() {
                usedProbe = true
                probeCreated = attemptListenOnlyRegistrationProbe()
                DevTypeLog.permission.info(
                    "[Permission] listenOnly registration probe created=\(probeCreated, privacy: .public)"
                )
                if !probeCreated {
                    DevTypeLog.permission.error(
                        "[Permission] listenOnly CGEvent tap create failed — TCC may not list this process under Input Monitoring"
                    )
                }
                if !probe.canListenTap() {
                    apiTrue = CGRequestListenEventAccess() || apiTrue
                    DevTypeLog.permission.info(
                        "[Permission] CGRequestListenEventAccess (retry) -> \(apiTrue, privacy: .public)"
                    )
                }
            }

            let granted = probe.canListenTap()
            let result = RequestResult(
                kind: .inputMonitoring,
                apiReturnedTrue: apiTrue,
                preflightGranted: granted,
                usedListenOnlyProbe: usedProbe
            )
            DevTypeLog.permission.info(
                "[Permission] request result \(DevTypeLog.requestResultSummary(result), privacy: .public)"
            )
            if !granted {
                DevTypeLog.permission.notice(
                    "[Permission] Input Monitoring still denied — click Request then enable DevType under Privacy → Input Monitoring"
                )
                if usedProbe && !probeCreated {
                    DevTypeLog.permission.notice(
                        "[Permission] \(PermissionCopy.staleTCCRecordGuidance, privacy: .public)"
                    )
                }
            }
            return result
        }
    }

    @discardableResult
    public func requestPostEvent() -> RequestResult {
        precondition(!Self.autoOpensSettingsAfterRequest)
        DevTypeLog.permission.info(
            "[Permission] request begin kind=\(DevTypeLog.kindName(.postEvent), privacy: .public)"
        )
        let before = probe.canPostEvents()
        DevTypeLog.permission.info(
            "[Permission] check before request kind=PostEvents result=\(DevTypeLog.grantLabel(before), privacy: .public)"
        )
        return withPromptActivation {
            let apiTrue = CGRequestPostEventAccess()
            let granted = probe.canPostEvents()
            let result = RequestResult(
                kind: .postEvent,
                apiReturnedTrue: apiTrue,
                preflightGranted: granted
            )
            DevTypeLog.permission.info(
                "[Permission] request result \(DevTypeLog.requestResultSummary(result), privacy: .public) api=CGRequestPostEventAccess"
            )
            if !granted {
                DevTypeLog.permission.notice(
                    "[Permission] Post Events still denied — no dedicated Settings pane; re-Request or enable under Accessibility if listed"
                )
            }
            return result
        }
    }

    @discardableResult
    /// Generic request entry point for callers that operate on a `PermissionKind` value.
    /// Voice permissions are asynchronous system APIs; keeping this method async prevents a
    /// semaphore wait from freezing AppKit while the permission sheet itself needs the main run
    /// loop. The dedicated CG/AX request methods remain synchronous.
    public func request(kind: PermissionKind) async -> RequestResult {
        switch kind {
        case .accessibility:
            return requestAccessibility()
        case .inputMonitoring:
            return requestInputMonitoring()
        case .postEvent:
            return requestPostEvent()
        case .microphone:
            let apiGranted = await microphoneRequest()
            return RequestResult(
                kind: .microphone,
                apiReturnedTrue: apiGranted,
                preflightGranted: microphonePreflight()
            )
        case .speechRecognition:
            let initial = speechStatus()
            let resolved = initial == .notDetermined ? await speechRequest() : initial
            return RequestResult(
                kind: .speechRecognition,
                apiReturnedTrue: resolved == .authorized,
                preflightGranted: speechStatus() == .authorized
            )
        }
    }

    /// Short-lived `.listenOnly` tap so TCC can list this process under ListenEvent.
    /// Not the production `.defaultTap` / `.cghidEventTap` engine path.
    @discardableResult
    public func attemptListenOnlyRegistrationProbe() -> Bool {
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
        let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, _, event, _ in
                Unmanaged.passUnretained(event)
            },
            userInfo: nil
        )
        guard let port else {
            return false
        }
        CGEvent.tapEnable(tap: port, enable: false)
        CFMachPortInvalidate(port)
        return true
    }
}
