import AppKit
import ExpanderEngine

/// Maps spoken UTF-16 word ranges onto temporary `NSLayoutManager` attributes inside a
/// read-only preview `NSTextView` without mutating `textStorage` or undo history.
@MainActor
final class SpokenWordRangeHighlighter: ThemeReactive {
    private static let temporaryAttributeKeys: [NSAttributedString.Key] = [
        .backgroundColor,
        .foregroundColor,
        .underlineStyle,
        .underlineColor
    ]

    private weak var textView: NSTextView?
    private var lastThemeSnapshot: ThemeSnapshot
    private(set) var highlightedRange: NSRange?
    private var forwardSearchCursorUTF16 = 0
    private var lastTrackedSpokenText: String?
    private var lastSpokenLocationUTF16: Int?

    init(textView: NSTextView? = nil) {
        self.textView = textView
        self.lastThemeSnapshot = ThemeEngine.shared.snapshot
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    func attach(to textView: NSTextView?) {
        if self.textView !== textView {
            clear()
            self.textView = textView
        } else {
            resetSearchCursor()
        }
    }

    /// Resolves a spoken UTF-16 `SpeechSynthesisProgress` range to a valid UTF-16 `NSRange`
    /// in `displayedText` at or after `minimumSearchLocation`.
    /// Returns `nil` when `progress.utf16Length == 0` or no valid forward range maps.
    static func resolvedHighlightRange(
        for progress: SpeechSynthesisProgress,
        spokenText: String,
        displayedText: String,
        minimumSearchLocation: Int = 0
    ) -> NSRange? {
        let displayedNS = displayedText as NSString
        let displayedLength = displayedNS.length
        guard displayedLength > 0, progress.utf16Length > 0 else { return nil }

        if displayedText == spokenText {
            return clampedRange(progress.nsRange, length: displayedLength)
        }

        let spokenNS = spokenText as NSString
        guard let validSpokenRange = clampedRange(progress.nsRange, length: spokenNS.length) else {
            return nil
        }
        let token = spokenNS.substring(with: validSpokenRange)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }

        let minLocation = max(0, minimumSearchLocation)
        guard minLocation < displayedLength else { return nil }

        let skipBoundaries = containsNonSpaceDelimitedScript(token)
        let requireLeadingBoundary: Bool
        if skipBoundaries {
            requireLeadingBoundary = false
        } else if let firstScalar = token.unicodeScalars.first {
            requireLeadingBoundary = CharacterSet.alphanumerics.contains(firstScalar)
        } else {
            requireLeadingBoundary = false
        }
        let requireTrailingBoundary: Bool
        if skipBoundaries {
            requireTrailingBoundary = false
        } else if let lastScalar = token.unicodeScalars.last {
            requireTrailingBoundary = CharacterSet.alphanumerics.contains(lastScalar)
        } else {
            requireTrailingBoundary = false
        }

        let proportionalOrigin = spokenNS.length > 0
            ? Int(Double(validSpokenRange.location) / Double(spokenNS.length) * Double(displayedLength))
            : 0
        let windowRadius = 160
        let windowStart = max(minLocation, proportionalOrigin - windowRadius)
        let windowEnd = min(
            displayedLength,
            max(minLocation, proportionalOrigin) + validSpokenRange.length + windowRadius
        )
        let windowRange = NSRange(location: windowStart, length: max(0, windowEnd - windowStart))

        let windowMatches = findValidMatches(
            of: token,
            in: displayedNS,
            searchRange: windowRange,
            requireLeadingBoundary: requireLeadingBoundary,
            requireTrailingBoundary: requireTrailingBoundary
        )
        if let bestWindowMatch = closestMatch(in: windowMatches, to: proportionalOrigin) {
            return bestWindowMatch
        }

        let tailRange = NSRange(location: windowEnd, length: max(0, displayedLength - windowEnd))
        if let tailMatch = firstValidMatch(
            of: token,
            in: displayedNS,
            searchRange: tailRange,
            requireLeadingBoundary: requireLeadingBoundary,
            requireTrailingBoundary: requireTrailingBoundary
        ) {
            return tailMatch
        }

        if minLocation < windowStart {
            let leadingGapRange = NSRange(location: minLocation, length: windowStart - minLocation)
            let leadingMatches = findValidMatches(
                of: token,
                in: displayedNS,
                searchRange: leadingGapRange,
                requireLeadingBoundary: requireLeadingBoundary,
                requireTrailingBoundary: requireTrailingBoundary
            )
            if let bestLeadingMatch = closestMatch(in: leadingMatches, to: proportionalOrigin) {
                return bestLeadingMatch
            }
        }

        return nil
    }

