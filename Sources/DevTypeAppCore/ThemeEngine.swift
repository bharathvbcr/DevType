import AppKit
import ExpanderEngine
import ObjectiveC

// MARK: - Semantic Typography

/// Semantic typography scale used across DevType's UI.
///
/// Every view and control binds to a `DevTypeTextStyle` rather than passing raw point sizes,
/// so changing macOS Text Size or applying a simulated `ThemeSnapshot` reflows every open
/// window, table, and floating panel live.
enum DevTypeTextStyle: Hashable, Sendable, CaseIterable {
    case largeTitle
    case title
    case title3
    case headline
    case subheadline
    case body
    case callout
    case footnote
    case caption
    case caption2
    case micro
    case tiny

    /// Base point size at 1.0× system text scale.
    var basePointSize: CGFloat {
        switch self {
        case .largeTitle: return 20
        case .title: return 18
        case .title3: return 16
        case .headline: return 15
        case .subheadline: return 14
        case .body: return 13
        case .callout: return 12.5
        case .footnote: return 12
        case .caption: return 11.5
        case .caption2: return 11
        case .micro: return 10.5
        case .tiny: return 10
        }
    }
}

/// Font design family paired with a `DevTypeTextStyle`.
enum DevTypeFontFamily: Hashable, Sendable {
    case system
    case monospaced
    case monospacedDigit
}

// MARK: - Theme Snapshot

/// Immutable snapshot of all accessibility display options and typography scaling
/// published atomically by `ThemeEngine`.
struct ThemeSnapshot: Equatable, Sendable {
    static let defaultBodyPointSize: CGFloat = 13
    /// Upper bound on the system text-size multiplier. DevType's floating panels, popovers and
    /// sheets have fixed declared sizes; past 1.5x their labels and controls no longer fit.
    static let maximumTextScale: CGFloat = 1.5

    let textScale: CGFloat
    let increaseContrast: Bool
    let reduceTransparency: Bool
    let reduceMotion: Bool
    let differentiateWithoutColor: Bool

    init(
        textScale: CGFloat = 1.0,
        increaseContrast: Bool = false,
        reduceTransparency: Bool = false,
        reduceMotion: Bool = false,
        differentiateWithoutColor: Bool = false
    ) {
        self.textScale = min(max(textScale, 0.85), ThemeSnapshot.maximumTextScale)
        self.increaseContrast = increaseContrast
        self.reduceTransparency = reduceTransparency
        self.reduceMotion = reduceMotion
        self.differentiateWithoutColor = differentiateWithoutColor
    }

    /// Captures the live macOS display preferences and text size, with DevType's own
    /// accessibility preferences layered on top.
    static func currentFromSystem() -> ThemeSnapshot {
        let preferredBody = NSFont.preferredFont(forTextStyle: .body).pointSize
        let systemScale = preferredBody > 0 ? preferredBody / defaultBodyPointSize : 1.0
        let chosenScale = AccessibilityDisplayPreferences.textScale.map { CGFloat($0) }
        let scale = DevTypeAccessibility.textScaleOverride ?? chosenScale ?? systemScale
        return ThemeSnapshot(
            textScale: scale,
            increaseContrast: DevTypeAccessibility.increaseContrast,
            reduceTransparency: DevTypeAccessibility.reduceTransparency,
            reduceMotion: DevTypeAccessibility.reduceMotion,
            differentiateWithoutColor: DevTypeAccessibility.differentiateWithoutColor
        )
    }

    /// Resolves a scaled `NSFont` for the given semantic text style, weight, and family.
    ///
    /// This is the sole constructor in `DevTypeAppCore` allowed to instantiate raw `NSFont`
    /// system/monospaced fonts.
    func font(
        for style: DevTypeTextStyle,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) -> NSFont {
        let pointSize = (style.basePointSize * textScale * 2).rounded() / 2
        switch family {
        case .system:
            return NSFont.systemFont(ofSize: pointSize, weight: weight)
        case .monospaced:
            return NSFont.monospacedSystemFont(ofSize: pointSize, weight: weight)
        case .monospacedDigit:
            return NSFont.monospacedDigitSystemFont(ofSize: pointSize, weight: weight)
        }
    }

