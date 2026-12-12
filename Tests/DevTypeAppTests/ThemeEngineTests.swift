import AppKit
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

/// Tests centralized reactive theme propagation (`ThemeEngine`), coalescing, weak-reference
/// subscriber lifecycle, `AdaptivePanelContainer`, reactive controls/tables/windows, and
/// source-contract guardrails against raw numeric fonts or duplicate display-option observers.
@MainActor
final class ThemeEngineTests: XCTestCase {

    override func tearDown() {
        ThemeEngine.shared.resetSimulation()
        super.tearDown()
    }

    // MARK: - Helpers

    private final class SpySubscriber: ThemeReactive {
        var received: [ThemeSnapshot] = []

        func applyTheme(_ snapshot: ThemeSnapshot) {
            received.append(snapshot)
        }
    }

    private func hostInWindow(_ view: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 280),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        view.frame = NSRect(x: 0, y: 0, width: 420, height: 280)
        window.contentView = view
        return window
    }

    private func appCoreSwiftFiles() throws -> [URL] {
        let root = SourceTree.root.appendingPathComponent("Sources/DevTypeAppCore")
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            XCTFail("Could not enumerate Sources/DevTypeAppCore")
            return []
        }
        var results: [URL] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            results.append(url)
        }
        return results.sorted { $0.path < $1.path }
    }

    // MARK: - Coalescing & Broadcast

    func testCoalescingRapidAccessibilityNotificationsBroadcastsOnce() {
        ThemeEngine.shared.resetSimulation()
        let spy = SpySubscriber()
        ThemeEngine.shared.register(spy, applyImmediately: false)

        DevTypeAccessibility.increaseContrastOverride = true
        for _ in 0..<5 {
            NSWorkspace.shared.notificationCenter.post(
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: NSWorkspace.shared
            )
        }
        let deadline = Date(timeIntervalSinceNow: 5)
        repeat {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        } while ThemeEngine.shared.isRefreshPending && Date() < deadline

        XCTAssertEqual(
            spy.received.count,
            1,
            "Rapid accessibilityDisplayOptionsDidChangeNotification posts must coalesce onto a single main-thread pass"
        )
        XCTAssertEqual(spy.received.last?.increaseContrast, true)
    }

    func testTextScaleIsClampedToOnePointFiveTimes() {
        XCTAssertEqual(ThemeSnapshot.maximumTextScale, 1.5)
        XCTAssertEqual(ThemeSnapshot(textScale: 2.5).textScale, 1.5)
        XCTAssertEqual(ThemeSnapshot(textScale: 1.6).textScale, 1.5)
        XCTAssertEqual(ThemeSnapshot(textScale: 1.35).textScale, 1.35)
        XCTAssertEqual(ThemeSnapshot(textScale: 0.5).textScale, 0.85)
        XCTAssertEqual(
            ThemeSnapshot(textScale: 3).font(for: .body).pointSize,
            ThemeSnapshot(textScale: 1.5).font(for: .body).pointSize
        )
    }

    func testCoalescedRefreshRunsWhenScheduledFromInsideAMainQueueBlock() {
        ThemeEngine.shared.resetSimulation()
        let spy = SpySubscriber()
        ThemeEngine.shared.register(spy, applyImmediately: false)
        let finished = expectation(description: "main-queue block finished")

        // The notification can arrive while the main queue is busy running a block that spins
        // a nested run loop. The coalesced refresh must still land, and must not leave the
        // engine stuck so that the next change is dropped too.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                DevTypeAccessibility.increaseContrastOverride = true
                ThemeEngine.shared.scheduleCoalescedRefresh()
                ThemeEngine.shared.scheduleCoalescedRefresh()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                XCTAssertEqual(spy.received.count, 1, "the refresh must run inside a nested run loop")
                XCTAssertEqual(spy.received.last?.increaseContrast, true)

                DevTypeAccessibility.increaseContrastOverride = false
                ThemeEngine.shared.scheduleCoalescedRefresh()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                XCTAssertEqual(spy.received.count, 2, "a later change must not be dropped")
                XCTAssertEqual(spy.received.last?.increaseContrast, false)
                finished.fulfill()
            }
        }
        wait(for: [finished], timeout: 5)
    }

    func testSimulatedSnapshotPropagatesToLabelsControlsTablesAndLockedWindows() {
        let label = DevTypeTheme.makeLabel("Body", style: .body, color: DevTypeTheme.textPrimary)
        let field = NSTextField(string: "Editable")
        field.dtBindFont(style: .footnote, weight: .medium, family: .monospaced)
        let textView = NSTextView()
        textView.dtBindFont(style: .callout, weight: .regular)
        let table = NSTableView()
        table.dtBindRowHeight(base: 44)

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 280),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 280))
        panel.dtLockContentSize(NSSize(width: 420, height: 280))

        let baseLabelSize = label.font?.pointSize ?? 0
        let baseFieldSize = field.font?.pointSize ?? 0
        let baseTextViewSize = textView.font?.pointSize ?? 0
        let baseRowHeight = table.rowHeight
        let baseWindowWidth = panel.contentRect(forFrameRect: panel.frame).width

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(
                textScale: 1.35,
                increaseContrast: true,
                reduceTransparency: true,
                reduceMotion: true,
                differentiateWithoutColor: true
            )
        )

        XCTAssertGreaterThan(label.font?.pointSize ?? 0, baseLabelSize)
        XCTAssertGreaterThan(field.font?.pointSize ?? 0, baseFieldSize)
        XCTAssertGreaterThan(textView.font?.pointSize ?? 0, baseTextViewSize)
        XCTAssertGreaterThan(table.rowHeight, baseRowHeight)
        XCTAssertGreaterThanOrEqual(
            panel.contentRect(forFrameRect: panel.frame).width,
            baseWindowWidth
        )
    }

    func testReactiveControlsRespondToHighContrastAndDifferentiateWithoutColor() {
        let capsule = CapsuleButton(title: "Save", style: .secondary, target: nil, action: nil)
        let iconButton = GlassIconButton(
            symbol: "gearshape",
            accessibilityLabel: "Settings",
            target: nil,
            action: nil
        )
        let splitButton = SplitCapsuleButton(
            title: "Export",
            disclosureTooltip: "More actions",
            target: nil,
            primaryAction: #selector(NSObject.description),
            disclosureAction: #selector(NSObject.description)
        )
        let pill = PillBadgeView(text: "Active", tint: DevTypeTheme.statusGreen, showsDot: true)
        let keyCap = KeyCapView("⌘K")
        let row = RoundedSelectionRowView()
        row.isSelected = true
        let recorder = ShortcutRecorderView(shortcut: .inlineSearchDefault, accessibilityLabel: "Inline search shortcut")

        let stack = NSStackView(views: [capsule, iconButton, splitButton, pill, keyCap, row, recorder])
        let window = hostInWindow(stack)
        window.appearance = NSAppearance(named: .darkAqua)

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(
                textScale: 1.0,
                increaseContrast: false,
                reduceTransparency: false,
                reduceMotion: false,
                differentiateWithoutColor: false
            )
        )
        let normalKeyCapBorder = keyCap.layer?.borderWidth ?? 0
        let normalRecorderHeight = recorder.intrinsicContentSize.height
        XCTAssertFalse(pill.isShowingNonColorGlyph)
        XCTAssertFalse(row.isShowingSelectionIndicatorBar)

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(
                textScale: 1.25,
                increaseContrast: true,
                reduceTransparency: true,
                reduceMotion: true,
                differentiateWithoutColor: true
            )
        )

        XCTAssertTrue(
            pill.isShowingNonColorGlyph,
            "PillBadgeView must show a non-color status glyph when differentiateWithoutColor is enabled"
        )
        XCTAssertTrue(
            row.isShowingSelectionIndicatorBar,
            "RoundedSelectionRowView must show its selection indicator bar under high contrast / differentiateWithoutColor"
        )
        XCTAssertGreaterThan(keyCap.layer?.borderWidth ?? 0, normalKeyCapBorder)
        XCTAssertGreaterThan(recorder.intrinsicContentSize.height, normalRecorderHeight)
        XCTAssertGreaterThan(capsule.intrinsicContentSize.height, 28)
        XCTAssertGreaterThan(iconButton.intrinsicContentSize.height, 26)
        XCTAssertGreaterThan(splitButton.intrinsicContentSize.height, 28)
    }

    func testAdaptivePanelContainerSwitchesSurfaceModesAndPreservesSubviews() {
        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(
                textScale: 1.0,
                increaseContrast: false,
                reduceTransparency: false,
                reduceMotion: false,
                differentiateWithoutColor: false
            )
        )

        let container = AdaptivePanelContainer(cornerRadius: 14, material: .hudWindow)
        let child = DevTypeTheme.makeLabel("HUD", style: .body, color: DevTypeTheme.textPrimary)
        container.contentView.addSubview(child)
        let window = hostInWindow(container)
        window.appearance = NSAppearance(named: .darkAqua)

        let normalBorder = container.layer?.borderWidth ?? 0
        XCTAssertTrue(container.subviews.contains { $0 is NSVisualEffectView })

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(
                textScale: 1.0,
                increaseContrast: true,
                reduceTransparency: true,
                reduceMotion: false,
                differentiateWithoutColor: false
            )
        )

        XCTAssertFalse(container.subviews.contains { $0 is NSVisualEffectView })
        XCTAssertTrue(child.isDescendant(of: container))
        XCTAssertGreaterThan(container.layer?.borderWidth ?? 0, normalBorder)

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(
                textScale: 1.0,
                increaseContrast: false,
                reduceTransparency: false,
                reduceMotion: false,
                differentiateWithoutColor: false
            )
        )

        XCTAssertTrue(container.subviews.contains { $0 is NSVisualEffectView })
        XCTAssertTrue(child.isDescendant(of: container))
    }

    // MARK: - Weak-Reference Memory Safety

    func testThemeReactiveSubscribersDeallocateWithoutManualDeinitCleanup() {
        weak var weakSpy: SpySubscriber?
        weak var weakLabel: NSTextField?
        weak var weakContainer: AdaptivePanelContainer?
        weak var weakCapsule: CapsuleButton?
        weak var weakIcon: GlassIconButton?
        weak var weakSplit: SplitCapsuleButton?
        weak var weakPill: PillBadgeView?
        weak var weakKeyCap: KeyCapView?
        weak var weakRow: RoundedSelectionRowView?
        weak var weakRecorder: ShortcutRecorderView?
        weak var weakField: NSTextField?
        weak var weakTable: NSTableView?

        autoreleasepool {
            let spy = SpySubscriber()
            ThemeEngine.shared.register(spy)
            let label = DevTypeTheme.makeLabel("Transient", style: .body, color: DevTypeTheme.textPrimary)
            let container = AdaptivePanelContainer()
            let capsule = CapsuleButton(title: "OK", style: .primary, target: nil, action: nil)
            let icon = GlassIconButton(symbol: "plus", accessibilityLabel: "Add", target: nil, action: nil)
            let split = SplitCapsuleButton(
                title: "Run",
                disclosureTooltip: "More",
                target: nil,
                primaryAction: #selector(NSObject.description),
                disclosureAction: #selector(NSObject.description)
            )
            let pill = PillBadgeView(text: "OK", tint: DevTypeTheme.statusGreen, showsDot: true)
            let keyCap = KeyCapView("⌘")
            let row = RoundedSelectionRowView()
            let recorder = ShortcutRecorderView(shortcut: nil, accessibilityLabel: "Shortcut")
            let field = NSTextField(string: "Bound")
            field.dtBindFont(style: .body)
            let table = NSTableView()
            table.dtBindRowHeight(base: 36)

            weakSpy = spy
            weakLabel = label
            weakContainer = container
            weakCapsule = capsule
            weakIcon = icon
            weakSplit = split
            weakPill = pill
            weakKeyCap = keyCap
            weakRow = row
            weakRecorder = recorder
            weakField = field
            weakTable = table
        }

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(
                textScale: 1.2,
                increaseContrast: true,
                reduceTransparency: true,
                reduceMotion: true,
                differentiateWithoutColor: true
            )
        )

        XCTAssertNil(weakSpy)
        XCTAssertNil(weakLabel)
        XCTAssertNil(weakContainer)
        XCTAssertNil(weakCapsule)
        XCTAssertNil(weakIcon)
        XCTAssertNil(weakSplit)
        XCTAssertNil(weakPill)
        XCTAssertNil(weakKeyCap)
        XCTAssertNil(weakRow)
        XCTAssertNil(weakRecorder)
        XCTAssertNil(weakField)
        XCTAssertNil(weakTable)
    }

    // MARK: - Source-Contract Guardrails

    func testNoRawNumericNSFontConstructorsOutsideThemeEngine() throws {
        let pattern = try NSRegularExpression(
            pattern: #"\bNSFont(?:\s*\(|\.(?:systemFont|boldSystemFont|monospacedSystemFont|monospacedDigitSystemFont|userFixedPitchFont|labelFont|messageFont|menuFont|titleBarFont|toolTipsFont))"#
        )
        var violations: [String] = []
        for url in try appCoreSwiftFiles() where url.lastPathComponent != "ThemeEngine.swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if pattern.firstMatch(in: text, range: range) != nil {
                violations.append(url.lastPathComponent)
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            "Raw NSFont constructors are forbidden outside ThemeEngine.swift; found in: \(violations.joined(separator: ", "))"
        )
    }

    func testNoNumericDevTypeThemeFontOrMonoCallsInDevTypeAppCore() throws {
        let pattern = try NSRegularExpression(
            pattern: #"DevTypeTheme\.(?:font|mono)\(\s*[0-9]"#
        )
        var violations: [String] = []
        for url in try appCoreSwiftFiles() {
            let text = try String(contentsOf: url, encoding: .utf8)
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if pattern.firstMatch(in: text, range: range) != nil {
                violations.append(url.lastPathComponent)
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            "Numeric DevTypeTheme.font/mono calls are forbidden; use DevTypeTextStyle instead. Found in: \(violations.joined(separator: ", "))"
        )
    }

    func testSingleCentralizedDisplayOptionsObserverInThemeEngine() throws {
        var violations: [String] = []
        for url in try appCoreSwiftFiles() where url.lastPathComponent != "ThemeEngine.swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains("accessibilityDisplayOptionsDidChangeNotification")
                || text.contains("observeDisplayOptions") {
                violations.append(url.lastPathComponent)
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            "Only ThemeEngine.swift may observe accessibilityDisplayOptionsDidChangeNotification; found in: \(violations.joined(separator: ", "))"
        )
    }

    func testNoFixedTableRowHeightAssignmentsOutsideThemeEngine() throws {
        let pattern = try NSRegularExpression(pattern: #"\.rowHeight\s*="#)
        var violations: [String] = []
        for url in try appCoreSwiftFiles() where url.lastPathComponent != "ThemeEngine.swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if pattern.firstMatch(in: text, range: range) != nil {
                violations.append(url.lastPathComponent)
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            "Fixed NSTableView.rowHeight assignments are forbidden; use dtBindRowHeight. Found in: \(violations.joined(separator: ", "))"
        )
    }

    func testFloatingPanelsUseAdaptivePanelContainer() throws {
        for file in [
            "Sources/DevTypeAppCore/ActivityStatusHUDPanel.swift",
            "Sources/DevTypeAppCore/InlineSearchPanel.swift",
            "Sources/DevTypeAppCore/VoiceHUDPanel.swift"
        ] {
            let source = try SourceTree.text(file)
            XCTAssertTrue(
                source.contains("AdaptivePanelContainer("),
                "\(file) must use shared AdaptivePanelContainer for theme- and appearance-reactive chrome"
            )
        }
    }

    func testLiquidGlassAndKVCTrampolineAreCentralizedInAdaptivePanelContainer() throws {
        var violations: [String] = []
        for url in try appCoreSwiftFiles() where url.lastPathComponent != "AdaptivePanelContainer.swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains("NSGlassEffectView") || text.contains("DTSetValueForKeyCatching") {
                violations.append(url.lastPathComponent)
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            "Only AdaptivePanelContainer.swift may reference NSGlassEffectView or DTSetValueForKeyCatching; found in: \(violations.joined(separator: ", "))"
        )

        let coordinatorSource = try SourceTree.text("Sources/DevTypeAppCore/AdaptivePanelContainer.swift")
        XCTAssertTrue(coordinatorSource.contains("NSGlassEffectView"))
        XCTAssertTrue(coordinatorSource.contains("DTSetValueForKeyCatching"))
    }
}