    private static func containsNonSpaceDelimitedScript(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x0E00...0x0E7F, // Thai
                 0x0E80...0x0EFF, // Lao
                 0x0F00...0x0FFF, // Tibetan
                 0x1000...0x109F, // Myanmar
                 0x1780...0x17FF, // Khmer
                 0x2E80...0x2FFF, // CJK Radicals Supplement & Ideographic Description
                 0x3040...0x309F, // Hiragana
                 0x30A0...0x30FF, // Katakana
                 0x31F0...0x31FF, // Katakana Phonetic Extensions
                 0x3400...0x4DBF, // CJK Unified Ideographs Extension A
                 0x4E00...0x9FFF, // CJK Unified Ideographs
                 0xF900...0xFAFF, // CJK Compatibility Ideographs
                 0xFF65...0xFF9F, // Halfwidth Katakana
                 0x20000...0x2FA1F: // CJK Unified Ideographs Extensions B-F & Supplement
                return true
            default:
                return false
            }
        }
    }

    private static func hasValidWordBoundaries(
        for match: NSRange,
        in displayedNS: NSString,
        requireLeadingBoundary: Bool,
        requireTrailingBoundary: Bool
    ) -> Bool {
        if requireLeadingBoundary, match.location > 0 {
            let previousRange = displayedNS.rangeOfComposedCharacterSequence(at: match.location - 1)
            let previousText = displayedNS.substring(with: previousRange)
            if previousText.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
                return false
            }
        }

        let matchEnd = NSMaxRange(match)
        if requireTrailingBoundary, matchEnd < displayedNS.length {
            let nextRange = displayedNS.rangeOfComposedCharacterSequence(at: matchEnd)
            let nextText = displayedNS.substring(with: nextRange)
            if nextText.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
                return false
            }
        }

        return true
    }

    private static func findValidMatches(
        of token: String,
        in displayedNS: NSString,
        searchRange: NSRange,
        requireLeadingBoundary: Bool,
        requireTrailingBoundary: Bool
    ) -> [NSRange] {
        guard searchRange.length > 0 else { return [] }
        let searchEnd = NSMaxRange(searchRange)
        var matches: [NSRange] = []
        var cursor = searchRange.location

        while cursor < searchEnd {
            let remainingRange = NSRange(location: cursor, length: searchEnd - cursor)
            let found = displayedNS.range(
                of: token,
                options: [.caseInsensitive],
                range: remainingRange
            )
            guard found.location != NSNotFound, found.length > 0 else {
                break
            }
            if hasValidWordBoundaries(
                for: found,
                in: displayedNS,
                requireLeadingBoundary: requireLeadingBoundary,
                requireTrailingBoundary: requireTrailingBoundary
            ) {
                matches.append(found)
            }
            cursor = max(cursor + 1, NSMaxRange(found))
        }
        return matches
    }

    private static func firstValidMatch(
        of token: String,
        in displayedNS: NSString,
        searchRange: NSRange,
        requireLeadingBoundary: Bool,
        requireTrailingBoundary: Bool
    ) -> NSRange? {
        guard searchRange.length > 0 else { return nil }
        let searchEnd = NSMaxRange(searchRange)
        var cursor = searchRange.location

        while cursor < searchEnd {
            let remainingRange = NSRange(location: cursor, length: searchEnd - cursor)
            let found = displayedNS.range(
                of: token,
                options: [.caseInsensitive],
                range: remainingRange
            )
            guard found.location != NSNotFound, found.length > 0 else {
                break
            }
            if hasValidWordBoundaries(
                for: found,
                in: displayedNS,
                requireLeadingBoundary: requireLeadingBoundary,
                requireTrailingBoundary: requireTrailingBoundary
            ) {
                return found
            }
            cursor = max(cursor + 1, NSMaxRange(found))
        }
        return nil
    }

    private static func closestMatch(in matches: [NSRange], to targetLocation: Int) -> NSRange? {
        matches.min { lhs, rhs in
            let lhsDistance = abs(lhs.location - targetLocation)
            let rhsDistance = abs(rhs.location - targetLocation)
            if lhsDistance != rhsDistance {
                return lhsDistance < rhsDistance
            }
            return lhs.location < rhs.location
        }
    }

    static func clampedRange(_ range: NSRange, length: Int) -> NSRange? {
        guard length > 0,
              range.location != NSNotFound,
              range.location >= 0,
              range.location < length,
              range.length > 0 else {
            return nil
        }
        let maxLength = length - range.location
        let clampedLength = min(range.length, maxLength)
        guard clampedLength > 0 else { return nil }
        return NSRange(location: range.location, length: clampedLength)
    }

    static func highlightAttributes(
        snapshot: ThemeSnapshot = ThemeEngine.currentSnapshot
    ) -> [NSAttributedString.Key: Any] {
        SpokenWordHighlightStyle.attributes(
            snapshot: snapshot,
            foregroundColor: DevTypeTheme.accentBright,
            includeBackground: true,
            underlineColor: DevTypeTheme.accentBright
        )
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastThemeSnapshot = snapshot
        guard let textView,
              let layoutManager = textView.layoutManager,
              let activeRange = highlightedRange else {
            return
        }
        let totalLength = (textView.string as NSString).length
        removeTemporaryAttributes(in: layoutManager, totalLength: totalLength)
        guard let validRange = Self.clampedRange(activeRange, length: totalLength) else {
            highlightedRange = nil
            return
        }
        layoutManager.addTemporaryAttributes(
            Self.highlightAttributes(snapshot: snapshot),
            forCharacterRange: validRange
        )
        highlightedRange = validRange
    }

    /// Applies temporary highlight attributes for `progress` in the attached `NSTextView`.
    @discardableResult
    func apply(progress: SpeechSynthesisProgress, spokenText: String) -> NSRange? {
        guard let textView, let layoutManager = textView.layoutManager else {
            highlightedRange = nil
            resetSearchCursor()
            return nil
        }

        if lastTrackedSpokenText != spokenText {
            forwardSearchCursorUTF16 = 0
        } else if let lastLocation = lastSpokenLocationUTF16, progress.utf16Location < lastLocation {
            forwardSearchCursorUTF16 = 0
        }
        lastTrackedSpokenText = spokenText
        lastSpokenLocationUTF16 = progress.utf16Location

        let displayedText = textView.string
        let newRange = Self.resolvedHighlightRange(
            for: progress,
            spokenText: spokenText,
            displayedText: displayedText,
            minimumSearchLocation: forwardSearchCursorUTF16
        )

        if let newRange {
            forwardSearchCursorUTF16 = NSMaxRange(newRange)
        }

        if highlightedRange == newRange {
            return newRange
        }

        removeTemporaryAttributes(in: layoutManager, totalLength: (displayedText as NSString).length)

        if let newRange {
            layoutManager.addTemporaryAttributes(
                Self.highlightAttributes(snapshot: lastThemeSnapshot),
                forCharacterRange: newRange
            )
            highlightedRange = newRange
            textView.scrollRangeToVisible(newRange)
        } else {
            highlightedRange = nil
        }
        return newRange
    }

    /// Removes any temporary highlight attributes from the attached `NSTextView`.
    func clear() {
        resetSearchCursor()
        guard let textView, let layoutManager = textView.layoutManager else {
            highlightedRange = nil
            return
        }
        let totalLength = (textView.string as NSString).length
        removeTemporaryAttributes(in: layoutManager, totalLength: totalLength)
        highlightedRange = nil
    }

    private func resetSearchCursor() {
        forwardSearchCursorUTF16 = 0
        lastTrackedSpokenText = nil
        lastSpokenLocationUTF16 = nil
    }

    private func removeTemporaryAttributes(in layoutManager: NSLayoutManager, totalLength: Int) {
        guard totalLength > 0 else { return }
        if let previous = highlightedRange,
           let validPrevious = Self.clampedRange(previous, length: totalLength) {
            for key in Self.temporaryAttributeKeys {
                layoutManager.removeTemporaryAttribute(key, forCharacterRange: validPrevious)
            }
        }
    }
}

