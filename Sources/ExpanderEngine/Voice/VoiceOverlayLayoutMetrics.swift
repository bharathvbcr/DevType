import CoreGraphics
import Foundation

/// Pure Dynamic Type layout metrics for floating voice overlays (`VoiceHUDPanel` and
/// `VoiceRecoveryPopoverViewController`).
///
/// Free of AppKit window dependencies so scaling and screen-bounds clamping can be verified
/// deterministically in `ExpanderEngineTests`.
public struct VoiceOverlayLayoutMetrics: Equatable, Sendable {
    public static let minimumTextScale: CGFloat = 0.85
    public static let maximumTextScale: CGFloat = 1.5

    public static let defaultHUDBaseSize = CGSize(width: 380, height: 68)
    public static let defaultHUDMaxSize = CGSize(width: 520, height: 188)
    public static let defaultHUDChromeHeight: CGFloat = LiquidBlobGeometry.defaultChromeHeight
    public static let defaultHUDHorizontalContentInset: CGFloat = 32

    public static let defaultPopoverWidth: CGFloat = 400
    public static let defaultPopoverHorizontalChrome: CGFloat = 36
    public static let defaultPopoverShortScrollHeight: CGFloat = 96
    public static let defaultPopoverLongScrollHeight: CGFloat = 140
    public static let defaultPopoverAIFailureScrollHeight: CGFloat = 84
    public static let longTranscriptCharacterThreshold = 180

    public static let screenHorizontalMargin: CGFloat = 40
    public static let screenVerticalMargin: CGFloat = 120
    public static let minimumHUDWidth: CGFloat = 280
    public static let minimumHUDHeight: CGFloat = 56
    public static let minimumPopoverWidth: CGFloat = 280
    public static let minimumPopoverScrollHeight: CGFloat = 64
    public static let minimumTextContainerWidth: CGFloat = 120
    public static let popoverMaxScrollHeightScreenRatio: CGFloat = 0.45

    public let textScale: CGFloat
    public let hudBaseSize: CGSize
    public let hudMaxSize: CGSize
    public let hudChromeHeight: CGFloat
    public let hudSpeakingTextContainerWidth: CGFloat
    public let popoverWidth: CGFloat
    public let popoverTextContainerWidth: CGFloat
    public let popoverShortScrollHeight: CGFloat
    public let popoverLongScrollHeight: CGFloat
    public let popoverAIFailureScrollHeight: CGFloat

    public init(
        textScale: CGFloat = 1.0,
        visibleScreenSize: CGSize? = nil
    ) {
        let clampedScale = Swift.min(
            Swift.max(textScale.isFinite ? textScale : 1.0, Self.minimumTextScale),
            Self.maximumTextScale
        )
        self.textScale = clampedScale

        let rawHUDBaseWidth = ceil(Self.defaultHUDBaseSize.width * clampedScale)
        let rawHUDBaseHeight = ceil(Self.defaultHUDBaseSize.height * clampedScale)
        let rawHUDMaxWidth = ceil(Self.defaultHUDMaxSize.width * clampedScale)
        let rawHUDMaxHeight = ceil(Self.defaultHUDMaxSize.height * clampedScale)
        let rawHUDChromeHeight = ceil(Self.defaultHUDChromeHeight * clampedScale)

        let rawPopoverWidth = ceil(Self.defaultPopoverWidth * clampedScale)
        let rawPopoverShortScroll = ceil(Self.defaultPopoverShortScrollHeight * clampedScale)
        let rawPopoverLongScroll = ceil(Self.defaultPopoverLongScrollHeight * clampedScale)
        let rawPopoverAIFailureScroll = ceil(Self.defaultPopoverAIFailureScrollHeight * clampedScale)

        let validScreenSize: CGSize? = {
            guard let size = visibleScreenSize,
                  size.width.isFinite, size.height.isFinite,
                  size.width > 0, size.height > 0 else {
                return nil
            }
            return size
        }()

        let resolvedHUDMaxWidth: CGFloat
        let resolvedHUDMaxHeight: CGFloat
        let resolvedPopoverWidth: CGFloat
        let resolvedMaxScrollHeight: CGFloat?

        if let screenSize = validScreenSize {
            let maxVisibleHUDWidth = Swift.max(
                Self.minimumHUDWidth,
                floor(screenSize.width - Self.screenHorizontalMargin)
            )
            let maxVisibleHUDHeight = Swift.max(
                Self.minimumHUDHeight,
                floor(screenSize.height - Self.screenVerticalMargin)
            )
            resolvedHUDMaxWidth = Swift.min(rawHUDMaxWidth, maxVisibleHUDWidth)
            resolvedHUDMaxHeight = Swift.min(rawHUDMaxHeight, maxVisibleHUDHeight)

            let maxVisiblePopoverWidth = Swift.max(
                Self.minimumPopoverWidth,
                floor(screenSize.width - Self.screenHorizontalMargin)
            )
            resolvedPopoverWidth = Swift.min(rawPopoverWidth, maxVisiblePopoverWidth)

            resolvedMaxScrollHeight = Swift.max(
                Self.minimumPopoverScrollHeight,
                floor(screenSize.height * Self.popoverMaxScrollHeightScreenRatio)
            )
        } else {
            resolvedHUDMaxWidth = rawHUDMaxWidth
            resolvedHUDMaxHeight = rawHUDMaxHeight
            resolvedPopoverWidth = rawPopoverWidth
            resolvedMaxScrollHeight = nil
        }

        let resolvedHUDBaseWidth = Swift.min(rawHUDBaseWidth, resolvedHUDMaxWidth)
        let resolvedHUDBaseHeight = Swift.min(rawHUDBaseHeight, resolvedHUDMaxHeight)

        self.hudBaseSize = CGSize(width: resolvedHUDBaseWidth, height: resolvedHUDBaseHeight)
        self.hudMaxSize = CGSize(width: resolvedHUDMaxWidth, height: resolvedHUDMaxHeight)
        self.hudChromeHeight = Swift.min(rawHUDChromeHeight, resolvedHUDBaseHeight)
        self.hudSpeakingTextContainerWidth = Swift.max(
            Self.minimumTextContainerWidth,
            resolvedHUDMaxWidth - Self.defaultHUDHorizontalContentInset
        )

        self.popoverWidth = resolvedPopoverWidth
        self.popoverTextContainerWidth = Swift.max(
            Self.minimumTextContainerWidth,
            resolvedPopoverWidth - Self.defaultPopoverHorizontalChrome
        )

        if let maxScroll = resolvedMaxScrollHeight {
            self.popoverShortScrollHeight = Swift.min(rawPopoverShortScroll, maxScroll)
            self.popoverLongScrollHeight = Swift.min(rawPopoverLongScroll, maxScroll)
            self.popoverAIFailureScrollHeight = Swift.min(rawPopoverAIFailureScroll, maxScroll)
        } else {
            self.popoverShortScrollHeight = rawPopoverShortScroll
            self.popoverLongScrollHeight = rawPopoverLongScroll
            self.popoverAIFailureScrollHeight = rawPopoverAIFailureScroll
        }
    }

    /// Returns the scaled scroll container height for a recovered transcript of `characterCount`.
    public func popoverScrollHeight(forRecoveredTranscriptCharacterCount characterCount: Int) -> CGFloat {
        characterCount > Self.longTranscriptCharacterThreshold
            ? popoverLongScrollHeight
            : popoverShortScrollHeight
    }
}
