import CoreGraphics
import XCTest
@testable import ExpanderEngine

final class VoiceOverlayLayoutMetricsTests: XCTestCase {
    private let scales: [CGFloat] = [0.85, 1.0, 1.25, 1.5]
    private let desktopScreen = CGSize(width: 1_440, height: 900)

    func testDefaultScalePreservesBaselineHUDAndPopoverGeometry() {
        let metrics = VoiceOverlayLayoutMetrics(textScale: 1.0, visibleScreenSize: desktopScreen)

        XCTAssertEqual(metrics.textScale, 1.0)
        XCTAssertEqual(metrics.hudBaseSize, CGSize(width: 380, height: 68))
        XCTAssertEqual(metrics.hudMaxSize, CGSize(width: 520, height: 188))
        XCTAssertEqual(metrics.hudChromeHeight, 46)
        XCTAssertEqual(metrics.hudSpeakingTextContainerWidth, 488)
        XCTAssertEqual(metrics.popoverWidth, 400)
        XCTAssertEqual(metrics.popoverTextContainerWidth, 364)
        XCTAssertEqual(metrics.popoverShortScrollHeight, 96)
        XCTAssertEqual(metrics.popoverLongScrollHeight, 140)
        XCTAssertEqual(metrics.popoverAIFailureScrollHeight, 84)
        XCTAssertEqual(metrics.popoverScrollHeight(forRecoveredTranscriptCharacterCount: 100), 96)
        XCTAssertEqual(metrics.popoverScrollHeight(forRecoveredTranscriptCharacterCount: 250), 140)
    }

    func testMetricsScaleMonotonicallyAcrossSupportedTextScales() {
        let resolved = scales.map {
            VoiceOverlayLayoutMetrics(textScale: $0, visibleScreenSize: desktopScreen)
        }

        for index in 1..<resolved.count {
            let previous = resolved[index - 1]
            let current = resolved[index]

            XCTAssertGreaterThan(current.hudBaseSize.width, previous.hudBaseSize.width)
            XCTAssertGreaterThan(current.hudBaseSize.height, previous.hudBaseSize.height)
            XCTAssertGreaterThan(current.hudMaxSize.width, previous.hudMaxSize.width)
            XCTAssertGreaterThan(current.hudMaxSize.height, previous.hudMaxSize.height)
            XCTAssertGreaterThan(current.hudChromeHeight, previous.hudChromeHeight)
            XCTAssertGreaterThan(current.hudSpeakingTextContainerWidth, previous.hudSpeakingTextContainerWidth)
            XCTAssertGreaterThan(current.popoverWidth, previous.popoverWidth)
            XCTAssertGreaterThan(current.popoverTextContainerWidth, previous.popoverTextContainerWidth)
            XCTAssertGreaterThan(current.popoverShortScrollHeight, previous.popoverShortScrollHeight)
            XCTAssertGreaterThan(current.popoverLongScrollHeight, previous.popoverLongScrollHeight)
            XCTAssertGreaterThan(current.popoverAIFailureScrollHeight, previous.popoverAIFailureScrollHeight)
        }

        // Spot-check exact 0.85x, 1.25x, and 1.5x values on an unconstrained desktop display.
        XCTAssertEqual(resolved[0].hudBaseSize, CGSize(width: 323, height: 58))
        XCTAssertEqual(resolved[0].popoverWidth, 340)
        XCTAssertEqual(resolved[0].popoverTextContainerWidth, 304)

        XCTAssertEqual(resolved[2].hudBaseSize, CGSize(width: 475, height: 85))
        XCTAssertEqual(resolved[2].hudMaxSize, CGSize(width: 650, height: 235))
        XCTAssertEqual(resolved[2].hudChromeHeight, 58)
        XCTAssertEqual(resolved[2].popoverWidth, 500)
        XCTAssertEqual(resolved[2].popoverTextContainerWidth, 464)
        XCTAssertEqual(resolved[2].popoverLongScrollHeight, 175)

        XCTAssertEqual(resolved[3].hudBaseSize, CGSize(width: 570, height: 102))
        XCTAssertEqual(resolved[3].hudMaxSize, CGSize(width: 780, height: 282))
        XCTAssertEqual(resolved[3].hudChromeHeight, 69)
        XCTAssertEqual(resolved[3].popoverWidth, 600)
        XCTAssertEqual(resolved[3].popoverTextContainerWidth, 564)
        XCTAssertEqual(resolved[3].popoverShortScrollHeight, 144)
        XCTAssertEqual(resolved[3].popoverLongScrollHeight, 210)
        XCTAssertEqual(resolved[3].popoverAIFailureScrollHeight, 126)
    }