private final class InlineBarHUDRegistration: @unchecked Sendable {
    let utteranceID: UUID
    private let token: UUID
    private weak var controller: VoiceSpeechController?

    init(controller: VoiceSpeechController, utteranceID: UUID) {
        self.controller = controller
        self.utteranceID = utteranceID
        self.token = controller.registerInlinePresenter(for: utteranceID)
    }

    deinit {
        controller?.unregisterInlinePresenter(token, for: utteranceID)
    }
}

/// Reusable inline transport bar for on-device speech playback with Play/Pause, Stop,
/// a compact progress track, and a localized status label.
@MainActor
final class InlineSpeechControlBar: NSView, ThemeReactive {
    private static let buttonBaseSize: CGFloat = 24
    private static let playPauseSymbolBaseSize: CGFloat = 11
    private static let stopSymbolBaseSize: CGFloat = 10
    private static let progressTrackHeight: CGFloat = 4
    private static let progressTrackBaseBorderWidth: CGFloat = 0.5
    static let defaultErrorAutoClearDuration: TimeInterval = 5.0

    var onPlay: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onStop: (() -> Void)?
    var errorAutoClearDuration: TimeInterval = defaultErrorAutoClearDuration

    private let compact: Bool
    let loc: LocalizationManager
    private weak var speechController: VoiceSpeechController?
    private var hudRegistration: InlineBarHUDRegistration?
    private var lastThemeSnapshot: ThemeSnapshot
    private var presentedUtteranceID: UUID?

