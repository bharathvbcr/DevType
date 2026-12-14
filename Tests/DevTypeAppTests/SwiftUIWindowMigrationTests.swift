import AppKit
import SourceTreeTestSupport
import SwiftUI
import XCTest
@testable import DevTypeAppCore

/// Regression coverage for migrating Preferences, Permission Onboarding, Permission Recovery,
/// Permission Diagnostics, Recovered Dictation, and Relocation Progress Sheet from AppKit to
/// SwiftUI hosted inside `NSHostingController`.
@MainActor
final class SwiftUIWindowMigrationTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        ThemeEngine.shared.resetSimulation()
        LocalizationManager.shared.language = .en
        super.tearDown()
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    // MARK: - Theme & Environment Bridge

    func testDevTypeThemeStoreTracksThemeEngineUpdates() {
        let store = DevTypeThemeStore(engine: .shared)
        let simulated = ThemeSnapshot(
            textScale: 1.5,
            increaseContrast: true,
            reduceTransparency: true,
            reduceMotion: true,
            differentiateWithoutColor: true
        )

        ThemeEngine.shared.applySimulatedSnapshot(simulated)

        XCTAssertEqual(store.snapshot, simulated)
        for family in [DevTypeFontFamily.system, .monospaced, .monospacedDigit] {
            _ = store.snapshot.swiftUIFont(for: .body, weight: .semibold, family: family)
        }
    }

    // MARK: - AppKit CapsuleButton Accessibility Label Preservation

    func testCapsuleButtonPreservesExplicitAccessibilityLabelAcrossTitleChanges() {
        let explicit = CapsuleButton(title: "Request", style: .primary)
        explicit.setAccessibilityLabel("Request — Accessibility")
        explicit.title = "Granted"
        XCTAssertEqual(explicit.accessibilityLabel(), "Request — Accessibility")

        let defaultLabeled = CapsuleButton(title: "Request", style: .secondary)
        XCTAssertEqual(defaultLabeled.accessibilityLabel(), "Request")
        defaultLabeled.title = "Granted"
        XCTAssertEqual(defaultLabeled.accessibilityLabel(), "Granted")
    }

    // MARK: - ShortcutRecorderRepresentable

    func testShortcutRecorderRepresentableForwardsAccessibilityAndShortcut() {
        var shortcut: DevTypeShortcut? = DevTypeShortcut.modifierOnly(.rightOption)
        let binding = Binding<DevTypeShortcut?>(
            get: { shortcut },
            set: { shortcut = $0 }
        )
        let host = NSHostingController(
            rootView: DevTypeEnvironmentRoot {
                ShortcutRecorderRepresentable(
                    shortcut: binding,
                    accessibilityLabel: "Voice Dictation Shortcut",
                    allowsModifierOnly: true
                )
            }
        )
        let window = NSWindow(contentViewController: host)
        window.setContentSize(NSSize(width: 320, height: 120))
        window.contentView?.layoutSubtreeIfNeeded()

        let recorder = descendants(of: host.view).compactMap { $0 as? ShortcutRecorderView }.first
        XCTAssertNotNil(recorder)
        XCTAssertEqual(recorder?.shortcut, DevTypeShortcut.modifierOnly(.rightOption))
        XCTAssertEqual(recorder?.accessibilityLabel(), "Voice Dictation Shortcut")
    }

    // MARK: - NSHostingController Hosting & Zero Manual KeyViewLoop Wiring

    func testMigratedControllersHostSwiftUIViaNSHostingController() throws {
        let preferences = PreferencesViewController(hotkeyManager: nil)
        _ = preferences.view
        XCTAssertNotNil(preferences.hostingController)
        XCTAssertTrue(preferences.children.contains { $0 === preferences.hostingController })

        let onboarding = PermissionOnboardingController()
        _ = onboarding.view
        XCTAssertNotNil(onboarding.hostingController)
        XCTAssertTrue(onboarding.children.contains { $0 === onboarding.hostingController })

        let recovery = PermissionRecoveryController()
        _ = recovery.view
        XCTAssertNotNil(recovery.hostingController)
        XCTAssertTrue(recovery.children.contains { $0 === recovery.hostingController })

        let diagnostics = PermissionDiagnosticsController()
        _ = diagnostics.view
        XCTAssertNotNil(diagnostics.hostingController)
        XCTAssertTrue(diagnostics.children.contains { $0 === diagnostics.hostingController })

        let preferencesSource = try SourceTree.text(
            "Sources/DevTypeAppCore/Preferences/PreferencesViewController.swift"
        )
        XCTAssertFalse(preferencesSource.contains("KeyViewLoop"))
        XCTAssertFalse(preferencesSource.contains("SidebarNavRow"))
    }

    // MARK: - Preferences Localization State & Focus Restoration

    func testPreferencesLocalizationStateRoundTripAndSidebarFocusRequest() {
        let initial = PreferencesViewController(hotkeyManager: nil)
        _ = initial.view
        initial.select(.hotkeys)
        let state = initial.captureLocalizationState()
        XCTAssertEqual(state.selectedTab, .hotkeys)

        let rebuilt = PreferencesViewController(hotkeyManager: nil, restorationState: state)
        _ = rebuilt.view
        XCTAssertEqual(rebuilt.selectedTab, .hotkeys)
        XCTAssertEqual(rebuilt.viewModel.selectedTab, .hotkeys)

        let beforeToken = rebuilt.viewModel.sidebarFocusRequestID
        rebuilt.focusSidebar()
        XCTAssertEqual(rebuilt.viewModel.sidebarFocusRequestID, beforeToken + 1)
    }

    // MARK: - Permission Recovery Capability VoiceOver Labels

    func testPermissionRecoveryCapabilityLabelsStayScopedAcrossStateChanges() {
        let controller = PermissionRecoveryController()
        _ = controller.view

        var row = controller.viewModel.accessibilityRow
        let originalLabel = row.requestAccessibilityLabel
        XCTAssertTrue(originalLabel.contains(row.title))
        XCTAssertTrue(row.openAccessibilityLabel.contains(row.title))

        row.isGranted = true
        row.requestTitle = LocalizationManager.shared.s("common.granted")
        XCTAssertTrue(row.requestAccessibilityLabel.contains(row.title))
        XCTAssertTrue(row.requestAccessibilityLabel.contains(row.requestTitle))
        XCTAssertNotEqual(row.requestAccessibilityLabel, row.requestTitle)
    }

    // MARK: - Permission Diagnostics Multi-Line Code Signature Fields

    func testPermissionDiagnosticsRendersCodeSignatureIdentityInSeparateFields() {
        let controller = PermissionDiagnosticsController()
        _ = controller.view

        let longHash = String(repeating: "abcdef0123456789", count: 4)
        let longRequirement =
            "designated => identifier \"com.devtype.app\" and anchor apple generic and certificate leaf[subject.CN] = \"Developer ID Application\""
        let evidence = PermissionDiagnosticsController.Evidence(
            bundleID: "com.devtype.app",
            appPath: "/Applications/DevType.app",
            cdHash: longHash,
            designatedRequirement: longRequirement,
            siblingPaths: ["/Users/dev/Downloads/DevType.app"],
            injectHealth: "Healthy"
        )

        controller.apply(evidence)

        XCTAssertTrue(controller.viewModel.cdHashText.contains(longHash))
        XCTAssertTrue(controller.viewModel.designatedRequirementText.contains(longRequirement))
        XCTAssertEqual(controller.viewModel.siblingPaths, ["/Users/dev/Downloads/DevType.app"])
    }

    // MARK: - 1.5x Dynamic Type Reflow

    func testMigratedWindowsReflowAt15xDynamicTypeWithoutCrashing() {
        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(
                textScale: 1.5,
                increaseContrast: true,
                reduceTransparency: true,
                reduceMotion: true
            )
        )

        let preferences = PreferencesViewController(hotkeyManager: nil)
        let preferencesWindow = NSWindow(contentViewController: preferences)
        preferencesWindow.setContentSize(NSSize(width: 800, height: 680))
        preferencesWindow.contentView?.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(preferences.view.bounds.width, 760)
        XCTAssertGreaterThanOrEqual(preferences.view.bounds.height, 600)

        let onboarding = PermissionOnboardingController()
        let onboardingWindow = NSWindow(contentViewController: onboarding)
        onboardingWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        onboardingWindow.setContentSize(NSSize(width: 600, height: 600))
        onboardingWindow.contentView?.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(onboarding.view.bounds.width, 560)
        XCTAssertGreaterThanOrEqual(onboarding.view.bounds.height, 520)

        let recovery = PermissionRecoveryController()
        let recoveryWindow = NSWindow(contentViewController: recovery)
        recoveryWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        PermissionRecoveryWindowLayout.apply(to: recoveryWindow)
        recoveryWindow.contentView?.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(
            recovery.view.bounds.width,
            PermissionRecoveryWindowLayout.minimumContentSize.width
        )
        XCTAssertGreaterThanOrEqual(
            recovery.view.bounds.height,
            PermissionRecoveryWindowLayout.minimumContentSize.height
        )
    }

    // MARK: - Source Contracts for Onboarding Resizability & Relocation Sheet

    func testOnboardingWindowSupportsResizingAndDefaultCancelShortcuts() throws {
        let windowsSource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Windows.swift")
        XCTAssertTrue(windowsSource.contains("PermissionOnboardingController"))
        XCTAssertTrue(windowsSource.contains(".resizable"))

        let onboardingView = try SourceTree.text(
            "Sources/DevTypeAppCore/SwiftUI/PermissionOnboardingSwiftUIView.swift"
        )
        XCTAssertTrue(onboardingView.contains("@FocusState"))
        XCTAssertTrue(onboardingView.contains(".keyboardShortcut(.defaultAction)"))
        XCTAssertTrue(onboardingView.contains(".keyboardShortcut(.cancelAction)"))
    }

    func testRelocationProgressSheetUsesSwiftUIAndAnnouncesStatus() throws {
        let snippetsSource = try SourceTree.text(
            "Sources/DevTypeAppCore/Preferences/SnippetsPreferencesViewController.swift"
        )
        XCTAssertTrue(snippetsSource.contains("RelocationProgressSheetView"))
        XCTAssertTrue(snippetsSource.contains("NSHostingController<DevTypeEnvironmentRoot<RelocationProgressSheetView>>"))
        XCTAssertTrue(snippetsSource.contains("DevTypeAccessibility.announce"))
    }
}
