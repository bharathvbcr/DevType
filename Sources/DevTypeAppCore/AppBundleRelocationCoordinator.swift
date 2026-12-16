import AppKit
import ExpanderEngine

/// Shared coordinator that drives the `AppBundleRelocator` + `AppRelauncher` workflow
/// (planning, replacement confirmation alert, off-main-thread relocation via `relocateAsync`,
/// relaunching the installed bundle, and localized error formatting) for both Setup Welcome
/// and the floating drag companion.
@MainActor
final class AppBundleRelocationCoordinator {
    enum Outcome: Equatable {
        case relaunched(destinationURL: URL)
        case cancelled(message: String)
        case relaunchFailed(destinationURL: URL, message: String)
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
    private let relaunchURLHandler: (URL) -> Bool
    private let replaceConfirmationPresenter: ReplaceConfirmationPresenter?
    private let loc: LocalizationManager

    private(set) var isRelocating = false

    init(
        bundleRelocator: AppBundleRelocator = AppBundleRelocator(),
        relocateExecutor: RelocateExecutor? = nil,
        relaunchURLHandler: ((URL) -> Bool)? = nil,
        replaceConfirmationPresenter: ReplaceConfirmationPresenter? = nil,
        loc: LocalizationManager = .shared
    ) {
        self.bundleRelocator = bundleRelocator
        self.relocateExecutor = relocateExecutor ?? { plan, replaceExisting, completion in
            bundleRelocator.relocateAsync(
                plan: plan,
                replaceExisting: replaceExisting,
                completion: completion
            )
        }
        self.relaunchURLHandler = relaunchURLHandler ?? { AppRelauncher.relaunch(bundleURL: $0) }
        self.replaceConfirmationPresenter = replaceConfirmationPresenter
        self.loc = loc
    }

    /// Whether "Move to Applications & Relaunch" should be offered for a bundle.
    /// Delegates to `AppBundleRelocator.offersMove`, which always returns `false` for
    /// `.build/DevType.app` development bundles.
    static func offersMove(installState: BundleInstallState, bundlePath: String) -> Bool {
        AppBundleRelocator.offersMove(installState: installState, bundlePath: bundlePath)
    }

    /// Plans, optionally confirms replacement, relocates off the main thread, and relaunches
    /// the installed copy.
    func moveToApplicationsAndRelaunch(
        sourceURL: URL,
        hostWindow: NSWindow?,
        onRelocatingChanged: @escaping (Bool) -> Void,
        onOutcome: @escaping (Outcome) -> Void
    ) {
        guard !isRelocating else { return }

        switch bundleRelocator.plan(forSourceURL: sourceURL) {
        case .failure(let error):
            onOutcome(.failed(message: errorMessage(for: error)))
        case .success(let plan):
            if plan.destinationExists {
                presentReplaceDestinationAlert(
                    for: plan,
                    hostWindow: hostWindow,
                    onRelocatingChanged: onRelocatingChanged,
                    onOutcome: onOutcome
                )
            } else {
                executeRelocation(
                    plan: plan,
                    replaceExisting: false,
                    onRelocatingChanged: onRelocatingChanged,
                    onOutcome: onOutcome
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

    // MARK: - Private

    private func presentReplaceDestinationAlert(
        for plan: AppBundleRelocator.Plan,
        hostWindow: NSWindow?,
        onRelocatingChanged: @escaping (Bool) -> Void,
        onOutcome: @escaping (Outcome) -> Void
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
                    onRelocatingChanged: onRelocatingChanged,
                    onOutcome: onOutcome
                )
            } else {
                onOutcome(.cancelled(message: self.loc.s("onboarding.welcome.relocateCancelled")))
            }
        }

        if let replaceConfirmationPresenter {
            replaceConfirmationPresenter(hostWindow, alert, handleResponse)
        } else if let hostWindow {
            alert.beginSheetModal(for: hostWindow, completionHandler: handleResponse)
        } else {
            handleResponse(alert.runModal())
        }
    }

    private func executeRelocation(
        plan: AppBundleRelocator.Plan,
        replaceExisting: Bool,
        onRelocatingChanged: @escaping (Bool) -> Void,
        onOutcome: @escaping (Outcome) -> Void
    ) {
        isRelocating = true
        onRelocatingChanged(true)

        relocateExecutor(plan, replaceExisting) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isRelocating = false
                onRelocatingChanged(false)
                switch result {
                case .success(let destinationURL):
                    DevTypeLog.app.info(
                        "[App] relocated bundle — launching \(DevTypeLog.publicPathMetadata(destinationURL.path), privacy: .public)"
                    )
                    let didRelaunch = self.relaunchURLHandler(destinationURL)
                    if didRelaunch {
                        onOutcome(.relaunched(destinationURL: destinationURL))
                    } else {
                        onOutcome(
                            .relaunchFailed(
                                destinationURL: destinationURL,
                                message: self.loc.s(
                                    "onboarding.welcome.relocateRelaunchFailed",
                                    destinationURL.path
                                )
                            )
                        )
                    }
                case .failure(let error):
                    onOutcome(.failed(message: self.errorMessage(for: error)))
                }
            }
        }
    }
}