    /// Standard border width for cards, badges, and controls.
    var borderWidth: CGFloat {
        increaseContrast ? 1.5 : 1.0
    }

    /// Emphasized border width for selected rows, primary buttons, and active focus states.
    var strongBorderWidth: CGFloat {
        increaseContrast ? 2.0 : 1.0
    }

    /// Scales a base layout metric proportionally with `textScale`.
    func scaled(_ base: CGFloat) -> CGFloat {
        ceil(base * textScale)
    }

    /// Minimum height for capsule buttons, shortcut recorders, and single-line controls.
    var controlHeight: CGFloat {
        max(26, scaled(26))
    }

    /// Computes a scaled table row height from a base 1.0× height.
    func rowHeight(base: CGFloat) -> CGFloat {
        max(base, scaled(base))
    }
}

// MARK: - Reactive Protocol

/// Implemented by views, controls, tables, panels, and controllers that update live
/// whenever `ThemeEngine` publishes a new `ThemeSnapshot`.
///
/// Subscribers are stored weakly by `ThemeEngine`, so no manual `deinit` observer cleanup
/// is required.
@MainActor
protocol ThemeReactive: AnyObject {
    func applyTheme(_ snapshot: ThemeSnapshot)
}

// MARK: - Centralized Theme Engine

/// Single `@MainActor` owner of macOS display-option and text-size observation.
///
/// Rapid `NSWorkspace.accessibilityDisplayOptionsDidChangeNotification` bursts are coalesced
/// onto a single main-thread pass so open windows, tables, and floating panels reflow
/// atomically without flicker.
@MainActor
final class ThemeEngine {
    static let shared = ThemeEngine()

    private struct WeakSubscriber {
        weak var value: (any ThemeReactive)?
    }

    private static let snapshotLock = NSLock()
    /// Guarded by `snapshotLock`; read off the main actor by `currentSnapshot`.
    private nonisolated(unsafe) static var mirroredSnapshot: ThemeSnapshot = ThemeSnapshot.currentFromSystem()

    /// Thread-safe read of the active snapshot for non-isolated helpers such as
    /// `DevTypeTheme.font(_:_:)`.
    nonisolated static var currentSnapshot: ThemeSnapshot {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return mirroredSnapshot
    }

    private(set) var snapshot: ThemeSnapshot
    private var simulatedSnapshot: ThemeSnapshot?
    private var subscribers: [WeakSubscriber] = []
    private var workspaceObserver: NSObjectProtocol?
    private var preferenceObserver: NSObjectProtocol?
    private var coalescePending = false

    /// True between a display-options notification and the coalesced refresh that answers it.
    var isRefreshPending: Bool { coalescePending }