    private let containerCard: ThemedSurfaceView
    let playPauseButton: ThemedButton
    let stopButton: ThemedButton
    let progressBar: AccessibleProgressBarView
    let statusLabel: NSTextField

    private var playPauseWidthConstraint: NSLayoutConstraint?
    private var playPauseHeightConstraint: NSLayoutConstraint?
    private var stopWidthConstraint: NSLayoutConstraint?
    private var stopHeightConstraint: NSLayoutConstraint?
    private var progressBarHeightConstraint: NSLayoutConstraint?

    private(set) var playbackState: SpeechPlaybackState = .idle
    private var lastProgress: SpeechSynthesisProgress?
    private(set) var progressFraction: Double = 0
    private(set) var isPlaybackEnabled = true
    private(set) var playPauseSymbolSizeForTesting: CGFloat = playPauseSymbolBaseSize
    private(set) var stopSymbolSizeForTesting: CGFloat = stopSymbolBaseSize
    private(set) var errorMessage: String?
    private var errorClearWorkItem: DispatchWorkItem?
    private var errorPresentationGeneration: UInt64 = 0

    var isShowingError: Bool { errorMessage != nil }

    // `dynamic` so Swift call sites go through the Objective-C setter that KVO wraps; without it
    // observers (WindowFocusManager's key-view-loop rebuilds) never hear the change.
    override dynamic var isHidden: Bool {
        didSet {
            if oldValue != isHidden {
                syncHUDVisibilitySuppression()
            }
        }
    }

    var keyLoopControls: [NSView] {
        guard !isHidden else { return [] }
        var views: [NSView] = []
        if playPauseButton.isEnabled {
            views.append(playPauseButton)
        }
        if stopButton.isEnabled {
            views.append(stopButton)
        }
        return views
    }

