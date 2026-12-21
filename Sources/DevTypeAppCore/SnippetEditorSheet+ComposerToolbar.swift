import AppKit
import ExpanderEngine

// MARK: - Reusable Composer Toolbar Container

/// Semantic toolbar container for the snippet editor's Rich Text and Markdown formatting bars.
///
/// Exposes `NSAccessibility.Role.toolbar` with a localized label while keeping child controls
/// individually reachable, and updates its height constraint live when `ThemeEngine` scales text.
final class ComposerToolbarView: NSView, ThemeReactive {
    private let baseHeight: CGFloat
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot
    private(set) lazy var heightConstraint: NSLayoutConstraint = heightAnchor.constraint(equalToConstant: 0)

    init(accessibilityLabel: String, baseHeight: CGFloat = 28) {
        self.baseHeight = baseHeight
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        _ = heightConstraint

        // Labelled toolbar container whose children stay individually reachable.
        dtSetAccessibilityElement(true)
        setAccessibilityRole(NSAccessibility.Role.toolbar)
        setAccessibilityLabel(accessibilityLabel)

        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isHidden: Bool {
        didSet {
            updateHeight(for: lastSnapshot)
        }
    }

    func preferredHeight(for snapshot: ThemeSnapshot) -> CGFloat {
        max(baseHeight, snapshot.scaled(baseHeight))
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        updateHeight(for: snapshot)
    }

    private func updateHeight(for snapshot: ThemeSnapshot) {
        heightConstraint.constant = isHidden ? 0 : preferredHeight(for: snapshot)
    }
}

// MARK: - Native Borderless Toolbar Button

/// Native borderless `NSButton` for stateless Rich Text and Markdown composer actions.
///
/// Scales its SF Symbol `NSImage.SymbolConfiguration` point size with `ThemeSnapshot`,
/// strengthens contrast under macOS Increased Contrast, and uses standard AppKit focus
/// rings and bezel/press cues.
final class ComposerToolbarButton: NSButton, ThemeReactive {
    let symbolName: String
    private let baseSymbolSize: CGFloat
    private let accessibilityLabelText: String
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot
    private(set) var appliedSymbolPointSize: CGFloat = 0

    init(
        symbol: String,
        title: String,
        baseSymbolSize: CGFloat = 11.5,
        target: AnyObject?,
        action: Selector?
    ) {
        self.symbolName = symbol
        self.baseSymbolSize = baseSymbolSize
        self.accessibilityLabelText = title
        super.init(frame: .zero)
        self.title = ""
        self.target = target
        self.action = action
        self.toolTip = title
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        focusRingType = .default
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityRole(NSAccessibility.Role.button)
        setAccessibilityLabel(title)
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        let pointSize = snapshot.scaled(baseSymbolSize)
        appliedSymbolPointSize = pointSize
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        if let symbolImage = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: accessibilityLabelText
        )?.withSymbolConfiguration(config) {
            symbolImage.isTemplate = true
            image = symbolImage
        }
        contentTintColor = snapshot.increaseContrast
            ? DevTypeTheme.textPrimary
            : DevTypeTheme.textSecondary
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: NSSize {
        let width = max(24, lastSnapshot.scaled(24))
        let height = max(20, lastSnapshot.scaled(20))
        return NSSize(width: width, height: height)
    }
}

// MARK: - Rich Text Style Segments

enum RichTextStyleSegment: Int, CaseIterable {
    case bold = 0
    case italic = 1
    case underline = 2

    var symbolName: String {
        switch self {
        case .bold: return "bold"
        case .italic: return "italic"
        case .underline: return "underline"
        }
    }

    var localizationKey: String {
        switch self {
        case .bold: return "editor.richtext.bold"
        case .italic: return "editor.richtext.italic"
        case .underline: return "editor.richtext.underline"
        }
    }
}

// MARK: - Inline Image Alt-Text Accessory

/// Localized `NSOpenPanel` accessory view that lets authors enter custom alt text
/// (VoiceOver description) when inserting an inline Rich Text image.
///
/// Pre-fills from the selected file's name until the user edits the field manually.
@MainActor
final class InlineImageAltTextAccessoryController: NSObject, NSOpenSavePanelDelegate, NSTextFieldDelegate {
    let view: NSView
    let altTextField: NSTextField
    private var hasUserEditedText = false

    init(loc: LocalizationManager = .shared) {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 60))
        container.translatesAutoresizingMaskIntoConstraints = false

        let captionLabel = DevTypeTheme.makeFieldCaption(loc.s("editor.richtext.altText.label"))
        let field = NSTextField()
        field.translatesAutoresizingMaskIntoConstraints = false
        field.dtBindFont(style: .body)
        field.placeholderString = loc.s("editor.richtext.altText.placeholder")
        field.setAccessibilityLabel(loc.s("editor.richtext.altText.label"))
        field.setAccessibilityHelp(loc.s("editor.richtext.altText.help"))

        container.addSubview(captionLabel)
        container.addSubview(field)

        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(greaterThanOrEqualToConstant: 320),

            captionLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            captionLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            captionLabel.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -12),

            field.topAnchor.constraint(equalTo: captionLabel.bottomAnchor, constant: 4),
            field.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            field.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            field.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8)
        ])

        self.view = container
        self.altTextField = field
        super.init()
        field.delegate = self
    }

    var altText: String {
        altTextField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func updateSuggestedAltText(for url: URL?) {
        guard !hasUserEditedText else { return }
        guard let url else {
            altTextField.stringValue = ""
            return
        }
        altTextField.stringValue = Self.suggestedAltText(forFilename: url.lastPathComponent)
    }

    func panelSelectionDidChange(_ sender: Any?) {
        let selectedURL = (sender as? NSOpenPanel)?.url
        updateSuggestedAltText(for: selectedURL)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard (notification.object as? NSTextField) === altTextField else { return }
        hasUserEditedText = !altTextField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Derives a readable default description from an image filename (stripping the extension
    /// and replacing underscores/hyphens with spaces).
    nonisolated static func suggestedAltText(forFilename filename: String) -> String {
        let base = ((filename as NSString).lastPathComponent as NSString).deletingPathExtension
        let cleaned = base
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Resolves the final non-empty `accessibilityDescription` for an embedded inline image,
    /// preferring user-entered alt text and falling back to a localized filename description.
    nonisolated static func resolvedAccessibilityDescription(
        altText: String?,
        filename: String,
        loc: LocalizationManager = .shared
    ) -> String {
        if let trimmed = altText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty {
            return trimmed
        }
        let readableName = suggestedAltText(forFilename: filename)
        if !readableName.isEmpty {
            return loc.s("ax.editor.richtext.imageFallback", readableName)
        }
        return loc.s("ax.editor.richtext.imageGeneric")
    }
}