    private init() {
        let initial = ThemeSnapshot.currentFromSystem()
        self.snapshot = initial
        Self.updateMirror(initial)
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleCoalescedRefresh()
            }
        }
        // DevType's own text size and display switches. Applied at once, not coalesced: the user
        // is looking at the control they just changed.
        preferenceObserver = NotificationCenter.default.addObserver(
            forName: AccessibilityDisplayPreferences.displayDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.refreshFromSystem() }
            } else {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.refreshFromSystem() }
                }
            }
        }
    }

    private static func updateMirror(_ newValue: ThemeSnapshot) {
        snapshotLock.lock()
        mirroredSnapshot = newValue
        snapshotLock.unlock()
    }

    /// Registers a weak subscriber and optionally delivers the current `ThemeSnapshot` immediately.
    func register(_ subscriber: any ThemeReactive, applyImmediately: Bool = true) {
        compactSubscribers()
        if !subscribers.contains(where: { $0.value === subscriber }) {
            subscribers.append(WeakSubscriber(value: subscriber))
        }
        if applyImmediately {
            subscriber.applyTheme(snapshot)
        }
    }

    /// Explicitly removes a subscriber (optional; deallocated subscribers are pruned automatically).
    func unregister(_ subscriber: any ThemeReactive) {
        subscribers.removeAll { $0.value == nil || $0.value === subscriber }
    }

    /// Live count of currently retained subscribers (compacts nil references first).
    var subscriberCount: Int {
        compactSubscribers()
        return subscribers.count
    }

    /// Coalesces rapid system notifications onto one main-thread broadcast pass.
    func scheduleCoalescedRefresh() {
        guard !coalescePending else { return }
        coalescePending = true
        // A zero-delay run-loop timer in the common modes, not `DispatchQueue.main.async`.
        // A main-queue block cannot start while the main queue is already running one, so a
        // change posted from inside a main-queue block that then spins a nested run loop (a
        // modal session, an async-dispatched UI task, XCTest after an async test) never ran
        // the refresh; `coalescePending` stayed true and every later display-option change
        // was dropped for the life of the process. A timer fires on any spin of the main run
        // loop, nested or not, and still collapses a burst of notifications into one pass.
        let timer = Timer(timeInterval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.coalescePending = false
                self.refreshFromSystem()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Re-reads system display options immediately and broadcasts to all live subscribers.
    func refreshFromSystem() {
        let next = simulatedSnapshot ?? ThemeSnapshot.currentFromSystem()
        publish(next)
    }

    /// Installs a simulated `ThemeSnapshot` (used by tests) and broadcasts synchronously
    /// to every registered view, control, table, and panel.
    func applySimulatedSnapshot(_ simulated: ThemeSnapshot) {
        simulatedSnapshot = simulated
        DevTypeAccessibility.textScaleOverride = simulated.textScale
        DevTypeAccessibility.increaseContrastOverride = simulated.increaseContrast
        DevTypeAccessibility.reduceTransparencyOverride = simulated.reduceTransparency
        DevTypeAccessibility.reduceMotionOverride = simulated.reduceMotion
        DevTypeAccessibility.differentiateWithoutColorOverride = simulated.differentiateWithoutColor
        publish(simulated)
    }

    /// Clears any active simulated snapshot and restores live system preferences.
    func resetSimulation() {
        simulatedSnapshot = nil
        DevTypeAccessibility.textScaleOverride = nil
        DevTypeAccessibility.increaseContrastOverride = nil
        DevTypeAccessibility.reduceTransparencyOverride = nil
        DevTypeAccessibility.reduceMotionOverride = nil
        DevTypeAccessibility.differentiateWithoutColorOverride = nil
        publish(ThemeSnapshot.currentFromSystem())
    }

    private func publish(_ newSnapshot: ThemeSnapshot) {
        snapshot = newSnapshot
        Self.updateMirror(newSnapshot)
        compactSubscribers()
        let active = subscribers.compactMap(\.value)
        for subscriber in active {
            subscriber.applyTheme(newSnapshot)
        }
    }

    private func compactSubscribers() {
        subscribers.removeAll { $0.value == nil }
    }
}

// MARK: - Theme-Aware Label

/// `NSTextField` label bound to a semantic `DevTypeTextStyle` that re-evaluates its font
/// live whenever `ThemeEngine` publishes a new `ThemeSnapshot`.
final class ThemedLabel: NSTextField, ThemeReactive {
    private var textStyle: DevTypeTextStyle
    private var fontWeight: NSFont.Weight
    private var fontFamily: DevTypeFontFamily

    init(
        text: String,
        style: DevTypeTextStyle,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system,
        color: NSColor,
        wrapping: Bool = false
    ) {
        self.textStyle = style
        self.fontWeight = weight
        self.fontFamily = family
        super.init(frame: .zero)
        isEditable = false
        isSelectable = false
        isBezeled = false
        drawsBackground = false
        stringValue = text
        textColor = color
        if wrapping {
            usesSingleLineMode = false
            lineBreakMode = .byWordWrapping
            cell?.wraps = true
            cell?.isScrollable = false
            setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        } else {
            usesSingleLineMode = true
            lineBreakMode = .byClipping
            cell?.wraps = false
            cell?.isScrollable = true
        }
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setTextStyle(
        _ style: DevTypeTextStyle,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) {
        textStyle = style
        fontWeight = weight
        fontFamily = family
        applyTheme(ThemeEngine.shared.snapshot)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        font = snapshot.font(for: textStyle, weight: fontWeight, family: fontFamily)
        invalidateIntrinsicContentSize()
    }
}

// MARK: - Theme-Aware Text Field

/// Editable `NSTextField` bound to a semantic `DevTypeTextStyle` that scales its font,
/// attributed placeholder, and intrinsic minimum height live on `ThemeEngine` broadcasts
/// without relying on unscaled fixed height constraints.
class ThemedTextField: NSTextField, ThemeReactive {
    private var textStyle: DevTypeTextStyle
    private var fontWeight: NSFont.Weight
    private var fontFamily: DevTypeFontFamily
    private var baseMinimumHeight: CGFloat?
    private var lastSnapshot: ThemeSnapshot

    private var themedPlaceholderText: String?
    private var themedPlaceholderStyle: DevTypeTextStyle?
    private var themedPlaceholderWeight: NSFont.Weight?
    private var themedPlaceholderColor: NSColor?

    init(
        style: DevTypeTextStyle = .body,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system,
        minimumHeight: CGFloat? = nil
    ) {
        self.textStyle = style
        self.fontWeight = weight
        self.fontFamily = family
        self.baseMinimumHeight = minimumHeight
        self.lastSnapshot = ThemeEngine.shared.snapshot
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.required, for: .vertical)
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setTextStyle(
        _ style: DevTypeTextStyle,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) {
        textStyle = style
        fontWeight = weight
        fontFamily = family
        applyTheme(ThemeEngine.shared.snapshot)
    }

    func setMinimumHeight(_ height: CGFloat?) {
        baseMinimumHeight = height
        invalidateIntrinsicContentSize()
    }

    /// Installs a theme-reactive attributed placeholder whose font re-scales on every
    /// `ThemeEngine` broadcast. Pass `style`/`weight` only when the placeholder should differ
    /// from the field's own text style.
    func setThemedPlaceholder(
        _ text: String,
        style: DevTypeTextStyle? = nil,
        weight: NSFont.Weight? = nil,
        color: NSColor = DevTypeTheme.textTertiary
    ) {
        themedPlaceholderText = text
        themedPlaceholderStyle = style
        themedPlaceholderWeight = weight
        themedPlaceholderColor = color
        refreshThemedPlaceholder(using: lastSnapshot)
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        let resolvedFont = font ?? lastSnapshot.font(for: textStyle, weight: fontWeight, family: fontFamily)
        let lineHeight = ceil(("Xg" as NSString).size(withAttributes: [.font: resolvedFont]).height)
        let verticalPadding: CGFloat = isBezeled ? 6 : 4
        let scaledMinimum = baseMinimumHeight.map { lastSnapshot.scaled($0) } ?? 0
        let height = max(base.height, scaledMinimum, lineHeight + verticalPadding)
        return NSSize(width: base.width, height: height)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        font = snapshot.font(for: textStyle, weight: fontWeight, family: fontFamily)
        refreshThemedPlaceholder(using: snapshot)
        invalidateIntrinsicContentSize()
    }

    private func refreshThemedPlaceholder(using snapshot: ThemeSnapshot) {
        guard let text = themedPlaceholderText else { return }
        let placeholderStyle = themedPlaceholderStyle ?? textStyle
        let placeholderWeight = themedPlaceholderWeight ?? fontWeight
        let placeholderColor = themedPlaceholderColor ?? DevTypeTheme.textTertiary
        placeholderAttributedString = NSAttributedString(
            string: text,
            attributes: [
                .foregroundColor: placeholderColor,
                .font: snapshot.font(for: placeholderStyle, weight: placeholderWeight, family: fontFamily)
            ]
        )
    }
}

// MARK: - Theme-Aware Text View

/// `FormMultilineTextView` bound to a semantic `DevTypeTextStyle`, weight, and `DevTypeFontFamily`
/// that rescales its font live whenever `ThemeEngine` publishes a new `ThemeSnapshot`
/// without recording undo actions or clearing temporary layout-manager attributes.
class ThemedTextView: FormMultilineTextView, ThemeReactive {
    private var textStyle: DevTypeTextStyle = .body
    private var fontWeight: NSFont.Weight = .regular
    private var fontFamily: DevTypeFontFamily = .system

    // No designated initializer is overridden: Swift then inherits NSTextView's convenience
    // `init(frame:)`, which builds the text system. Overriding `init(frame:textContainer:)`
    // hides it ("missing argument for parameter 'textContainer'"), so registration with
    // `ThemeEngine` happens here instead.
    convenience init(
        style: DevTypeTextStyle = .body,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) {
        self.init(frame: .zero)
        ThemeEngine.shared.register(self)
        setTextStyle(style, weight: weight, family: family)
    }

    func setTextStyle(
        _ style: DevTypeTextStyle,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) {
        textStyle = style
        fontWeight = weight
        fontFamily = family
        applyTheme(ThemeEngine.shared.snapshot)
    }

    /// While `true`, theme broadcasts leave `font` alone: assigning `font` restyles every run, which
    /// would flatten an attributed (RTFD) document's own fonts and dirty its draft. Turning it back
    /// off re-applies the current theme font.
    var preservesAttributedFonts = false {
        didSet {
            guard oldValue != preservesAttributedFonts, !preservesAttributedFonts else { return }
            applyTheme(ThemeEngine.shared.snapshot)
        }
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        guard !preservesAttributedFonts else { return }
        let resolvedFont = snapshot.font(for: textStyle, weight: fontWeight, family: fontFamily)
        guard font != resolvedFont else { return }
        let activeUndoManager = undoManager
        activeUndoManager?.disableUndoRegistration()
        defer { activeUndoManager?.enableUndoRegistration() }
        font = resolvedFont
    }
}

/// Editable `NSSecureTextField` bound to a semantic `DevTypeTextStyle` that scales its font,
/// attributed placeholder, and intrinsic minimum height live on `ThemeEngine` broadcasts
/// without relying on unscaled fixed height constraints.
///
/// Preserves all `NSSecureTextField` security guarantees: never logs, never reads `stringValue`
/// during layout measurement, and never exposes plaintext values in accessibility attributes.
class ThemedSecureTextField: NSSecureTextField, ThemeReactive {
    private var textStyle: DevTypeTextStyle
    private var fontWeight: NSFont.Weight
    private var fontFamily: DevTypeFontFamily
    private var baseMinimumHeight: CGFloat?
    private var lastSnapshot: ThemeSnapshot

    private var themedPlaceholderText: String?
    private var themedPlaceholderStyle: DevTypeTextStyle?
    private var themedPlaceholderWeight: NSFont.Weight?
    private var themedPlaceholderColor: NSColor?

    init(
        style: DevTypeTextStyle = .body,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system,
        minimumHeight: CGFloat? = nil
    ) {
        self.textStyle = style
        self.fontWeight = weight
        self.fontFamily = family
        self.baseMinimumHeight = minimumHeight
        self.lastSnapshot = ThemeEngine.shared.snapshot
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.required, for: .vertical)
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setTextStyle(
        _ style: DevTypeTextStyle,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) {
        textStyle = style
        fontWeight = weight
        fontFamily = family
        applyTheme(ThemeEngine.shared.snapshot)
    }

    func setMinimumHeight(_ height: CGFloat?) {
        baseMinimumHeight = height
        invalidateIntrinsicContentSize()
    }

    /// Installs a theme-reactive attributed placeholder whose font re-scales on every
    /// `ThemeEngine` broadcast. Pass `style`/`weight` only when the placeholder should differ
    /// from the field's own text style.
    func setThemedPlaceholder(
        _ text: String,
        style: DevTypeTextStyle? = nil,
        weight: NSFont.Weight? = nil,
        color: NSColor = DevTypeTheme.textTertiary
    ) {
        themedPlaceholderText = text
        themedPlaceholderStyle = style
        themedPlaceholderWeight = weight
        themedPlaceholderColor = color
        refreshThemedPlaceholder(using: lastSnapshot)
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        let resolvedFont = font ?? lastSnapshot.font(for: textStyle, weight: fontWeight, family: fontFamily)
        let lineHeight = ceil(("Xg" as NSString).size(withAttributes: [.font: resolvedFont]).height)
        let verticalPadding: CGFloat = isBezeled ? 6 : 4
        let scaledMinimum = baseMinimumHeight.map { lastSnapshot.scaled($0) } ?? 0
        let height = max(base.height, scaledMinimum, lineHeight + verticalPadding)
        return NSSize(width: base.width, height: height)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        font = snapshot.font(for: textStyle, weight: fontWeight, family: fontFamily)
        refreshThemedPlaceholder(using: snapshot)
        invalidateIntrinsicContentSize()
    }

    private func refreshThemedPlaceholder(using snapshot: ThemeSnapshot) {
        guard let text = themedPlaceholderText else { return }
        let placeholderStyle = themedPlaceholderStyle ?? textStyle
        let placeholderWeight = themedPlaceholderWeight ?? fontWeight
        let placeholderColor = themedPlaceholderColor ?? DevTypeTheme.textTertiary
        placeholderAttributedString = NSAttributedString(
            string: text,
            attributes: [
                .foregroundColor: placeholderColor,
                .font: snapshot.font(for: placeholderStyle, weight: placeholderWeight, family: fontFamily)
            ]
        )
    }
}

// MARK: - Weak Associated Bindings for Controls, Text Views, and Tables

private var dtControlFontBindingKey: UInt8 = 0
private var dtTextViewFontBindingKey: UInt8 = 0
private var dtTableRowHeightBindingKey: UInt8 = 0
private var dtHeightBindingKey: UInt8 = 0
private var dtWidthBindingKey: UInt8 = 0
private var dtMinWidthBindingKey: UInt8 = 0
private var dtMaxWidthBindingKey: UInt8 = 0
private var dtProgressBindingKey: UInt8 = 0

@MainActor
private final class ControlFontThemeBinding: ThemeReactive {
    private weak var control: NSControl?
    private let style: DevTypeTextStyle
    private let weight: NSFont.Weight
    private let family: DevTypeFontFamily

    init(
        control: NSControl,
        style: DevTypeTextStyle,
        weight: NSFont.Weight,
        family: DevTypeFontFamily
    ) {
        self.control = control
        self.style = style
        self.weight = weight
        self.family = family
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        guard let control else { return }
        control.font = snapshot.font(for: style, weight: weight, family: family)
        control.invalidateIntrinsicContentSize()
    }
}

@MainActor
private final class TextViewFontThemeBinding: ThemeReactive {
    private weak var textView: NSTextView?
    private let style: DevTypeTextStyle
    private let weight: NSFont.Weight
    private let family: DevTypeFontFamily

    init(
        textView: NSTextView,
        style: DevTypeTextStyle,
        weight: NSFont.Weight,
        family: DevTypeFontFamily
    ) {
        self.textView = textView
        self.style = style
        self.weight = weight
        self.family = family
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        guard let textView else { return }
        textView.font = snapshot.font(for: style, weight: weight, family: family)
    }
}

@MainActor
private final class ScaledConstraintThemeBinding: ThemeReactive {
    private weak var constraint: NSLayoutConstraint?
    private let base: CGFloat

    init(constraint: NSLayoutConstraint, base: CGFloat) {
        self.constraint = constraint
        self.base = base
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        constraint?.constant = snapshot.scaled(base)
    }
}

@MainActor
private final class TableRowHeightThemeBinding: ThemeReactive {
    private weak var tableView: NSTableView?
    private let heightProvider: (ThemeSnapshot) -> CGFloat

    init(tableView: NSTableView, heightProvider: @escaping (ThemeSnapshot) -> CGFloat) {
        self.tableView = tableView
        self.heightProvider = heightProvider
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        guard let tableView else { return }
        let updated = heightProvider(snapshot)
        tableView.rowHeight = updated
        let count = tableView.numberOfRows
        if count > 0 {
            tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<count))
        }
        tableView.needsLayout = true
    }
}