    init(
        compact: Bool = false,
        loc: LocalizationManager = .shared,
        speechController: VoiceSpeechController = .shared
    ) {
        self.compact = compact
        self.loc = loc
        self.speechController = speechController
        self.lastThemeSnapshot = ThemeEngine.shared.snapshot

        self.containerCard = ThemedSurfaceView(
            background: { DevTypeTheme.subtleControlFill },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 9
        )
        self.playPauseButton = ThemedButton(
            background: { DevTypeTheme.accent.withAlphaComponent(0.16) },
            border: { DevTypeTheme.accent.withAlphaComponent(0.40) },
            borderWidth: 1,
            cornerRadius: 6
        )
        self.stopButton = ThemedButton(
            background: { DevTypeTheme.subtleControlFill },
            border: { DevTypeTheme.subtleControlBorder },
            borderWidth: 1,
            cornerRadius: 6
        )
        self.progressBar = AccessibleProgressBarView(
            baseHeight: Self.progressTrackHeight,
            baseBorderWidth: Self.progressTrackBaseBorderWidth,
            trackColorProvider: { DevTypeTheme.editorWellBackground },
            fillColorProvider: { DevTypeTheme.accent },
            borderColorProvider: { DevTypeTheme.hairline }
        )
        self.statusLabel = DevTypeTheme.makeLabel(
            loc.s("voice.inline.status.ready"),
            style: .caption2,
            weight: .medium,
            color: DevTypeTheme.textSecondary
        )

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setupUI()
        ThemeEngine.shared.register(self, applyImmediately: false)
        applyTheme(ThemeEngine.shared.snapshot)
        update(state: .idle, progress: nil, isEnabled: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let oldWindow = window {
            stopObservingWindowVisibility(oldWindow)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            observeWindowVisibility(window)
        }
        syncHUDVisibilitySuppression()
    }

    override func viewDidHide() {
        super.viewDidHide()
        syncHUDVisibilitySuppression()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        syncHUDVisibilitySuppression()
    }

    func update(
        state: SpeechPlaybackState,
        progress: SpeechSynthesisProgress?,
        isEnabled: Bool
    ) {
        cancelErrorAutoClear()
        errorMessage = nil
        playbackState = state
        isPlaybackEnabled = isEnabled
        lastProgress = state.isActive ? progress : nil
        progressFraction = state.isActive ? min(max(0, progress?.fractionCompleted ?? 0), 1) : 0
        applyPresentation()
    }

    func showError(message: String, isEnabled: Bool = true) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            reset(isEnabled: isEnabled)
            return
        }
        cancelErrorAutoClear()
        playbackState = .idle
        lastProgress = nil
        progressFraction = 0
        isPlaybackEnabled = isEnabled
        errorMessage = trimmed
        applyPresentation()
        scheduleErrorAutoClear()
    }

    func clearError() {
        cancelErrorAutoClear()
        guard errorMessage != nil else { return }
        errorMessage = nil
        applyPresentation()
    }

    func reset(isEnabled: Bool = true) {
        update(state: .idle, progress: nil, isEnabled: isEnabled)
    }

    private func applyPresentation() {
        let state = playbackState
        let isEnabled = isPlaybackEnabled
        let activeError = errorMessage

        playPauseButton.isEnabled = isEnabled || state.isActive
        stopButton.isEnabled = state.isActive
        stopButton.alphaValue = state.isActive ? 1.0 : 0.45

        let playSymbol: String
        let playLabel: String
        let statusKey: String
        switch state {
        case .idle:
            playSymbol = "play.fill"
            playLabel = loc.s("voice.inline.play")
            statusKey = "voice.inline.status.ready"
        case .speaking:
            playSymbol = "pause.fill"
            playLabel = loc.s("voice.inline.pause")
            statusKey = "voice.inline.status.speaking"
        case .paused:
            playSymbol = "play.fill"
            playLabel = loc.s("voice.inline.resume")
            statusKey = "voice.inline.status.paused"
        }

        let playSymbolSize = lastThemeSnapshot.scaled(Self.playPauseSymbolBaseSize)
        let stopSymbolSize = lastThemeSnapshot.scaled(Self.stopSymbolBaseSize)
        playPauseSymbolSizeForTesting = playSymbolSize
        stopSymbolSizeForTesting = stopSymbolSize

        let iconColor: NSColor = state.isActive ? .white : DevTypeTheme.accent
        playPauseButton.image = DevTypeTheme.tintedSymbol(
            playSymbol,
            size: playSymbolSize,
            weight: .semibold,
            color: iconColor
        )
        playPauseButton.backgroundColorProvider = state.isActive
            ? { DevTypeTheme.accent }
            : { DevTypeTheme.accent.withAlphaComponent(0.14) }
        playPauseButton.borderColorProvider = state.isActive
            ? { DevTypeTheme.accent }
            : { DevTypeTheme.accent.withAlphaComponent(0.36) }
        playPauseButton.toolTip = playLabel
        playPauseButton.setAccessibilityLabel(playLabel)

        let stopLabel = loc.s("voice.inline.stop")
        stopButton.image = DevTypeTheme.tintedSymbol(
            "stop.fill",
            size: stopSymbolSize,
            weight: .semibold,
            color: state.isActive ? DevTypeTheme.textPrimary : DevTypeTheme.textTertiary
        )
        stopButton.toolTip = stopLabel
        stopButton.setAccessibilityLabel(stopLabel)

        if let activeError {
            containerCard.backgroundColorProvider = { DevTypeTheme.statusOrange.withAlphaComponent(0.10) }
            containerCard.borderColorProvider = { DevTypeTheme.statusOrange.withAlphaComponent(0.35) }
            progressBar.isHidden = true
            statusLabel.stringValue = activeError
            statusLabel.textColor = DevTypeTheme.statusOrange
            statusLabel.toolTip = activeError
            statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            statusLabel.isHidden = false
        } else {
            containerCard.backgroundColorProvider = { DevTypeTheme.subtleControlFill }
            containerCard.borderColorProvider = { DevTypeTheme.hairline }
            progressBar.isHidden = false
            statusLabel.stringValue = loc.s(statusKey)
            statusLabel.textColor = state.isActive ? DevTypeTheme.textPrimary : DevTypeTheme.textSecondary
            statusLabel.toolTip = nil
            statusLabel.setContentHuggingPriority(.required, for: .horizontal)
            statusLabel.isHidden = compact
        }

        progressBar.fraction = progressFraction
    }

    private func cancelErrorAutoClear() {
        errorPresentationGeneration &+= 1
        errorClearWorkItem?.cancel()
        errorClearWorkItem = nil
    }

    private func scheduleErrorAutoClear() {
        let delay = errorAutoClearDuration
        guard delay > 0 else { return }
        let generation = errorPresentationGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.errorPresentationGeneration == generation else { return }
            self.errorClearWorkItem = nil
            self.clearError()
        }
        errorClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastThemeSnapshot = snapshot
        let buttonSide = snapshot.scaled(Self.buttonBaseSize)
        playPauseWidthConstraint?.constant = buttonSide
        playPauseHeightConstraint?.constant = buttonSide
        stopWidthConstraint?.constant = buttonSide
        stopHeightConstraint?.constant = buttonSide
        progressBar.applyTheme(snapshot)
        progressBarHeightConstraint?.constant = progressBar.currentTrackHeight
        // Re-present rather than `update(...)`, which clears an active inline error (#459).
        applyPresentation()
    }

    private func setupUI() {
        containerCard.translatesAutoresizingMaskIntoConstraints = false
        addSubview(containerCard)

        playPauseButton.translatesAutoresizingMaskIntoConstraints = false
        playPauseButton.title = ""
        playPauseButton.isBordered = false
        playPauseButton.imagePosition = .imageOnly
        playPauseButton.target = self
        playPauseButton.action = #selector(playPauseTapped)
        playPauseButton.identifier = NSUserInterfaceItemIdentifier("voice.inline.playPause")
        playPauseButton.setContentHuggingPriority(.required, for: .horizontal)
        playPauseButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        stopButton.translatesAutoresizingMaskIntoConstraints = false
        stopButton.title = ""
        stopButton.isBordered = false
        stopButton.imagePosition = .imageOnly
        stopButton.target = self
        stopButton.action = #selector(stopTapped)
        stopButton.identifier = NSUserInterfaceItemIdentifier("voice.inline.stop")
        stopButton.setContentHuggingPriority(.required, for: .horizontal)
        stopButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        progressBar.translatesAutoresizingMaskIntoConstraints = false
        progressBar.setContentHuggingPriority(.defaultLow, for: .horizontal)
        progressBar.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        progressBar.setAccessibilityLabel(loc.s("voice.inline.progress.ax"))

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.maximumNumberOfLines = 1
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.isHidden = compact

        let rowStack = NSStackView(views: [playPauseButton, stopButton, progressBar, statusLabel])
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = compact ? 6 : 8
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        containerCard.addSubview(rowStack)

        let playW = playPauseButton.widthAnchor.constraint(equalToConstant: Self.buttonBaseSize)
        let playH = playPauseButton.heightAnchor.constraint(equalToConstant: Self.buttonBaseSize)
        let stopW = stopButton.widthAnchor.constraint(equalToConstant: Self.buttonBaseSize)
        let stopH = stopButton.heightAnchor.constraint(equalToConstant: Self.buttonBaseSize)
        let progressH = progressBar.heightAnchor.constraint(equalToConstant: progressBar.currentTrackHeight)
        playPauseWidthConstraint = playW
        playPauseHeightConstraint = playH
        stopWidthConstraint = stopW
        stopHeightConstraint = stopH
        progressBarHeightConstraint = progressH

        let horizontalPad: CGFloat = compact ? 8 : 10
        let verticalPad: CGFloat = compact ? 5 : 6

        NSLayoutConstraint.activate([
            containerCard.topAnchor.constraint(equalTo: topAnchor),
            containerCard.leadingAnchor.constraint(equalTo: leadingAnchor),
            containerCard.trailingAnchor.constraint(equalTo: trailingAnchor),
            containerCard.bottomAnchor.constraint(equalTo: bottomAnchor),

            rowStack.topAnchor.constraint(equalTo: containerCard.topAnchor, constant: verticalPad),
            rowStack.leadingAnchor.constraint(equalTo: containerCard.leadingAnchor, constant: horizontalPad),
            rowStack.trailingAnchor.constraint(equalTo: containerCard.trailingAnchor, constant: -horizontalPad),
            rowStack.bottomAnchor.constraint(equalTo: containerCard.bottomAnchor, constant: -verticalPad),

            playW,
            playH,
            stopW,
            stopH,

            progressH,
            progressBar.widthAnchor.constraint(greaterThanOrEqualToConstant: compact ? 48 : 64)
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(loc.s("voice.inline.bar.ax"))
    }

    /// Window events that change whether this bar is on screen. `orderOut` and `orderFront` post
    /// an occlusion change; closing and miniaturizing have their own notifications.
    private static let windowVisibilityNotifications: [Notification.Name] = [
        NSWindow.didChangeOcclusionStateNotification,
        NSWindow.willCloseNotification,
        NSWindow.didMiniaturizeNotification,
        NSWindow.didDeminiaturizeNotification
    ]

    private func observeWindowVisibility(_ window: NSWindow) {
        for name in Self.windowVisibilityNotifications {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowVisibilityMayHaveChanged(_:)),
                name: name,
                object: window
            )
        }
    }

    private func stopObservingWindowVisibility(_ window: NSWindow) {
        for name in Self.windowVisibilityNotifications {
            NotificationCenter.default.removeObserver(self, name: name, object: window)
        }
    }

    @objc private func windowVisibilityMayHaveChanged(_ notification: Notification) {
        // willClose fires while the window is still visible; it is about to stop being so.
        syncHUDVisibilitySuppression(windowIsClosing: notification.name == NSWindow.willCloseNotification)
    }

    func setPresentedUtteranceID(_ utteranceID: UUID?) {
        guard presentedUtteranceID != utteranceID else { return }
        presentedUtteranceID = utteranceID
        syncHUDVisibilitySuppression()
    }

    /// The bar holds a handle-scoped presenter token only while it owns an active utterance AND
    /// is actually on screen: shown, in a window, and that window visible and not miniaturized.
    /// An idle bar or a bar in an ordered-out, miniaturized, or closed window holds zero tokens.
    private func syncHUDVisibilitySuppression(windowIsClosing: Bool = false) {
        let windowIsOnScreen = window.map { $0.isVisible && !$0.isMiniaturized } ?? false
        let isOnScreen = !isHiddenOrHasHiddenAncestor && windowIsOnScreen && !windowIsClosing
        guard isOnScreen, let utteranceID = presentedUtteranceID, let controller = speechController else {
            hudRegistration = nil
            return
        }
        if hudRegistration?.utteranceID != utteranceID {
            hudRegistration = InlineBarHUDRegistration(controller: controller, utteranceID: utteranceID)
        }
    }

    @objc private func playPauseTapped() {
        switch playbackState {
        case .idle:
            onPlay?()
        case .speaking, .paused:
            onTogglePause?()
        }
    }

    @objc private func stopTapped() {
        onStop?()
    }
}