    func testTextScaleClampsToSupportedRangeAndRejectsNonFiniteInputs() {
        let tooSmall = VoiceOverlayLayoutMetrics(textScale: 0.25, visibleScreenSize: desktopScreen)
        let minimum = VoiceOverlayLayoutMetrics(textScale: 0.85, visibleScreenSize: desktopScreen)
        XCTAssertEqual(tooSmall, minimum)

        let tooLarge = VoiceOverlayLayoutMetrics(textScale: 3.0, visibleScreenSize: desktopScreen)
        let maximum = VoiceOverlayLayoutMetrics(textScale: 1.5, visibleScreenSize: desktopScreen)
        XCTAssertEqual(tooLarge, maximum)

        let nanMetrics = VoiceOverlayLayoutMetrics(textScale: .nan, visibleScreenSize: desktopScreen)
        let baseline = VoiceOverlayLayoutMetrics(textScale: 1.0, visibleScreenSize: desktopScreen)
        XCTAssertEqual(nanMetrics, baseline)
    }

    func testSmallVisibleScreenClampsHUDAndPopoverBoundsWhilePreservingInvariants() {
        let compactScreen = CGSize(width: 500, height: 320)

        for scale in scales {
            let metrics = VoiceOverlayLayoutMetrics(textScale: scale, visibleScreenSize: compactScreen)

            XCTAssertLessThanOrEqual(metrics.hudMaxSize.width, compactScreen.width - VoiceOverlayLayoutMetrics.screenHorizontalMargin)
            XCTAssertLessThanOrEqual(metrics.hudMaxSize.height, compactScreen.height - VoiceOverlayLayoutMetrics.screenVerticalMargin)
            XCTAssertLessThanOrEqual(metrics.hudBaseSize.width, metrics.hudMaxSize.width)
            XCTAssertLessThanOrEqual(metrics.hudBaseSize.height, metrics.hudMaxSize.height)
            XCTAssertLessThanOrEqual(metrics.hudChromeHeight, metrics.hudBaseSize.height)
            XCTAssertGreaterThanOrEqual(metrics.hudSpeakingTextContainerWidth, VoiceOverlayLayoutMetrics.minimumTextContainerWidth)

            XCTAssertLessThanOrEqual(metrics.popoverWidth, compactScreen.width - VoiceOverlayLayoutMetrics.screenHorizontalMargin)
            XCTAssertGreaterThanOrEqual(metrics.popoverTextContainerWidth, VoiceOverlayLayoutMetrics.minimumTextContainerWidth)

            let maxScroll = floor(compactScreen.height * VoiceOverlayLayoutMetrics.popoverMaxScrollHeightScreenRatio)
            XCTAssertLessThanOrEqual(metrics.popoverShortScrollHeight, maxScroll)
            XCTAssertLessThanOrEqual(metrics.popoverLongScrollHeight, maxScroll)
            XCTAssertLessThanOrEqual(metrics.popoverAIFailureScrollHeight, maxScroll)
        }

        // At 1.5x on a 500x320 screen, both HUD max width (780 -> 460) and popover width (600 -> 460) must clamp.
        let clampedMax = VoiceOverlayLayoutMetrics(textScale: 1.5, visibleScreenSize: compactScreen)
        XCTAssertEqual(clampedMax.hudMaxSize.width, 460)
        XCTAssertEqual(clampedMax.hudBaseSize.width, 460)
        XCTAssertEqual(clampedMax.hudMaxSize.height, 200)
        XCTAssertEqual(clampedMax.popoverWidth, 460)
        XCTAssertEqual(clampedMax.popoverTextContainerWidth, 424)
        XCTAssertEqual(clampedMax.popoverLongScrollHeight, 144)
    }
}
