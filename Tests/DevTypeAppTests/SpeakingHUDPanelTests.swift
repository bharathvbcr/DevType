import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SpeakingHUDPanelTests: XCTestCase {
    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    func testPanelIsNonActivatingAndRefusesKeyAndMain() {
        _ = NSApplication.shared
        let hud = SpeakingHUDPanel()
        defer { hud.hide() }

        XCTAssertFalse(hud.canBecomeKey, "SpeakingHUDPanel must never steal key focus")
        XCTAssertFalse(hud.canBecomeMain, "SpeakingHUDPanel must never steal main window status")
        XCTAssertTrue(hud.styleMask.contains(.nonactivatingPanel))
        XCTAssertEqual(hud.currentState, .idle)
        XCTAssertFalse(hud.isPlaybackActive)

        hud.show(state: .speaking(preview: "Reading aloud"))

        XCTAssertTrue(hud.isVisible)
        XCTAssertTrue(hud.isPlaybackActive)
        XCTAssertEqual(hud.currentState, .speaking(preview: "Reading aloud"))
    }

    func testPauseResumeAndStopButtonsInvokeCallbacksAndUpdateOrDismiss() throws {
        _ = NSApplication.shared
        var pauseResumeCount = 0
        var stopCount = 0
        let hud = SpeakingHUDPanel(
            callbacks: SpeakingHUDCallbacks(
                onTogglePauseResume: { pauseResumeCount += 1 },
                onStop: { stopCount += 1 }
            )
        )
        defer { hud.hide() }

        let loc = LocalizationManager.shared
        let buttons = descendants(of: try XCTUnwrap(hud.contentView)).compactMap { $0 as? NSButton }
        let pauseResumeBtn = try XCTUnwrap(buttons.first {
            $0.action == NSSelectorFromString("handlePauseResumeClicked")
        })
        let stopBtn = try XCTUnwrap(buttons.first {
            $0.action == NSSelectorFromString("handleStopClicked")
        })

        XCTAssertTrue(buttons.allSatisfy { $0.accessibilityRole() == .button })

        hud.show(state: .speaking(preview: "Hello world"))
        XCTAssertEqual(pauseResumeBtn.toolTip, loc.s("speaking.hud.pause"))
        XCTAssertEqual(pauseResumeBtn.accessibilityLabel(), loc.s("speaking.hud.pause"))
        XCTAssertEqual(stopBtn.toolTip, loc.s("speaking.hud.stop"))
        XCTAssertEqual(stopBtn.accessibilityLabel(), loc.s("speaking.hud.stop"))

        pauseResumeBtn.performClick(nil)
        XCTAssertEqual(pauseResumeCount, 1)
        XCTAssertEqual(hud.currentState, .paused(preview: "Hello world"))
        XCTAssertEqual(pauseResumeBtn.toolTip, loc.s("speaking.hud.resume"))
        XCTAssertEqual(pauseResumeBtn.accessibilityLabel(), loc.s("speaking.hud.resume"))

        pauseResumeBtn.performClick(nil)
        XCTAssertEqual(pauseResumeCount, 2)
        XCTAssertEqual(hud.currentState, .speaking(preview: "Hello world"))
        XCTAssertEqual(pauseResumeBtn.toolTip, loc.s("speaking.hud.pause"))
        XCTAssertEqual(pauseResumeBtn.accessibilityLabel(), loc.s("speaking.hud.pause"))

        stopBtn.performClick(nil)
        XCTAssertEqual(stopCount, 1)
        XCTAssertEqual(hud.currentState, .idle)
        XCTAssertFalse(hud.isPlaybackActive)
        XCTAssertFalse(hud.isVisible)
    }

    func testOptionalPreviewRendersAndClampsLongText() throws {
        _ = NSApplication.shared
        let hud = SpeakingHUDPanel()
        defer { hud.hide() }

        let labels = descendants(of: try XCTUnwrap(hud.contentView)).compactMap { $0 as? NSTextField }
        XCTAssertEqual(labels.count, 2)
        let previewLabel = labels[1]

        hud.show(state: .speaking(preview: "   "))
        XCTAssertTrue(previewLabel.isHidden, "Whitespace-only previews should stay hidden")

        let longPreview = String(repeating: "speech ", count: 20)
        hud.show(state: .speaking(preview: longPreview))
        XCTAssertFalse(previewLabel.isHidden)
        XCTAssertLessThanOrEqual(
            previewLabel.stringValue.count,
            SpeakingHUDPanel.previewLimit + 1,
            "Preview must be clamped with an ellipsis so the pill never widens off-screen"
        )
        XCTAssertTrue(previewLabel.stringValue.hasSuffix("…"))
    }

    func testTopRightPlacementAvoidsToastPanelAndDiffersFromVoiceHUD() {
        let screens: [NSRect] = [
            NSRect(x: 0, y: 0, width: 1440, height: 875),
            NSRect(x: 1440, y: 0, width: 1920, height: 1055),
            NSRect(x: 0, y: 0, width: 800, height: 400)
        ]

        for visibleFrame in screens {
            let panelSize = NSSize(
                width: SpeakingHUDPanel.panelWidth,
                height: SpeakingHUDPanel.previewHeight
            )
            let origin = SpeakingHUDPanel.placementOrigin(in: visibleFrame, panelSize: panelSize)
            let speakingRect = NSRect(origin: origin, size: panelSize)
            let toastRect = SpeakingHUDPanel.toastReservedRect(in: visibleFrame)

            XCTAssertFalse(
                toastRect.intersects(speakingRect),
                "SpeakingHUDPanel (\(speakingRect)) must not overlap ToastPanel (\(toastRect)) in \(visibleFrame)"
            )
            XCTAssertEqual(
                speakingRect.maxX,
                visibleFrame.maxX - SpeakingHUDPanel.edgeMargin,
                accuracy: 0.5,
                "SpeakingHUDPanel should stay right-aligned near the top-right edge"
            )
            XCTAssertGreaterThan(
                speakingRect.midY,
                visibleFrame.midY,
                "SpeakingHUDPanel should sit in the upper half, distinct from VoiceHUDPanel's bottom-center anchor"
            )
        }
    }

    func testStatusMenuShowsStopSpeakingConditionallyAndStopsPlayback() throws {
        _ = NSApplication.shared
        var stopCount = 0
        let hud = SpeakingHUDPanel(
            callbacks: SpeakingHUDCallbacks(onStop: { stopCount += 1 })
        )
        defer { hud.hide() }

        let appDelegate = AppDelegate()
        appDelegate.speakingHUDPanelOverride = hud
        appDelegate.rebuildMenuForTesting()
        appDelegate.refreshStatusItemUIForTesting()

        let stopItem = try XCTUnwrap(appDelegate.stopSpeakingMenuItemForTesting)
        XCTAssertTrue(stopItem.isHidden, "Stop Speaking must stay hidden when playback is idle")

        hud.show(state: .speaking(preview: "Reading snippet"))
        appDelegate.refreshStatusItemUIForTesting()

        XCTAssertFalse(stopItem.isHidden, "Stop Speaking must appear while playback is active")
        XCTAssertEqual(stopItem.title, LocalizationManager.shared.s("menu.stopSpeaking"))

        appDelegate.stopSpeaking(stopItem)

        XCTAssertEqual(stopCount, 1)
        XCTAssertFalse(hud.isPlaybackActive)
        XCTAssertFalse(hud.isVisible)
        XCTAssertTrue(stopItem.isHidden, "Stop Speaking must hide again once playback stops")
    }

    func testSpeakingHUDUsesSafeNonActivatingWindowOrderingContract() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/SpeakingHUDPanel.swift")
        XCTAssertTrue(source.contains("override var canBecomeKey: Bool { false }"))
        XCTAssertTrue(source.contains("override var canBecomeMain: Bool { false }"))
        XCTAssertTrue(source.contains("DTOrderFrontRegardlessCatchingException"))
        XCTAssertFalse(source.contains("makeKeyAndOrderFront"))
        XCTAssertFalse(source.contains("NSApp.activate"))
        XCTAssertFalse(source.contains("orderFrontRegardless("))
    }
}