private final class InlineSpeechHandleCleaner: @unchecked Sendable {
    let handle: SpeechPlaybackHandle
    private var stateToken: UUID?
    private var progressToken: UUID?
    private let lock = UnfairLock()

    init(handle: SpeechPlaybackHandle) {
        self.handle = handle
    }

    func setTokens(state: UUID, progress: UUID) {
        lock.withLock {
            stateToken = state
            progressToken = progress
        }
    }

    func detach(stopPlayback: Bool) {
        let (st, pt) = lock.withLock { () -> (UUID?, UUID?) in
            let current = (stateToken, progressToken)
            stateToken = nil
            progressToken = nil
            return current
        }
        if let st {
            handle.removeStateObserver(st)
        }
        if let pt {
            handle.removeProgressObserver(pt)
        }
        if stopPlayback {
            handle.stop()
        }
    }

    deinit {
        detach(stopPlayback: true)
    }
}

/// Coordinates an `InlineSpeechControlBar`, a `SpokenWordRangeHighlighter`, and a
/// `SpeechPlaybackHandle` for a single read-only preview surface.
@MainActor
final class InlineSpeechSessionController {
    let controlBar: InlineSpeechControlBar
    let highlighter: SpokenWordRangeHighlighter
    private let speechController: VoiceSpeechController
    private var activeCleaner: InlineSpeechHandleCleaner?
    private var activeSpokenText: String = ""
    private var currentPlaybackState: SpeechPlaybackState = .idle
    private var isContentEligible = false
    private var contentVisible = false
    private var contentPlayable = false
    private var speechEnabledObserver: NSObjectProtocol?

