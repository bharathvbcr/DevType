import AppKit
import ExpanderEngine

/// Shared `@MainActor` coordinator for moving a relocated `DevType.app` bundle into
/// `/Applications` or `~/Applications`, prompting for replacement when a copy already exists,
/// executing the file operation off the main thread via `AppBundleRelocator.relocateAsync`,
/// and relaunching from the installed location.
@MainActor
final class AppBundleRelocationCoordinator {
    enum State: Equatable {
        case relocating
        case relaunched(destinationURL: URL)
        case cancelled(message: String)
        case failed(message: String)
    }

    typealias RelocateExecutor = (
        AppBundleRelocator.Plan,
        Bool,
        @escaping (Result<URL, AppBundleRelocator.RelocationError>) -> Void
    ) -> Void

    typealias ReplaceConfirmationPresenter = (
        NSWindow?,
        NSAlert,
        @escaping (NSApplication.ModalResponse) -> Void
    ) -> Void

    private let bundleRelocator: AppBundleRelocator
    private let relocateExecutor: RelocateExecutor
    private let relaunchURLHandler: ((URL) -> Bool)?
    private let replaceConfirmationPresenter: ReplaceConfirmationPresenter?
    private let loc: LocalizationManager
    private let logContext: String

    private(set) var isRelocating = false

    init(
        bundleRelocator: AppBundleRelocator = AppBundleRelocator(),
        relocateExecutor: RelocateExecutor? = nil,
        relaunchURLHandler: ((URL) -> Bool)? = nil,
        replaceConfirmationPresenter: ReplaceConfirmationPresenter? = nil,
        loc: LocalizationManager = .shared,
        logContext: String = "bundle"
    ) {
        self.bundleRelocator = bundleRelocator
        self.relocateExecutor = relocateExecutor ?? { plan, replaceExisting, completion in
            bundleRelocator.relocateAsync(
                plan: plan,
                replaceExisting: replaceExisting,
                completion: completion
            )
        }
        self.relaunchURLHandler = relaunchURLHandler
        self.replaceConfirmationPresenter = replaceConfirmationPresenter
        self.loc = loc
        self.logContext = logContext
    }

    /// Plans relocation from `sourceURL`, confirms replacement if needed, performs the move/copy
    /// asynchronously off the main thread, and relaunches from the installed destination.
    func relocate(
        from sourceURL: URL,
        presentingWindow: NSWindow? = nil,
        onStateChange: @escaping (State) -> Void
    ) {
        guard !isRelocating else { return }

        switch bundleRelocator.plan(forSourceURL: sourceURL) {
        case .failure(let error):
            onStateChange(.failed(message: errorMessage(for: error)))
        case .success(let plan):
            if plan.destinationExists {
                presentReplaceDestinationAlert(
                    for: plan,
                    presentingWindow: presentingWindow,
                    onStateChange: onStateChange
                )
            } else {
                executeRelocation(
                    plan: plan,
                    replaceExisting: false,
                    onStateChange: onStateChange
                )
            }
        }
    }

    func errorMessage(for error: AppBundleRelocator.RelocationError) -> String {
        switch error {
        case .destinationRunning(let path):
            return loc.s("onboarding.welcome.relocateFailed.runningDestination", path)
        case .noWritableApplicationsDirectory:
            return loc.s("onboarding.welcome.relocateFailed.noWritableDestination")
        case .invalidSourceBundle(let path):
            return loc.s("onboarding.welcome.relocateFailed.generic", path)
        case .alreadyInstalledAtPreferredPath(let path):
            return loc.s("onboarding.welcome.relocateFailed.generic", path)
        case .destinationExistsRequiresConfirmation(let destinationURL):
            return loc.s("onboarding.welcome.relocateFailed.generic", destinationURL.path)
        case .fileOperationFailed(_, let reason):
            return loc.s("onboarding.welcome.relocateFailed.generic", reason)
        case .destinationVerificationFailed(let path):
            return loc.s("onboarding.welcome.relocateFailed.generic", path)
        case .developmentBundle(let path):
            return loc.s("onboarding.welcome.relocateFailed.generic", path)
        }
    }

    private func presentReplaceDestinationAlert(
        for plan: AppBundleRelocator.Plan,
        presentingWindow: NSWindow?,
        onStateChange: @escaping (State) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = loc.s("onboarding.welcome.replaceAlert.title")
        alert.informativeText = loc.s(
            "onboarding.welcome.replaceAlert.message",
            plan.destinationURL.path
        )
        alert.addButton(withTitle: loc.s("onboarding.welcome.replaceAlert.confirm"))
        let cancelButton = alert.addButton(withTitle: loc.s("onboarding.welcome.replaceAlert.cancel"))
        cancelButton.keyEquivalent = "\u{1b}"

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn {
                self.executeRelocation(
                    plan: plan,
                    replaceExisting: true,
                    onStateChange: onStateChange
                )
            } else {
                onStateChange(.cancelled(message: self.loc.s("onboarding.welcome.relocateCancelled")))
            }
        }

        if let replaceConfirmationPresenter {
            replaceConfirmationPresenter(presentingWindow, alert, handleResponse)
        } else if let presentingWindow {
            alert.beginSheetModal(for: presentingWindow, completionHandler: handleResponse)
        } else {
            handleResponse(alert.runModal())
        }
    }

    private func executeRelocation(
        plan: AppBundleRelocator.Plan,
        replaceExisting: Bool,
        onStateChange: @escaping (State) -> Void
    ) {
        isRelocating = true
        onStateChange(.relocating)

        relocateExecutor(plan, replaceExisting) { [weak self] result in
            let deliver = { [weak self] in
                MainActor.assumeIsolated {
                    self?.finishRelocation(result: result, onStateChange: onStateChange)
                }
            }
            if Thread.isMainThread {
                deliver()
            } else {
                DispatchQueue.main.async(execute: deliver)
            }
        }
    }

    private func finishRelocation(
        result: Result<URL, AppBundleRelocator.RelocationError>,
        onStateChange: @escaping (State) -> Void
    ) {
        isRelocating = false
        switch result {
        case .success(let destinationURL):
            DevTypeLog.app.info(
                "[App] \(logContext, privacy: .public) relocated bundle — launching \(DevTypeLog.publicPathMetadata(destinationURL.path), privacy: .public)"
            )
            let didRelaunch = relaunchURLHandler?(destinationURL)
                ?? AppRelauncher.relaunch(bundleURL: destinationURL)
            if didRelaunch {
                onStateChange(.relaunched(destinationURL: destinationURL))
            } else {
                onStateChange(
                    .failed(
                        message: loc.s("onboarding.welcome.relocateRelaunchFailed", destinationURL.path)
                    )
                )
            }
        case .failure(let error):
            onStateChange(.failed(message: errorMessage(for: error)))
        }
    }
}
