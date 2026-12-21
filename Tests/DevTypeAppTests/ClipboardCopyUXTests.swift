import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

@MainActor
final class ClipboardCopyUXTests: XCTestCase {
    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func button(action: String, in panel: NSPanel) throws -> NSButton {
        try XCTUnwrap(
            descendants(of: try XCTUnwrap(panel.contentView))
                .compactMap { $0 as? NSButton }
                .first { $0.action == NSSelectorFromString(action) }
        )
    }

    private func visibleToast(message: String, excluding excluded: NSPanel? = nil) -> NSPanel? {
        NSApp.windows.compactMap { $0 as? NSPanel }.first { panel in
            guard panel !== excluded, panel.isVisible, let content = panel.contentView else { return false }
            return descendants(of: content)
                .compactMap { $0 as? NSTextField }
                .contains { $0.stringValue == message }
        }
    }

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        ToastPanel.dismiss()
        AIPreviewPanel.close()
    }

    override func tearDown() {
        ToastPanel.dismiss()
        AIPreviewPanel.close()
        super.tearDown()
    }

    func testAIPreviewCopyFailureShowsTruthfulNonActivatingFeedback() throws {
        var attemptedText: String?
        AIPreviewPanel.present(
            input: "**result**",
            kind: .removeMarkdown,
            sourceApp: nil,
            clipboardWriter: { text in
                attemptedText = text
                return false
            },
            onReplace: { _, _ in XCTFail("Copy must not replace") }
        )

        let preview = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first { panel in
                guard panel.isVisible, let content = panel.contentView else { return false }
                return self.descendants(of: content)
                    .compactMap { $0 as? NSButton }
                    .contains { $0.action == NSSelectorFromString("copyTapped") }
            }
        )
        try button(action: "copyTapped", in: preview).performClick(nil)

        XCTAssertEqual(attemptedText, "result")
        let toast = try XCTUnwrap(
            visibleToast(
                message: LocalizationManager.shared.s("clipboard.write.failed"),
                excluding: preview
            )
        )
        XCTAssertFalse(toast.canBecomeKey)
        XCTAssertFalse(toast.canBecomeMain)
        XCTAssertTrue(preview.isVisible, "A failed Copy must leave the reviewable result available.")
    }

    func testAIPreviewReplaceAndCopyReportsTheCopyFailureAfterReplacing() throws {
        var replacedText: String?
        AIPreviewPanel.present(
            input: "**result**",
            kind: .removeMarkdown,
            sourceApp: nil,
            clipboardWriter: { _ in false },
            onReplace: { text, _ in replacedText = text }
        )

        let preview = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first { panel in
                guard panel.isVisible, let content = panel.contentView else { return false }
                return self.descendants(of: content)
                    .compactMap { $0 as? NSButton }
                    .contains { $0.action == NSSelectorFromString("replaceAndCopyTapped") }
            }
        )
        try button(action: "replaceAndCopyTapped", in: preview).performClick(nil)

        XCTAssertEqual(replacedText, "result", "The Replace half remains successful and explicit.")
        let toast = try XCTUnwrap(
            visibleToast(message: LocalizationManager.shared.s("clipboard.write.failed"))
        )
        XCTAssertFalse(toast.canBecomeKey)
        XCTAssertFalse(toast.canBecomeMain)
        let labels = descendants(of: try XCTUnwrap(toast.contentView))
            .compactMap { $0 as? NSTextField }
            .map(\.stringValue)
        XCTAssertFalse(
            labels.contains(LocalizationManager.shared.s("ai.preview.undoToast")),
            "The copy failure must be the final visible result rather than the intermediate replace toast."
        )
    }

    func testAQueuedToastStaysBehindTheMinimumReplacementWindow() throws {
        ToastPanel.dismiss()
        ToastPanel.show("First outcome")
        ToastPanel.show("Second outcome")
        XCTAssertNotNil(visibleToast(message: "First outcome"))
        XCTAssertNil(
            visibleToast(message: "Second outcome"),
            "A second success in the same beat must wait, not erase the first unread line."
        )
    }

    func testAFailureToastPreemptsAnUnreadSuccessToast() throws {
        ToastPanel.dismiss()
        let failure = LocalizationManager.shared.s("clipboard.write.failed")
        ToastPanel.show("AI transform applied")
        ToastPanel.show(failure, symbol: "xmark.circle.fill", preempt: true)
        XCTAssertNotNil(
            visibleToast(message: failure),
            "A terminal failure must appear immediately rather than wait behind the unread success."
        )
    }

    func testToastPanelUsesGlassContainerViewWithTitleAndDetailInsideContentView() throws {
        ToastPanel.dismiss()
        let message = "Copied \"Production API Key\" — press ⌘V"
        let detail = "Clipboard clears in 30 seconds."
        ToastPanel.show(message, detail: detail, symbol: "key.fill")

        let toast = try XCTUnwrap(visibleToast(message: message))
        XCTAssertFalse(toast.canBecomeKey)
        XCTAssertFalse(toast.canBecomeMain)
        XCTAssertFalse(toast.isOpaque)
        XCTAssertEqual(toast.backgroundColor, .clear)

        let glass = try XCTUnwrap(
            toast.contentView as? GlassContainerView,
            "ToastPanel must wrap its content in GlassContainerView so the transparent floating panel renders on a rounded glass surface."
        )
        let labels = descendants(of: glass.contentView)
            .compactMap { $0 as? NSTextField }
            .map(\.stringValue)
        XCTAssertTrue(labels.contains(message))
        XCTAssertTrue(labels.contains(detail))
    }

    func testVoiceHUDCopyFailureDoesNotClaimCopied() throws {
        var attemptedText: String?
        let hud = VoiceHUDPanel(clipboardWriter: { text in
            attemptedText = text
            return false
        })
        defer { hud.hide() }
        hud.updateState(.success(text: "verbatim transcript"))

        try button(action: "copyTranscript", in: hud).performClick(nil)

        XCTAssertEqual(attemptedText, "verbatim transcript")
        let toast = try XCTUnwrap(
            visibleToast(
                message: LocalizationManager.shared.s("clipboard.write.failed"),
                excluding: hud
            )
        )
        XCTAssertFalse(toast.canBecomeKey)
        XCTAssertFalse(toast.canBecomeMain)
        let labels = descendants(of: try XCTUnwrap(toast.contentView))
            .compactMap { $0 as? NSTextField }
            .map(\.stringValue)
        XCTAssertFalse(labels.contains(LocalizationManager.shared.s("voice.hud.copied")))
    }

    func testToastRemainsVisibleAcrossApplicationActivationNotifications() {
        ToastPanel.dismiss()
        let message = "Survives focus handoff"
        ToastPanel.show(message, duration: 5.0)
        XCTAssertNotNil(visibleToast(message: message))

        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertNotNil(
            visibleToast(message: message),
            "App activation handoffs must not dismiss an active toast."
        )
    }

    func testToastStacksBelowVisibleActivityHUDAndRepositionsOnHide() throws {
        let previousReduceMotion = DevTypeAccessibility.reduceMotionOverride
        DevTypeAccessibility.reduceMotionOverride = true
        defer { DevTypeAccessibility.reduceMotionOverride = previousReduceMotion }

        ToastPanel.dismiss()
        let center = AsyncOperationCenter()
        let hud = ActivityStatusHUDPanel(operationCenter: center)
        defer { hud.orderOut(nil) }

        let opID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "Running Proofread…",
                showsInFloatingHUD: true,
                onCancel: {}
            )
        )

        // The HUD sits on the main screen and the toast follows the pointer: put both on one.
        let hudScreen = try XCTUnwrap(hud.screen)
        ToastPanel.pointerLocationForTesting = NSPoint(x: hudScreen.frame.midX, y: hudScreen.frame.midY)
        defer { ToastPanel.pointerLocationForTesting = nil }

        let message = "Stacked below HUD"
        ToastPanel.show(message, duration: 5.0)
        let toast = try XCTUnwrap(visibleToast(message: message, excluding: hud))

        if let screen = hud.screen {
            let expectedStacked = ToastPanel.targetOrigin(
                for: toast.frame.size,
                in: screen.visibleFrame,
                below: hud.frame
            )
            XCTAssertEqual(toast.frame.origin.y, expectedStacked.y, accuracy: 1.0)
            XCTAssertLessThanOrEqual(
                toast.frame.maxY,
                hud.frame.minY - ToastPanel.hudStackSpacing + 1.0
            )

            center.finish(id: opID)
            let expectedTopRight = ToastPanel.targetOrigin(
                for: toast.frame.size,
                in: screen.visibleFrame,
                below: nil
            )
            XCTAssertEqual(toast.frame.origin.y, expectedTopRight.y, accuracy: 1.0)
        } else {
            center.finish(id: opID)
        }
    }

    func testToastTargetOriginClampsToBottomMarginWhenHUDIsTall() {
        let visibleFrame = NSRect(x: 0, y: 40, width: 1_280, height: 700)
        let toastSize = NSSize(width: 380, height: 64)

        let normalHUD = NSRect(x: 944, y: 608, width: 320, height: 120)
        let stacked = ToastPanel.targetOrigin(for: toastSize, in: visibleFrame, below: normalHUD)
        XCTAssertEqual(stacked.x, visibleFrame.maxX - toastSize.width - 16, accuracy: 0.01)
        XCTAssertEqual(stacked.y, normalHUD.minY - toastSize.height - ToastPanel.hudStackSpacing, accuracy: 0.01)

        let tallHUD = NSRect(x: 944, y: 80, width: 320, height: 648)
        let clamped = ToastPanel.targetOrigin(for: toastSize, in: visibleFrame, below: tallHUD)
        XCTAssertEqual(clamped.y, visibleFrame.minY + 12, accuracy: 0.01)

        let unstacked = ToastPanel.targetOrigin(for: toastSize, in: visibleFrame, below: nil)
        XCTAssertEqual(unstacked.y, visibleFrame.maxY - toastSize.height - 12, accuracy: 0.01)
    }

    func testToastErrorAndSuccessTonesApplyDistinctSemanticColors() throws {
        ToastPanel.dismiss()
        let appearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        func resolve(_ color: NSColor) -> NSColor? {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.sRGB)
            }
            return resolved
        }

        ToastPanel.show("Failure feedback", symbol: "xmark.circle.fill", tone: .error, preempt: true)
        let errorToast = try XCTUnwrap(visibleToast(message: "Failure feedback"))
        let errorGlass = try XCTUnwrap(errorToast.contentView as? GlassContainerView)
        let errorIcon = try XCTUnwrap(
            descendants(of: errorGlass.contentView).compactMap { $0 as? NSImageView }.first
        )
        let errorTint = try XCTUnwrap(errorIcon.contentTintColor)

        ToastPanel.show("Success feedback", symbol: "checkmark.circle.fill", tone: .success, preempt: true)
        let successToast = try XCTUnwrap(visibleToast(message: "Success feedback"))
        let successGlass = try XCTUnwrap(successToast.contentView as? GlassContainerView)
        let successIcon = try XCTUnwrap(
            descendants(of: successGlass.contentView).compactMap { $0 as? NSImageView }.first
        )
        let successTint = try XCTUnwrap(successIcon.contentTintColor)

        let resolvedError = try XCTUnwrap(resolve(errorTint))
        let resolvedSuccess = try XCTUnwrap(resolve(successTint))
        XCTAssertNotEqual(resolvedError, resolvedSuccess)
        XCTAssertEqual(resolvedError, resolve(DevTypeTheme.accentBright))
        XCTAssertEqual(resolvedSuccess, resolve(DevTypeTheme.statusGreen))
        XCTAssertEqual(resolve(ToastPanel.Tone.warning.accentColor), resolve(DevTypeTheme.statusOrange))
        XCTAssertEqual(resolve(ToastPanel.Tone.info.accentColor), resolve(DevTypeTheme.accent))
    }

    func testToastPanelAnnouncementPriorityAndVoiceSpeechPlaybackGate() {
        let previousObserver = DevTypeAccessibility.announcementObserverForTesting
        let previousVoiceCapture = DevTypeAccessibility.isVoiceCaptureActive
        defer {
            DevTypeAccessibility.announcementObserverForTesting = previousObserver
            DevTypeAccessibility.isVoiceCaptureActive = previousVoiceCapture
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: "ClipboardCopyUXTests")
        }

        var observed: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            observed.append((message, priority))
        }
        DevTypeAccessibility.isVoiceCaptureActive = true
        DevTypeAccessibility.setSpeechPlaybackActive(true, source: "ClipboardCopyUXTests")

        ToastPanel.dismiss()
        ToastPanel.show("Routine info toast", tone: .info, preempt: false)
        ToastPanel.dismiss()
        ToastPanel.show("Critical error toast", tone: .error, preempt: false)
        ToastPanel.show("Preemptive warning toast", tone: .warning, preempt: true)

        XCTAssertEqual(observed.count, 3)
        XCTAssertEqual(observed[0].message, "Routine info toast")
        XCTAssertEqual(observed[0].priority, .medium)
        XCTAssertFalse(
            DevTypeAccessibility.shouldPostAnnouncement(
                observed[0].message,
                priority: observed[0].priority,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: DevTypeAccessibility.isVoiceCaptureActive,
                isSpeechPlaybackActive: DevTypeAccessibility.isSpeechPlaybackActive
            )
        )

        XCTAssertEqual(observed[1].message, "Critical error toast")
        XCTAssertEqual(observed[1].priority, .high)
        XCTAssertTrue(
            DevTypeAccessibility.shouldPostAnnouncement(
                observed[1].message,
                priority: observed[1].priority,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: true,
                isSpeechPlaybackActive: false
            )
        )
        XCTAssertTrue(
            DevTypeAccessibility.shouldPostAnnouncement(
                observed[1].message,
                priority: observed[1].priority,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: false,
                isSpeechPlaybackActive: true
            )
        )

        XCTAssertEqual(observed[2].message, "Preemptive warning toast")
        XCTAssertEqual(observed[2].priority, .high)
        XCTAssertTrue(
            DevTypeAccessibility.shouldPostAnnouncement(
                observed[2].message,
                priority: observed[2].priority,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: DevTypeAccessibility.isVoiceCaptureActive,
                isSpeechPlaybackActive: DevTypeAccessibility.isSpeechPlaybackActive
            )
        )
    }

    func testToastPanelHidesDecorativeIconFromAccessibility() throws {
        ToastPanel.dismiss()
        ToastPanel.show("Icon check toast", symbol: "exclamationmark.triangle.fill", tone: .error, preempt: true)
        let toast = try XCTUnwrap(visibleToast(message: "Icon check toast"))
        let glass = try XCTUnwrap(toast.contentView as? GlassContainerView)
        let icon = try XCTUnwrap(
            descendants(of: glass.contentView).compactMap { $0 as? NSImageView }.first
        )
        XCTAssertFalse(
            icon.isAccessibilityElement(),
            "Decorative toast icon must be hidden from VoiceOver."
        )
    }
}