    var onPlayRequested: (() -> Void)?
    var onPlaybackStateChanged: ((SpeechPlaybackState) -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?

    var activeHandle: SpeechPlaybackHandle? { activeCleaner?.handle }
    var isActive: Bool { currentPlaybackState.isActive }

    init(
        controlBar: InlineSpeechControlBar,
        textView: NSTextView? = nil,
        speechController: VoiceSpeechController = .shared
    ) {
        self.controlBar = controlBar
        self.highlighter = SpokenWordRangeHighlighter(textView: textView)
        self.speechController = speechController

        controlBar.onPlay = { [weak self] in
            self?.onPlayRequested?()
        }
        controlBar.onTogglePause = { [weak self] in
            self?.speechController.togglePause()
        }
        controlBar.onStop = { [weak self] in
            self?.stop()
        }

        speechEnabledObserver = speechController.notificationCenter.addObserver(
            forName: VoicePreferences.speechSynthesisEnabledDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reapplyContentEligibility()
            }
        }
    }

    deinit {
        if let speechEnabledObserver {
            speechController.notificationCenter.removeObserver(speechEnabledObserver)
        }
    }

    func attachTextView(_ textView: NSTextView?) {
        highlighter.attach(to: textView)
    }

    func setContentEligibility(isVisible: Bool, isPlayable: Bool) {
        contentVisible = isVisible
        contentPlayable = isPlayable
        let wasHidden = controlBar.isHidden
        let enabled = isVisible && speechController.isSpeechSynthesisEnabled
        isContentEligible = enabled && isPlayable
        if !enabled {
            stop()
            controlBar.isHidden = true
        } else {
            controlBar.isHidden = false
            if !currentPlaybackState.isActive {
                controlBar.reset(isEnabled: isPlayable)
            }
        }
        if wasHidden != controlBar.isHidden {
            onVisibilityChanged?(!controlBar.isHidden)
        }
    }