@MainActor
private final class IndeterminateProgressThemeBinding: ThemeReactive {
    private weak var indicator: NSProgressIndicator?
    var isRunning: Bool
    private(set) var isAnimating = false

    init(indicator: NSProgressIndicator, isRunning: Bool) {
        self.indicator = indicator
        self.isRunning = isRunning
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        guard let indicator else { return }
        let shouldAnimate = isRunning && !snapshot.reduceMotion && !DevTypeAccessibility.reduceMotion
        if shouldAnimate {
            indicator.startAnimation(nil)
            isAnimating = true
        } else {
            indicator.stopAnimation(nil)
            isAnimating = false
        }
    }
}

extension NSControl {
    /// Binds this control's `font` to a semantic `DevTypeTextStyle` so it updates live
    /// on `ThemeEngine` broadcasts without retaining the control.
    func dtBindFont(
        style: DevTypeTextStyle,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) {
        MainActor.assumeIsolated {
            if let themedField = self as? ThemedTextField {
                themedField.setTextStyle(style, weight: weight, family: family)
                return
            }
            if let themedSecureField = self as? ThemedSecureTextField {
                themedSecureField.setTextStyle(style, weight: weight, family: family)
                return
            }
            let binding = ControlFontThemeBinding(
                control: self,
                style: style,
                weight: weight,
                family: family
            )
            objc_setAssociatedObject(
                self,
                &dtControlFontBindingKey,
                binding,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
            ThemeEngine.shared.register(binding)
        }
    }
}

extension NSTextView {
    /// Binds this text view's `font` to a semantic `DevTypeTextStyle` so it updates live
    /// on `ThemeEngine` broadcasts without retaining the text view.
    func dtBindFont(
        style: DevTypeTextStyle,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) {
        MainActor.assumeIsolated {
            if let themedTextView = self as? ThemedTextView {
                themedTextView.setTextStyle(style, weight: weight, family: family)
                return
            }
            let binding = TextViewFontThemeBinding(
                textView: self,
                style: style,
                weight: weight,
                family: family
            )
            objc_setAssociatedObject(
                self,
                &dtTextViewFontBindingKey,
                binding,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
            ThemeEngine.shared.register(binding)
        }
    }
}

extension NSView {
    /// Activates a height constraint of `base` points at 1.0× that scales live with
    /// `ThemeSnapshot.textScale`, for fixed-height chrome such as toolbars and playback bars
    /// whose content grows with text size. Returns the constraint so callers can adjust its
    /// priority; the view keeps the binding alive.
    @discardableResult
    func dtBindHeight(base: CGFloat) -> NSLayoutConstraint {
        MainActor.assumeIsolated {
            let constraint = heightAnchor.constraint(
                equalToConstant: ThemeEngine.shared.snapshot.scaled(base)
            )
            constraint.isActive = true
            let binding = ScaledConstraintThemeBinding(constraint: constraint, base: base)
            objc_setAssociatedObject(self, &dtHeightBindingKey, binding, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            ThemeEngine.shared.register(binding)
            return constraint
        }
    }

    /// Activates a width constraint of `base` points at 1.0× that scales live with
    /// `ThemeSnapshot.textScale`, for sidebars and fixed columns whose content grows
    /// with text size. Returns the constraint so callers can adjust its priority; the
    /// view keeps the binding alive.
    @discardableResult
    func dtBindWidth(base: CGFloat) -> NSLayoutConstraint {
        MainActor.assumeIsolated {
            let constraint = widthAnchor.constraint(
                equalToConstant: ThemeEngine.shared.snapshot.scaled(base)
            )
            constraint.isActive = true
            let binding = ScaledConstraintThemeBinding(constraint: constraint, base: base)
            objc_setAssociatedObject(self, &dtWidthBindingKey, binding, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            ThemeEngine.shared.register(binding)
            return constraint
        }
    }

    /// Activates a minimum width constraint of `base` points at 1.0× that scales live with
    /// `ThemeSnapshot.textScale`, for aligned value readouts and metadata columns that must
    /// expand uniformly without clipping. Returns the constraint so callers can adjust its
    /// priority; the view keeps the binding alive.
    @discardableResult
    func dtBindMinWidth(base: CGFloat) -> NSLayoutConstraint {
        MainActor.assumeIsolated {
            let constraint = widthAnchor.constraint(
                greaterThanOrEqualToConstant: ThemeEngine.shared.snapshot.scaled(base)
            )
            constraint.isActive = true
            let binding = ScaledConstraintThemeBinding(constraint: constraint, base: base)
            objc_setAssociatedObject(self, &dtMinWidthBindingKey, binding, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            ThemeEngine.shared.register(binding)
            return constraint
        }
    }

    /// Activates a maximum width constraint of `base` points at 1.0× that scales live with
    /// `ThemeSnapshot.textScale`, for wrapping text whose line limit was chosen at 1.0×.
    @discardableResult
    func dtBindMaxWidth(base: CGFloat) -> NSLayoutConstraint {
        MainActor.assumeIsolated {
            let constraint = widthAnchor.constraint(
                lessThanOrEqualToConstant: ThemeEngine.shared.snapshot.scaled(base)
            )
            constraint.isActive = true
            let binding = ScaledConstraintThemeBinding(constraint: constraint, base: base)
            objc_setAssociatedObject(self, &dtMaxWidthBindingKey, binding, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            ThemeEngine.shared.register(binding)
            return constraint
        }
    }
}

extension NSTableView {
    /// Binds this table view's `rowHeight` to a base 1.0× height that scales live with
    /// `ThemeSnapshot.textScale` on every theme broadcast.
    func dtBindRowHeight(base: CGFloat) {
        dtBindRowHeight { snapshot in
            snapshot.rowHeight(base: base)
        }
    }

    /// Binds this table view's `rowHeight` to a dynamic `ThemeSnapshot` closure so rows
    /// expand live when text size or density changes.
    func dtBindRowHeight(_ provider: @escaping (ThemeSnapshot) -> CGFloat) {
        MainActor.assumeIsolated {
            let binding = TableRowHeightThemeBinding(tableView: self, heightProvider: provider)
            objc_setAssociatedObject(
                self,
                &dtTableRowHeightBindingKey,
                binding,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
            ThemeEngine.shared.register(binding)
        }
    }
}

extension NSProgressIndicator {
    /// Binds an indeterminate progress indicator's animation state to `ThemeEngine`,
    /// suppressing animation whenever Reduce Motion is active (both on start and across
    /// live `ThemeSnapshot.reduceMotion` changes) without retaining the indicator.
    func dtBindIndeterminateProgress(isRunning: Bool) {
        MainActor.assumeIsolated {
            if let existing = objc_getAssociatedObject(
                self,
                &dtProgressBindingKey
            ) as? IndeterminateProgressThemeBinding {
                existing.isRunning = isRunning
                existing.applyTheme(ThemeEngine.shared.snapshot)
                return
            }
            let binding = IndeterminateProgressThemeBinding(
                indicator: self,
                isRunning: isRunning
            )
            objc_setAssociatedObject(
                self,
                &dtProgressBindingKey,
                binding,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
            ThemeEngine.shared.register(binding)
        }
    }

    /// Exposes whether the `ThemeEngine` binding is currently driving spinner animation.
    var dtIsIndeterminateAnimatingForTesting: Bool {
        MainActor.assumeIsolated {
            (objc_getAssociatedObject(
                self,
                &dtProgressBindingKey
            ) as? IndeterminateProgressThemeBinding)?.isAnimating ?? false
        }
    }
}
