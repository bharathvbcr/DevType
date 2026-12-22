import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

/// Horizontal geometry of the Permission Recovery status pane.
///
/// `PermissionRecoveryLayoutTests` checks that wrapped copy is not clipped vertically, which a
/// 135 pt column of permission guidance in a 640 pt window also satisfies. These tests pin where
/// the text sits: every line of copy uses the width its card gives it.
@MainActor
final class PermissionRecoveryGeometryTests: XCTestCase {
    private struct Scenario {
        let name: String
        let size: NSSize
        let textScale: CGFloat
        let language: AppLanguage
        let granted: Bool
    }

    private static let granted = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
    private static let missing = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)

    /// One of each button, whatever this Mac has granted the test runner.
    private static let voice = VoicePermissionStatus(microphone: .denied, speechRecognition: .notDetermined)

    /// Text fields draw a couple of points inside their frame, so edges are compared loosely.
    private static let edgeTolerance: CGFloat = 4

    private var previousLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        ThemeEngine.shared.resetSimulation()
    }

    override func tearDown() {
        ThemeEngine.shared.resetSimulation()
        LocalizationManager.shared.language = previousLanguage
        super.tearDown()
    }

    // MARK: - Helpers

    private static var scenarios: [Scenario] {
        let sizes = [
            ("default", PermissionRecoveryWindowLayout.defaultContentSize),
            ("minimum", PermissionRecoveryWindowLayout.minimumContentSize),
            ("wide", NSSize(width: 1_000, height: 720))
        ]
        return sizes.flatMap { sizeName, size in
            [CGFloat(1.0), 1.5].flatMap { scale in
                [AppLanguage.en, .ko, .ja].flatMap { language in
                    [true, false].map { granted in
                        Scenario(
                            name: "\(sizeName) ×\(scale) \(language) \(granted ? "granted" : "missing")",
                            size: size,
                            textScale: scale,
                            language: language,
                            granted: granted
                        )
                    }
                }
            }
        }
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    /// Hosts Recovery the way `AppDelegate.openPermissionRecovery` does: the status arrives after
    /// the view has already been laid out once with empty labels.
    private func withRecovery(
        _ scenario: Scenario,
        siblings: @escaping () -> [String] = { [] },
        _ body: (PermissionRecoveryController) throws -> Void
    ) rethrows {
        LocalizationManager.shared.language = scenario.language
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: scenario.textScale))
        let snapshot = scenario.granted ? Self.granted : Self.missing
        let status = PermissionCoordinator.Status(
            snapshot: snapshot,
            tapRunning: scenario.granted,
            recommendsRelaunchForAX: false
        )
        let controller = PermissionRecoveryController(
            permissionSnapshotProvider: { snapshot },
            voiceStatusProvider: { Self.voice },
            bundlePathProvider: { ProcessIdentity.preferredInstalledAppPath },
            siblingPathsProvider: siblings,
            refreshCoordinatorStatus: { _ in status },
            latestCoordinatorStatusProvider: { status },
            engineStateProvider: {
                PermissionRecoveryController.EngineState(
                    isEnabled: true,
                    isSecureInputActive: false,
                    hasAttemptedTapStart: true
                )
            }
        )
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        PermissionRecoveryWindowLayout.apply(to: window)
        window.setContentSize(scenario.size)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.applyCoordinatorStatus(status)
        window.contentView?.layoutSubtreeIfNeeded()
        defer { window.close() }
        try body(controller)
    }

    private func visibleLabels(in view: NSView) -> [NSTextField] {
        descendants(of: view)
            .compactMap { $0 as? NSTextField }
            .filter { !$0.isHiddenOrHasHiddenAncestor && !$0.stringValue.isEmpty }
    }

    private func frame(of view: NSView, in container: NSView) -> NSRect {
        view.convert(view.bounds, to: container)
    }

    private func card(containing label: NSView) throws -> GlassCardView {
        var ancestor = label.superview
        while let view = ancestor {
            if let card = view as? GlassCardView { return card }
            ancestor = view.superview
        }
        return try XCTUnwrap(nil, "Label is not inside a card")
    }

    // MARK: - Tests

    func testStatusCardCopySpansTheCard() throws {
        for scenario in Self.scenarios {
            try withRecovery(scenario) { controller in
                let card = try card(containing: controller.summaryLabelForTesting)
                for label in visibleLabels(in: card) {
                    let frame = frame(of: label, in: card)
                    XCTAssertEqual(
                        frame.minX, 16, accuracy: Self.edgeTolerance,
                        "\(scenario.name): copy must start at the card's leading inset: \(label.stringValue)"
                    )
                    XCTAssertEqual(
                        frame.maxX, card.bounds.width - 16, accuracy: Self.edgeTolerance,
                        "\(scenario.name): copy must reach the card's trailing inset: \(label.stringValue)"
                    )
                }
            }
        }
    }

    func testCapabilityCopyFillsTheRowAndStatusSitsAtTheTrailingEdge() throws {
        let kinds: [PermissionKind] = [.accessibility, .inputMonitoring, .postEvent]
        for scenario in Self.scenarios {
            try withRecovery(scenario) { controller in
                let loc = LocalizationManager.shared
                let copy = PermissionCopy.localized(using: loc)
                let statusText = loc.s(scenario.granted ? "recovery.status.granted" : "recovery.status.missing")
                let labels = visibleLabels(in: controller.view)
                for kind in kinds {
                    let description = try XCTUnwrap(
                        labels.first { $0.stringValue == copy.unlockDescription(for: kind) },
                        "\(scenario.name): \(kind) description is not visible"
                    )
                    let card = try card(containing: description)
                    let status = try XCTUnwrap(
                        visibleLabels(in: card).first { $0.stringValue == statusText },
                        "\(scenario.name): \(kind) status is not visible"
                    )
                    let descriptionFrame = frame(of: description, in: card)
                    let statusFrame = frame(of: status, in: card)

                    XCTAssertEqual(
                        statusFrame.maxX, card.bounds.width - 14, accuracy: Self.edgeTolerance,
                        "\(scenario.name): \(kind) status must sit at the row's trailing edge"
                    )
                    XCTAssertEqual(
                        descriptionFrame.minX, 14 + 34 + 12, accuracy: Self.edgeTolerance,
                        "\(scenario.name): \(kind) description must start beside its icon"
                    )
                    XCTAssertEqual(
                        descriptionFrame.maxX, card.bounds.width - 14, accuracy: Self.edgeTolerance,
                        "\(scenario.name): \(kind) description must use the whole row"
                    )
                }
            }
        }
    }

    /// A warning is hidden, and so out of the stack, until there is something to warn about.
    func testStatusCardCopyShownLaterAlsoSpansTheCard() throws {
        let scenario = Scenario(
            name: "late warning",
            size: PermissionRecoveryWindowLayout.defaultContentSize,
            textScale: 1.0,
            language: .en,
            granted: true
        )
        var siblings: [String] = []
        let siblingPaths = { siblings }
        try withRecovery(scenario, siblings: siblingPaths) { controller in
            XCTAssertTrue(controller.isDuplicateWarningHiddenForTesting)
            siblings = ["/tmp/DevType.app"]
            controller.refreshPermissionsForTesting()
            controller.view.window?.contentView?.layoutSubtreeIfNeeded()
            let card = try card(containing: controller.summaryLabelForTesting)
            let warning = try XCTUnwrap(
                visibleLabels(in: card).first { $0.stringValue == controller.duplicateWarningTextForTesting }
            )
            let frame = frame(of: warning, in: card)
            XCTAssertEqual(frame.minX, 16, accuracy: Self.edgeTolerance)
            XCTAssertEqual(frame.maxX, card.bounds.width - 16, accuracy: Self.edgeTolerance)
        }
    }

    /// Setup keeps one stack for every step and hides what a step does not use, so views leave and
    /// rejoin it on the way through.
    func testSetupCopyStartsAtTheCardsLeadingEdgeOnEveryStep() throws {
        LocalizationManager.shared.language = .en
        for snapshot in [Self.missing, Self.granted] {
            let controller = PermissionOnboardingController(
                permissionSnapshotProvider: { snapshot },
                voiceStatusProvider: { Self.voice },
                isTapRunningProvider: { snapshot.canListenTap },
                bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app", isDirectory: true) },
                bundleInstallStateProvider: { .relocatedAppBundle },
                siblingPathsProvider: { [] },
                onFinished: { _ in }
            )
            let window = NSWindow(contentViewController: controller)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.setContentSize(NSSize(width: 620, height: 640))
            for step in PermissionOnboardingController.Step.allCases + [.welcome, .done] {
                controller.setStepForTesting(step)
                window.contentView?.layoutSubtreeIfNeeded()
                let title = controller.titleLabelForTesting
                let stack = try XCTUnwrap(title.superview as? NSStackView)
                for view in stack.arrangedSubviews where !view.isHidden {
                    let rect = view.alignmentRect(forFrame: view.frame)
                    XCTAssertEqual(rect.minX, 0, accuracy: 1, "\(step): \(type(of: view)) is off the leading edge")
                    guard !(view is NSButton) else { continue }
                    XCTAssertEqual(
                        rect.width, stack.bounds.width, accuracy: 1,
                        "\(step): \(type(of: view)) does not span the card"
                    )
                }
            }
        }
    }

    /// `NSStackView.alignment = .width` never does what it says; `fillWidth()` does.
    func testNoStackReliesOnWidthAlignment() throws {
        let root = SourceTree.root.appendingPathComponent("Sources/DevTypeAppCore", isDirectory: true)
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 50)
        for file in files {
            let offenders = try String(contentsOf: file, encoding: .utf8)
                .components(separatedBy: .newlines)
                .filter { $0.contains(".alignment = .width") }
            XCTAssertEqual(offenders, [], "\(file.lastPathComponent): use fillWidth()")
        }
    }
}