    private func reapplyContentEligibility() {
        setContentEligibility(isVisible: contentVisible, isPlayable: contentPlayable)
    }

    @discardableResult
    func play(snippet: SnippetModel) -> SpeechPlaybackHandle? {
        guard speechController.isSpeechSynthesisEnabled,
              !snippet.isSecret,
              !snippet.isImageSnippet else {
            return nil
        }
        stop()
        let handle = speechController.startPlayback(snippet: snippet, suppressHUD: false)
        bind(handle: handle)
        return handle
    }

    @discardableResult
    func play(text: String) -> SpeechPlaybackHandle? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard speechController.isSpeechSynthesisEnabled, !trimmed.isEmpty else {
            return nil
        }
        stop()
        let handle = speechController.startPlayback(trimmed, suppressHUD: false)
        bind(handle: handle)
        return handle
    }

    func stop() {
        let previousState = currentPlaybackState
        let cleaner = activeCleaner
        activeCleaner = nil
        activeSpokenText = ""
        currentPlaybackState = .idle
        cleaner?.detach(stopPlayback: true)
        controlBar.setPresentedUtteranceID(nil)
        highlighter.clear()
        controlBar.reset(isEnabled: isContentEligible)
        if previousState != .idle {
            onPlaybackStateChanged?(.idle)
        }
    }

    func clearHighlight() {
        highlighter.clear()
    }

    private func bind(handle: SpeechPlaybackHandle) {
        let cleaner = InlineSpeechHandleCleaner(handle: handle)
        activeCleaner = cleaner
        activeSpokenText = handle.displayText
        controlBar.setPresentedUtteranceID(handle.id)

        let stateToken = handle.addStateObserver { [weak self, weak handle] lifecycle in
            guard let self, let handle else { return }
            self.handleLifecycleChange(lifecycle, for: handle)
        }
        guard activeCleaner?.handle === handle else { return }
        let progressToken = handle.addProgressObserver { [weak self, weak handle] progress in
            guard let self, let handle else { return }
            self.handleProgressUpdate(progress, for: handle)
        }
        cleaner.setTokens(state: stateToken, progress: progressToken)

        switch handle.state {
        case .pending:
            break
        case .speaking, .paused:
            handleLifecycleChange(handle.state, for: handle)
        case .finished, .preempted, .failed:
            break
        }
    }

    private func handleLifecycleChange(
        _ lifecycle: SpeechUtteranceLifecycleState,
        for handle: SpeechPlaybackHandle
    ) {
        guard activeCleaner?.handle === handle else { return }
        switch lifecycle {
        case .pending:
            break
        case .speaking:
            let didChange = currentPlaybackState != .speaking
            currentPlaybackState = .speaking
            controlBar.update(state: .speaking, progress: handle.progress, isEnabled: isContentEligible)
            if didChange {
                onPlaybackStateChanged?(.speaking)
            }
        case .paused:
            let didChange = currentPlaybackState != .paused
            currentPlaybackState = .paused
            controlBar.update(state: .paused, progress: handle.progress, isEnabled: isContentEligible)
            if didChange {
                onPlaybackStateChanged?(.paused)
            }
        case .finished, .preempted:
            let previousState = currentPlaybackState
            let cleaner = activeCleaner
            activeCleaner = nil
            activeSpokenText = ""
            currentPlaybackState = .idle
            cleaner?.detach(stopPlayback: false)
            controlBar.setPresentedUtteranceID(nil)
            highlighter.clear()
            controlBar.reset(isEnabled: isContentEligible)
            if previousState != .idle {
                onPlaybackStateChanged?(.idle)
            }
        case .failed(let failure):
            let previousState = currentPlaybackState
            let cleaner = activeCleaner
            activeCleaner = nil
            activeSpokenText = ""
            currentPlaybackState = .idle
            cleaner?.detach(stopPlayback: false)
            controlBar.setPresentedUtteranceID(nil)
            highlighter.clear()
            let message = controlBar.loc.s(failure.localizationKey)
            controlBar.showError(message: message, isEnabled: isContentEligible)
            DevTypeAccessibility.announce(message, priority: .high)
            if previousState != .idle {
                onPlaybackStateChanged?(.idle)
            }
        }
    }

    private func handleProgressUpdate(
        _ progress: SpeechSynthesisProgress,
        for handle: SpeechPlaybackHandle
    ) {
        guard activeCleaner?.handle === handle, currentPlaybackState.isActive else { return }
        controlBar.update(state: currentPlaybackState, progress: progress, isEnabled: isContentEligible)
        highlighter.apply(progress: progress, spokenText: activeSpokenText)
    }
}
