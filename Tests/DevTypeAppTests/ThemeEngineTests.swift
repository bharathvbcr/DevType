import AppKit
@testable import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

/// Tests centralized reactive theme propagation (`ThemeEngine`), coalescing, weak-reference
/// subscriber lifecycle, `AdaptivePanelContainer`, reactive controls/tables/windows, and
/// source-contract guardrails against raw numeric fonts or duplicate display-option observers.
@MainActor
final class ThemeEngineTests: XCTestCase {

    override func tearDown() {
        WindowContentSizeLock.visibleFrameOverride = nil
        GroupEditorSheet.dismiss()
        SnippetAppScopeSheet.dismiss()
        ToastPanel.dismiss()
        AIPreviewPanel.close()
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
        XCTAssertEqual(ThemeSnapshot(textScale: 2.0).textScale, 1.5)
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
        // Each nested spin runs until the refresh it waits for has landed, bounded by a deadline,
        // never for a fixed slice: a zero-delay run-loop timer is not guaranteed to fire within
        // any particular number of milliseconds (late in a full run they fired 2–81 ms after
        // being scheduled), and a fixed 50 ms spin then ended before the first refresh, which
        // landed in the second spin, after the override had been flipped back. Every spin still
        // happens inside the main-queue block, so a refresh that can only run once that block
        // returns (the `DispatchQueue.main.async` this replaced) still never lands here.
        func spinNestedRunLoop(until condition: () -> Bool) {
            let deadline = Date(timeIntervalSinceNow: 2)
            while !condition(), Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
        }

        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                DevTypeAccessibility.increaseContrastOverride = true
                ThemeEngine.shared.scheduleCoalescedRefresh()
                ThemeEngine.shared.scheduleCoalescedRefresh()
                spinNestedRunLoop { !spy.received.isEmpty }
                XCTAssertEqual(spy.received.count, 1, "the refresh must run inside a nested run loop")
                XCTAssertEqual(spy.received.last?.increaseContrast, true)

                DevTypeAccessibility.increaseContrastOverride = false
                ThemeEngine.shared.scheduleCoalescedRefresh()
                spinNestedRunLoop { spy.received.count >= 2 }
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
        let starterChip = StarterTriggerChipButton(
            snippet: SnippetModel(title: "Signature", triggerKeyword: ";sig", replacementText: "Best"),
            target: nil,
            action: nil
        )
        let surface = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.subtleControlBorder },
            borderWidth: 1
        )
        let imageView = ThemedImageView(
            border: { DevTypeTheme.subtleControlBorder },
            borderWidth: 1
        )
        let button = ThemedButton(
            background: { DevTypeTheme.subtleControlFill },
            border: { DevTypeTheme.subtleControlBorder },
            borderWidth: 1
        )
        let scrollView = ThemedScrollView(
            border: { DevTypeTheme.hairline },
            borderWidth: 1
        )

        let stack = NSStackView(views: [capsule, iconButton, splitButton, pill, keyCap, row, recorder, starterChip, surface, imageView, button, scrollView])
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
        XCTAssertEqual(starterChip.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(surface.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(imageView.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(button.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(scrollView.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)
        XCTAssertFalse(pill.isShowingNonColorGlyph)
        XCTAssertFalse(row.isShowingSelectionIndicatorBar)

        window.appearance = NSAppearance(named: .accessibilityHighContrastDarkAqua)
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
        XCTAssertEqual(starterChip.layer?.borderWidth ?? 0, 1.5, accuracy: 0.001)
        XCTAssertEqual(surface.layer?.borderWidth ?? 0, 1.5, accuracy: 0.001)
        XCTAssertEqual(imageView.layer?.borderWidth ?? 0, 1.5, accuracy: 0.001)
        XCTAssertEqual(button.layer?.borderWidth ?? 0, 1.5, accuracy: 0.001)
        XCTAssertEqual(scrollView.layer?.borderWidth ?? 0, 1.5, accuracy: 0.001)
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
        weak var weakThemedField: ThemedTextField?
        weak var weakBar: ThemedBarContainer?
        weak var weakSheetScroll: ThemedSheetScrollContainer?
        weak var weakNavRow: SidebarNavRow?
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
            let themedField = ThemedTextField(style: .footnote, minimumHeight: 24)
            let bar = ThemedBarContainer(verticalPadding: 8, minimumHeight: 42)
            let sheetScroll = ThemedSheetScrollContainer()
            let navRow = SidebarNavRow(tab: .general, index: 0, target: nil, action: nil)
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
            weakThemedField = themedField
            weakBar = bar
            weakSheetScroll = sheetScroll
            weakNavRow = navRow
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
        XCTAssertNil(weakThemedField)
        XCTAssertNil(weakBar)
        XCTAssertNil(weakSheetScroll)
        XCTAssertNil(weakNavRow)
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

    func testNoRawFontMarqueeLabelInitializersInDevTypeAppCore() throws {
        let callPattern = try NSRegularExpression(pattern: #"\bMarqueeLabel\s*\(\s*font\s*:"#)
        let declPattern = try NSRegularExpression(pattern: #"init\s*\(\s*font\s*:\s*NSFont\s*,\s*color\s*:\s*NSColor\s*\)"#)
        var violations: [String] = []
        for url in try appCoreSwiftFiles() {
            let text = try String(contentsOf: url, encoding: .utf8)
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if callPattern.firstMatch(in: text, range: range) != nil
                || (url.lastPathComponent == "DevTypeTheme.swift" && declPattern.firstMatch(in: text, range: range) != nil) {
                violations.append(url.lastPathComponent)
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            "Raw-font MarqueeLabel(font:color:) initializers are forbidden; use MarqueeLabel(style:color:). Found in: \(violations.joined(separator: ", "))"
        )
    }

    /// Detects unscaled `heightAnchor.constraint(equalToConstant: <positive literal>)` calls on
    /// text fields and bar containers unless explicitly allowlisted.
    private func unscaledFixedHeightViolations(in text: String, fileName: String) throws -> [String] {
        let pattern = try NSRegularExpression(
            pattern: #"\b([A-Za-z0-9_]*(?:Field|Input|Bar|Toolbar|Overflow|ChipsStack))\.heightAnchor\.constraint\(\s*equalToConstant\s*:\s*([0-9]+(?:\.[0-9]+)?)\s*\)"#
        )
        // Explicit allowlist for thin non-text progress tracks.
        let allowlistedReceivers: Set<String> = ["progressBar"]
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var findings: [String] = []
        for match in pattern.matches(in: text, range: range) {
            guard let receiverRange = Range(match.range(at: 1), in: text),
                  let valueRange = Range(match.range(at: 2), in: text),
                  let constant = Double(text[valueRange]),
                  constant > 0 else { continue }
            let receiver = String(text[receiverRange])
            if allowlistedReceivers.contains(receiver) { continue }
            findings.append("\(fileName): \(receiver) (\(text[valueRange])pt)")
        }
        return findings
    }

    func testBoundHeightScalesWithTextSize() {
        _ = NSApplication.shared
        defer { ThemeEngine.shared.resetSimulation() }
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        let bar = NSView()
        let height = bar.dtBindHeight(base: 42)
        XCTAssertTrue(height.isActive)
        XCTAssertEqual(height.constant, 42)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        XCTAssertEqual(height.constant, 63, "the bar must grow with text size like dtBindRowHeight rows")
    }

    func testNoUnscaledFixedHeightConstraintsOnTextFieldsAndBarContainers() throws {
        var violations: [String] = []
        for url in try appCoreSwiftFiles() {
            let text = try String(contentsOf: url, encoding: .utf8)
            violations.append(contentsOf: try unscaledFixedHeightViolations(in: text, fileName: url.lastPathComponent))
        }
        XCTAssertTrue(
            violations.isEmpty,
            "Unscaled fixed heightAnchor constraints on text fields or bar containers are forbidden; use ThemedTextField or ThemedBarContainer. Found: \(violations.joined(separator: ", "))"
        )

        // Verify the guardrail itself rejects newly introduced unscaled constraints.
        let syntheticField = "searchField.heightAnchor.constraint(equalToConstant: 24)"
        let syntheticBar = "actionBar.heightAnchor.constraint(equalToConstant: 42)"
        XCTAssertFalse(try unscaledFixedHeightViolations(in: syntheticField, fileName: "NewSurface.swift").isEmpty)
        XCTAssertFalse(try unscaledFixedHeightViolations(in: syntheticBar, fileName: "NewSurface.swift").isEmpty)
    }

    // MARK: - 1.5x Dynamic Type Layout Verification

    func testThemedTextFieldScalesFontPlaceholderAndIntrinsicHeightAt15x() {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        let field = ThemedTextField(style: .largeTitle, weight: .light, minimumHeight: 30)
        field.isBezeled = false
        field.setThemedPlaceholder("Search snippets...")

        let baseFontSize = field.font?.pointSize ?? 0
        let basePlaceholderFont = field.placeholderAttributedString?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let baseHeight = field.intrinsicContentSize.height
        XCTAssertEqual(baseHeight, 30, accuracy: 0.5)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        let scaledFontSize = field.font?.pointSize ?? 0
        let scaledPlaceholderFont = field.placeholderAttributedString?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let scaledHeight = field.intrinsicContentSize.height

        XCTAssertGreaterThan(scaledFontSize, baseFontSize)
        XCTAssertGreaterThan(scaledPlaceholderFont?.pointSize ?? 0, basePlaceholderFont?.pointSize ?? 0)
        XCTAssertGreaterThanOrEqual(scaledHeight, 45)
        XCTAssertGreaterThan(scaledHeight, scaledFontSize)
    }

    func testThemedBarContainerFitsCapsuleButtonsAt15xWithoutClipping() {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        let bar = ThemedBarContainer(verticalPadding: 8, horizontalPadding: 12, minimumHeight: 42, showsTopHairline: true)
        let button = CapsuleButton(title: "New Group", symbol: "folder.badge.plus", style: .secondary, target: nil, action: nil)
        bar.contentView.addSubview(button)
        NSLayoutConstraint.activate([
            button.centerXAnchor.constraint(equalTo: bar.contentView.centerXAnchor),
            button.topAnchor.constraint(equalTo: bar.contentView.topAnchor),
            button.bottomAnchor.constraint(equalTo: bar.contentView.bottomAnchor)
        ])

        let window = hostInWindow(bar)
        window.contentView?.layoutSubtreeIfNeeded()
        let baseFittingHeight = bar.fittingSize.height
        XCTAssertGreaterThanOrEqual(baseFittingHeight, 42)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        window.contentView?.layoutSubtreeIfNeeded()
        let scaledFittingHeight = bar.fittingSize.height
        let scaledButtonHeight = button.intrinsicContentSize.height

        XCTAssertGreaterThanOrEqual(scaledButtonHeight, 39)
        XCTAssertGreaterThanOrEqual(scaledFittingHeight, scaledButtonHeight + 16)
    }

    func testGroupEditorAndAppScopeSheetsScrollVerticallyWhenClampedToCompactScreenAt15x() throws {
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_280, height: 520)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        GroupEditorSheet.present(from: nil, existing: nil, validate: { _ in nil }, completion: { _ in })
        let groupPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? GroupEditorKeyablePanel }.first
        )
        groupPanel.contentView?.layoutSubtreeIfNeeded()
        groupPanel.layoutIfNeeded()

        XCTAssertLessThanOrEqual(groupPanel.contentRect(forFrameRect: groupPanel.frame).height, 520 - 32 + 0.5)
        let groupRoot = try XCTUnwrap(groupPanel.contentView)
        let groupScroll = try XCTUnwrap(findView(ofType: ThemedSheetScrollContainer.self, in: groupRoot))
        XCTAssertTrue(groupScroll.isClamped)
        XCTAssertTrue(groupScroll.scrollView.hasVerticalScroller)
        XCTAssertGreaterThan(groupScroll.bodyView.bounds.height, groupScroll.scrollView.contentView.bounds.height)
        let groupFooterFrame = groupScroll.footerView.convert(groupScroll.footerView.bounds, to: groupRoot)
        XCTAssertTrue(groupRoot.bounds.contains(groupFooterFrame), "GroupEditorSheet footer must remain reachable when clamped")
        GroupEditorSheet.dismiss()

        SnippetAppScopeSheet.present(from: nil, scope: .unscoped, completion: { _ in })
        let scopePanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? AppScopeKeyablePanel }.first
        )
        scopePanel.contentView?.layoutSubtreeIfNeeded()
        scopePanel.layoutIfNeeded()

        XCTAssertLessThanOrEqual(scopePanel.contentRect(forFrameRect: scopePanel.frame).height, 520 - 32 + 0.5)
        let scopeRoot = try XCTUnwrap(scopePanel.contentView)
        let scopeScroll = try XCTUnwrap(findView(ofType: ThemedSheetScrollContainer.self, in: scopeRoot))
        XCTAssertTrue(scopeScroll.isClamped)
        XCTAssertTrue(scopeScroll.scrollView.hasVerticalScroller)
        let scopeFooterFrame = scopeScroll.footerView.convert(scopeScroll.footerView.bounds, to: scopeRoot)
        XCTAssertTrue(scopeRoot.bounds.contains(scopeFooterFrame), "SnippetAppScopeSheet footer must remain reachable when clamped")
        SnippetAppScopeSheet.dismiss()
    }

    func testConflictResolverLayoutMetricsScaleFor15xAndFitStackedCapsuleButtons() {
        let base = ConflictResolverLayout(snapshot: ThemeSnapshot(textScale: 1.0))
        let large = ConflictResolverLayout(snapshot: ThemeSnapshot(textScale: 1.5))

        XCTAssertGreaterThan(large.headerRowHeight, base.headerRowHeight)
        XCTAssertGreaterThan(large.snippetRowHeight, base.snippetRowHeight)
        XCTAssertGreaterThan(large.inlineRenameExtraHeight, base.inlineRenameExtraHeight)
        XCTAssertGreaterThan(large.rowHeight(snippetCount: 2), base.rowHeight(snippetCount: 2))

        // Two stacked 1.5x CapsuleButtons (at least 39pt each) plus 6pt spacing must fit in snippetRowHeight.
        let largeSnapshot = ThemeSnapshot(textScale: 1.5)
        XCTAssertGreaterThanOrEqual(large.snippetRowHeight, largeSnapshot.controlHeight * 2 + largeSnapshot.scaled(6))
    }

    func testSidebarNavRowScalesIntrinsicHeightAt15x() {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        let row = SidebarNavRow(tab: .general, index: 0, target: nil, action: nil)
        let baseHeight = row.intrinsicContentSize.height
        XCTAssertEqual(baseHeight, 30, accuracy: 0.5)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        let scaledHeight = row.intrinsicContentSize.height
        XCTAssertGreaterThanOrEqual(scaledHeight, 45)
    }

    func testToastPanelExpandsForTitleAndDetailAt15xWithoutClipping() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        let message = "Copied snippet to clipboard"
        let detail = "Clipboard will clear automatically after 30 seconds to protect secret values."
        ToastPanel.show(message, detail: detail, symbol: "checkmark.circle.fill", preempt: true)

        let toast = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first { panel in
                guard let glass = panel.contentView as? GlassContainerView else { return false }
                return findViews(ofType: NSTextField.self, in: glass.contentView).contains { $0.stringValue == message }
            }
        )
        let glass = try XCTUnwrap(toast.contentView as? GlassContainerView)
        glass.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(toast.frame.height, 64)
        XCTAssertGreaterThan(toast.frame.width, 380)

        let detailLabel = try XCTUnwrap(
            findViews(ofType: NSTextField.self, in: glass.contentView).first { $0.stringValue == detail }
        )
        let detailFrame = detailLabel.convert(detailLabel.bounds, to: glass.contentView)
        XCTAssertTrue(glass.contentView.bounds.contains(detailFrame), "Toast detail label must not clip at 1.5x scale")
    }

    func testAIPreviewPanelRefreshesPlainResultTextOnThemeChange() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        AIPreviewPanel.present(
            input: "**bold text**",
            kind: .removeMarkdown,
            sourceApp: nil,
            onReplace: { _, _ in }
        )
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && $0.canBecomeKey && $0.contentView is GlassContainerView
            }
        )
        let root = try XCTUnwrap(panel.contentView)
        let textView = try XCTUnwrap(findViews(ofType: NSTextView.self, in: root).first { !$0.string.isEmpty })
        let baseFont = textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        let scaledFont = textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont

        XCTAssertGreaterThan(
            scaledFont?.pointSize ?? 0,
            baseFont?.pointSize ?? 0,
            "AIPreviewController.applyTheme must re-render plain result text at the updated text scale"
        )
        AIPreviewPanel.close()
    }

    // MARK: - Reduce Motion Guards

    func testExpansionStageViewCaretAnimationRespectsReduceMotionLiveToggles() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: false))
        let stage = ExpansionStageView(frame: NSRect(x: 0, y: 0, width: 480, height: 60))
        let window = hostInWindow(stage)
        _ = window

        let caret = try XCTUnwrap(
            findViews(ofType: NSView.self, in: stage).first {
                $0.identifier == NSUserInterfaceItemIdentifier("editor.stage.caret")
            }
        )
        XCTAssertNotNil(
            caret.layer?.animation(forKey: "devtype.caret"),
            "ExpansionStageView caret should blink when Reduce Motion is off"
        )

        caret.layer?.opacity = 0.25
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: true))
        XCTAssertNil(
            caret.layer?.animation(forKey: "devtype.caret"),
            "ExpansionStageView must remove caret blink animation when Reduce Motion is enabled"
        )
        XCTAssertEqual(
            caret.layer?.opacity ?? 0,
            1.0,
            accuracy: 0.001,
            "ExpansionStageView must restore caret opacity to 1.0 when stopping blink mid-cycle"
        )

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: false))
        XCTAssertNotNil(
            caret.layer?.animation(forKey: "devtype.caret"),
            "ExpansionStageView must restore caret blink animation when Reduce Motion is disabled"
        )

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: true))
        let staticStage = ExpansionStageView(frame: NSRect(x: 0, y: 0, width: 480, height: 60))
        let staticWindow = hostInWindow(staticStage)
        _ = staticWindow
        let staticCaret = try XCTUnwrap(
            findViews(ofType: NSView.self, in: staticStage).first {
                $0.identifier == NSUserInterfaceItemIdentifier("editor.stage.caret")
            }
        )
        XCTAssertNil(staticCaret.layer?.animation(forKey: "devtype.caret"))
        XCTAssertEqual(staticCaret.layer?.opacity ?? 0, 1.0, accuracy: 0.001)
    }

    func testGroupEditorControllerSuppressesShakeAnimationUnderReduceMotion() throws {
        let controller = GroupEditorController(
            existing: nil,
            loc: .shared,
            validate: { _ in nil },
            onFinish: { _ in }
        )
        let window = hostInWindow(controller.view)
        _ = window

        let nameField = try XCTUnwrap(
            findViews(ofType: GlassTextField.self, in: controller.view).first {
                $0.identifier == NSUserInterfaceItemIdentifier("groupeditor.nameField")
            }
        )
        let expectedError = LocalizationManager.shared.s("groupeditor.error.emptyName")

        DevTypeAccessibility.reduceMotionOverride = true
        controller.submitFromKeyboard()

        XCTAssertNil(
            nameField.layer?.animation(forKey: "devtype.shake"),
            "GroupEditorController must suppress error shake when Reduce Motion is enabled"
        )
        let errorLabel = try XCTUnwrap(
            findViews(ofType: NSTextField.self, in: controller.view).first {
                $0.stringValue == expectedError
            }
        )
        XCTAssertFalse(errorLabel.isHidden)
        XCTAssertEqual(errorLabel.accessibilityValue() as? String, expectedError)

        DevTypeAccessibility.reduceMotionOverride = false
        controller.submitFromKeyboard()
        XCTAssertNotNil(
            nameField.layer?.animation(forKey: "devtype.shake"),
            "GroupEditorController should attach error shake when Reduce Motion is off"
        )
    }

    func testAIPreviewPanelPreservesSpinnerVisibilityAcrossReduceMotionToggles() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: true))
        var deliverPartial: (@Sendable (String?) -> Void)?
        var deliverCompletion: (@Sendable (Result<String, AITransformError>) -> Void)?

        AIPreviewPanel.present(
            input: "Original input text",
            kind: .rewrite,
            sourceApp: nil,
            onReplace: { _, _ in },
            generationRunner: { _, _, _, _, onPartial, _, completion in
                deliverPartial = onPartial
                deliverCompletion = completion
                return AITransformDiscardHandle.unattached()
            }
        )

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && $0.canBecomeKey && $0.contentView is GlassContainerView
            }
        )
        let root = try XCTUnwrap(panel.contentView)
        let indicators = findViews(ofType: NSProgressIndicator.self, in: root)
        let primarySpinner = try XCTUnwrap(indicators.first)
        let streamingIndicator = try XCTUnwrap(
            indicators.first { $0.identifier?.rawValue == "ai.preview.streamingIndicator" }
        )

        XCTAssertFalse(primarySpinner.isHidden)
        XCTAssertTrue(streamingIndicator.isHidden)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: false))
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: true))
        XCTAssertFalse(primarySpinner.isHidden)
        XCTAssertTrue(streamingIndicator.isHidden)

        try XCTUnwrap(deliverPartial)("First streamed chunk")
        // The partial is delivered asynchronously on the main queue; wait for its effect with a
        // bounded deadline instead of a fixed 50 ms turn, which a loaded host can outrun.
        let partialDeadline = Date().addingTimeInterval(5)
        while !(primarySpinner.isHidden && !streamingIndicator.isHidden), Date() < partialDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }

        XCTAssertTrue(primarySpinner.isHidden)
        XCTAssertFalse(streamingIndicator.isHidden)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: false))
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: true))
        XCTAssertTrue(primarySpinner.isHidden)
        XCTAssertFalse(streamingIndicator.isHidden)

        try XCTUnwrap(deliverCompletion)(.success("First streamed chunk complete"))
        let completionDeadline = Date().addingTimeInterval(5)
        while !streamingIndicator.isHidden, Date() < completionDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }

        XCTAssertTrue(primarySpinner.isHidden)
        XCTAssertTrue(streamingIndicator.isHidden)
        AIPreviewPanel.close()
    }

    func testIndeterminateSpinnersAreGuardedByReduceMotion() throws {
        DevTypeAccessibility.reduceMotionOverride = true
        let progress = DevTypeProgressPresentation.present(
            title: "Working",
            message: "Please wait",
            window: nil
        )
        progress.dismiss()

        let guardedFiles = [
            "Sources/DevTypeAppCore/AIPreviewPanel.swift",
            "Sources/DevTypeAppCore/SecretEditorSheet.swift",
            "Sources/DevTypeAppCore/SnippetEditorSheet+Trigger.swift",
            "Sources/DevTypeAppCore/AlertPresenter.swift"
        ]
        for file in guardedFiles {
            let source = try SourceTree.text(file)
            XCTAssertTrue(
                source.contains("DevTypeAccessibility.reduceMotion"),
                "\(file) must guard indeterminate spinner animation with DevTypeAccessibility.reduceMotion"
            )
        }

        let aiPreviewSource = try SourceTree.text("Sources/DevTypeAppCore/AIPreviewPanel.swift")
        XCTAssertTrue(
            aiPreviewSource.contains("snapshot.reduceMotion"),
            "AIPreviewController.applyTheme(_:) must react to live snapshot.reduceMotion toggles"
        )
    }

    private func findView<T: NSView>(ofType type: T.Type, in root: NSView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let found = findView(ofType: type, in: subview) {
                return found
            }
        }
        return nil
    }

    private func findViews<T: NSView>(ofType type: T.Type, in root: NSView) -> [T] {
        var result: [T] = []
        if let match = root as? T { result.append(match) }
        for subview in root.subviews {
            result.append(contentsOf: findViews(ofType: type, in: subview))
        }
        return result
    }

    func testNoNonReactiveMakeLabelFontCallsInDevTypeAppCore() throws {
        let declPattern = try NSRegularExpression(
            pattern: #"static\s+func\s+makeLabel\s*\([^)]*\bfont\s*:\s*NSFont"#
        )
        var violations: [String] = []
        for url in try appCoreSwiftFiles() {
            let text = try String(contentsOf: url, encoding: .utf8)
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if url.lastPathComponent == "DevTypeTheme.swift",
               declPattern.firstMatch(in: text, range: range) != nil {
                violations.append("\(url.lastPathComponent) (declaration)")
            }
            if text.contains("DevTypeTheme.makeLabel(") {
                var searchStart = text.startIndex
                while let callRange = text.range(of: "DevTypeTheme.makeLabel(", range: searchStart..<text.endIndex) {
                    var depth = 0
                    var cursor = text.index(before: callRange.upperBound)
                    var callEnd = text.endIndex
                    while cursor < text.endIndex {
                        let ch = text[cursor]
                        if ch == "(" {
                            depth += 1
                        } else if ch == ")" {
                            depth -= 1
                            if depth == 0 {
                                callEnd = text.index(after: cursor)
                                break
                            }
                        }
                        cursor = text.index(after: cursor)
                    }
                    let callText = String(text[callRange.lowerBound..<callEnd])
                    if callText.range(of: #"\bfont\s*:"#, options: .regularExpression) != nil {
                        violations.append(url.lastPathComponent)
                        break
                    }
                    searchStart = callRange.upperBound
                }
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            "Non-reactive DevTypeTheme.makeLabel(_:font:color:wrapping:) is forbidden; use DevTypeTextStyle-bound makeLabel. Found in: \(violations.joined(separator: ", "))"
        )
    }

    func testCustomControlsRespondToMaximumTextScaleHighContrastAndDifferentiateWithoutColor() {
        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(
                textScale: 1.0,
                increaseContrast: false,
                reduceTransparency: false,
                reduceMotion: false,
                differentiateWithoutColor: false
            )
        )

        let toggleChip = ToggleChip(title: "Enabled", symbol: "power", isOn: true, help: "Help", target: nil, action: nil)
        let actionChip = ActionChip(title: "Scoped", symbol: "macwindow.on.rectangle", isActive: true, help: "Scope", target: nil, action: nil)
        let composerPill = ComposerPillButton(title: "Macros", symbol: "curlybraces", shortcut: "⌘M", target: nil, action: nil)
        let markdownToggle = MarkdownPreviewToggleButton(title: "Preview", symbol: "eye", target: nil, action: nil)
        markdownToggle.isOn = true
        let stage = ExpansionStageView(frame: .zero)
        stage.updateTrigger(":dup")
        stage.applyTriggerValidation(.duplicate(trigger: ":dup"))
        let iconChoice = IconChoiceButton(symbolName: "star.fill", target: nil, action: nil)
        iconChoice.setSelected(true, tint: DevTypeTheme.accent)
        let colorSwatch = ColorSwatchButton(colorHex: "#DC2626", target: nil, action: nil)
        colorSwatch.setSelected(true)
        let hudPill = HUDActionPillButton(title: "Recover", target: nil, action: #selector(NSObject.description))

        let stack = NSStackView(views: [toggleChip, actionChip, composerPill, markdownToggle, stage, iconChoice, colorSwatch, hudPill])
        let window = hostInWindow(stack)
        window.appearance = NSAppearance(named: .darkAqua)

        let baseToggleHeight = toggleChip.intrinsicContentSize.height
        let baseActionHeight = actionChip.intrinsicContentSize.height
        let baseComposerHeight = composerPill.intrinsicContentSize.height
        let baseMarkdownHeight = markdownToggle.intrinsicContentSize.height
        let baseStageHeight = stage.intrinsicContentSize.height
        let baseIconHeight = iconChoice.intrinsicContentSize.height
        let baseSwatchHeight = colorSwatch.intrinsicContentSize.height
        let baseHudPillHeight = hudPill.intrinsicContentSize.height

        let baseToggleBorder = toggleChip.activeBorderWidth
        let baseActionBorder = actionChip.activeBorderWidth
        let baseComposerBorder = composerPill.activeBorderWidth
        let baseMarkdownBorder = markdownToggle.activeBorderWidth
        let baseStageBorder = stage.layer?.borderWidth ?? 0
        let baseStageChipBorder = stage.chipBorderWidthForTesting
        let baseIconBorder = iconChoice.layer?.borderWidth ?? 0
        let baseSwatchBorder = colorSwatch.layer?.borderWidth ?? 0
        let baseHudPillBorder = hudPill.activeBorderWidth

        XCTAssertEqual(baseToggleHeight, 24, accuracy: 0.5)
        XCTAssertEqual(baseActionHeight, 24, accuracy: 0.5)
        XCTAssertEqual(baseComposerHeight, 24, accuracy: 0.5)
        XCTAssertEqual(baseMarkdownHeight, 20, accuracy: 0.5)
        XCTAssertEqual(baseStageHeight, 60, accuracy: 0.5)
        XCTAssertEqual(baseIconHeight, 34, accuracy: 0.5)
        XCTAssertEqual(baseSwatchHeight, 20, accuracy: 0.5)
        XCTAssertEqual(baseHudPillHeight, 18, accuracy: 0.5)

        XCTAssertFalse(toggleChip.isShowingNonColorIndicator)
        XCTAssertFalse(actionChip.isShowingNonColorIndicator)
        XCTAssertFalse(markdownToggle.isShowingNonColorIndicator)
        XCTAssertFalse(stage.isShowingValidationErrorIcon)
        XCTAssertFalse(iconChoice.isShowingSelectionMarker)
        XCTAssertFalse(colorSwatch.isShowingSelectionMarker)

        let maximumSnapshot = ThemeSnapshot(
            textScale: ThemeSnapshot.maximumTextScale,
            increaseContrast: true,
            reduceTransparency: false,
            reduceMotion: false,
            differentiateWithoutColor: true
        )
        window.appearance = NSAppearance(named: .accessibilityHighContrastDarkAqua)
        ThemeEngine.shared.applySimulatedSnapshot(maximumSnapshot)

        XCTAssertGreaterThan(toggleChip.intrinsicContentSize.height, baseToggleHeight)
        XCTAssertGreaterThan(actionChip.intrinsicContentSize.height, baseActionHeight)
        XCTAssertGreaterThan(composerPill.intrinsicContentSize.height, baseComposerHeight)
        XCTAssertGreaterThan(markdownToggle.intrinsicContentSize.height, baseMarkdownHeight)
        // At the 1.5x cap the stage's scaled content (control height + 16) still fits inside its
        // 60pt floor, so the stage holds the floor instead of growing; it must never be shorter
        // than either the floor or what its scaled content needs.
        XCTAssertGreaterThanOrEqual(
            stage.intrinsicContentSize.height,
            max(baseStageHeight, maximumSnapshot.controlHeight + 16)
        )
        XCTAssertGreaterThan(iconChoice.intrinsicContentSize.height, baseIconHeight)
        XCTAssertGreaterThan(colorSwatch.intrinsicContentSize.height, baseSwatchHeight)
        XCTAssertGreaterThan(hudPill.intrinsicContentSize.height, baseHudPillHeight)

        XCTAssertGreaterThan(toggleChip.activeBorderWidth, baseToggleBorder)
        XCTAssertGreaterThan(actionChip.activeBorderWidth, baseActionBorder)
        XCTAssertGreaterThan(composerPill.activeBorderWidth, baseComposerBorder)
        XCTAssertGreaterThan(markdownToggle.activeBorderWidth, baseMarkdownBorder)
        XCTAssertGreaterThan(stage.layer?.borderWidth ?? 0, baseStageBorder)
        XCTAssertGreaterThan(stage.chipBorderWidthForTesting, baseStageChipBorder)
        XCTAssertGreaterThan(iconChoice.layer?.borderWidth ?? 0, baseIconBorder)
        XCTAssertGreaterThan(colorSwatch.layer?.borderWidth ?? 0, baseSwatchBorder)
        XCTAssertGreaterThan(hudPill.activeBorderWidth, baseHudPillBorder)

        XCTAssertTrue(toggleChip.isShowingNonColorIndicator)
        XCTAssertTrue(actionChip.isShowingNonColorIndicator)
        XCTAssertTrue(markdownToggle.isShowingNonColorIndicator)
        XCTAssertTrue(stage.isShowingValidationErrorIcon)
        XCTAssertTrue(iconChoice.isShowingSelectionMarker)
        XCTAssertTrue(colorSwatch.isShowingSelectionMarker)
    }

    func testCustomThemeReactiveControlsDeallocateCleanly() {
        weak var weakToggle: ToggleChip?
        weak var weakAction: ActionChip?
        weak var weakComposer: ComposerPillButton?
        weak var weakMarkdown: MarkdownPreviewToggleButton?
        weak var weakStage: ExpansionStageView?
        weak var weakIcon: IconChoiceButton?
        weak var weakSwatch: ColorSwatchButton?
        weak var weakHudPill: HUDActionPillButton?

        autoreleasepool {
            let toggle = ToggleChip(title: "Enabled", symbol: "power", isOn: true, help: "Help", target: nil, action: nil)
            let action = ActionChip(title: "All Apps", symbol: "macwindow.on.rectangle", isActive: false, help: "Scope", target: nil, action: nil)
            let composer = ComposerPillButton(title: "Macros", symbol: "curlybraces", shortcut: nil, target: nil, action: nil)
            let markdown = MarkdownPreviewToggleButton(title: "Preview", symbol: "eye", target: nil, action: nil)
            let stage = ExpansionStageView(frame: .zero)
            let icon = IconChoiceButton(symbolName: "folder.fill", target: nil, action: nil)
            let swatch = ColorSwatchButton(colorHex: "#DC2626", target: nil, action: nil)
            let hudPill = HUDActionPillButton(title: "Recover", target: nil, action: #selector(NSObject.description))

            weakToggle = toggle
            weakAction = action
            weakComposer = composer
            weakMarkdown = markdown
            weakStage = stage
            weakIcon = icon
            weakSwatch = swatch
            weakHudPill = hudPill
        }

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(textScale: ThemeSnapshot.maximumTextScale, increaseContrast: true, differentiateWithoutColor: true)
        )

        XCTAssertNil(weakToggle)
        XCTAssertNil(weakAction)
        XCTAssertNil(weakComposer)
        XCTAssertNil(weakMarkdown)
        XCTAssertNil(weakStage)
        XCTAssertNil(weakIcon)
        XCTAssertNil(weakSwatch)
        XCTAssertNil(weakHudPill)
    }

    func testGroupEditorAndAppScopeSheetsScrollVerticallyWhenClampedToCompactScreenAtMaximumTextScale() throws {
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_280, height: 600)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: ThemeSnapshot.maximumTextScale))

        GroupEditorSheet.present(from: nil, existing: nil, validate: { _ in nil }, completion: { _ in })
        let groupPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? GroupEditorKeyablePanel }.first
        )
        groupPanel.contentView?.layoutSubtreeIfNeeded()
        groupPanel.layoutIfNeeded()

        XCTAssertLessThanOrEqual(groupPanel.contentRect(forFrameRect: groupPanel.frame).height, 600 - 32 + 0.5)
        let groupRoot = try XCTUnwrap(groupPanel.contentView)
        let groupScroll = try XCTUnwrap(findView(ofType: ThemedSheetScrollContainer.self, in: groupRoot))
        XCTAssertTrue(groupScroll.isClamped)
        XCTAssertTrue(groupScroll.scrollView.hasVerticalScroller)
        let groupFooterFrame = groupScroll.footerView.convert(groupScroll.footerView.bounds, to: groupRoot)
        XCTAssertTrue(groupRoot.bounds.contains(groupFooterFrame), "GroupEditorSheet footer must remain reachable when clamped at the maximum text scale")
        GroupEditorSheet.dismiss()

        SnippetAppScopeSheet.present(from: nil, scope: .unscoped, completion: { _ in })
        let scopePanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? AppScopeKeyablePanel }.first
        )
        scopePanel.contentView?.layoutSubtreeIfNeeded()
        scopePanel.layoutIfNeeded()

        XCTAssertLessThanOrEqual(scopePanel.contentRect(forFrameRect: scopePanel.frame).height, 600 - 32 + 0.5)
        let scopeRoot = try XCTUnwrap(scopePanel.contentView)
        let scopeScroll = try XCTUnwrap(findView(ofType: ThemedSheetScrollContainer.self, in: scopeRoot))
        XCTAssertTrue(scopeScroll.isClamped)
        XCTAssertTrue(scopeScroll.scrollView.hasVerticalScroller)
        let scopeFooterFrame = scopeScroll.footerView.convert(scopeScroll.footerView.bounds, to: scopeRoot)
        XCTAssertTrue(scopeRoot.bounds.contains(scopeFooterFrame), "SnippetAppScopeSheet footer must remain reachable when clamped at the maximum text scale")
        SnippetAppScopeSheet.dismiss()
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

    // MARK: - Themed Control Factories, Reactive Spinners & Scaling Contracts

    func testThemedControlFactoriesScaleLiveAndDeallocateCleanly() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        weak var weakPopup: NSPopUpButton?
        weak var weakSearch: NSSearchField?
        weak var weakSegmented: NSSegmentedControl?
        weak var weakButton: NSButton?
        weak var weakCheckbox: NSButton?

        try autoreleasepool {
            let popup = DevTypeTheme.makePopUpButton(style: .footnote, weight: .medium)
            let search = DevTypeTheme.makeSearchField(style: .body)
            let segmented = DevTypeTheme.makeSegmentedControl(
                labels: ["One", "Two"],
                trackingMode: .selectOne,
                target: nil,
                action: nil,
                style: .caption2
            )
            let button = DevTypeTheme.makeButton(title: "Action", target: nil, action: nil, style: .body)
            let checkbox = DevTypeTheme.makeButton(checkboxWithTitle: "Enabled", target: nil, action: nil, style: .footnote)

            let basePopupSize = try XCTUnwrap(popup.font?.pointSize)
            let baseSearchSize = try XCTUnwrap(search.font?.pointSize)
            let baseSegmentedSize = try XCTUnwrap(segmented.font?.pointSize)
            let baseButtonSize = try XCTUnwrap(button.font?.pointSize)
            let baseCheckboxSize = try XCTUnwrap(checkbox.font?.pointSize)

            let maxSnapshot = ThemeSnapshot(textScale: ThemeSnapshot.maximumTextScale)
            ThemeEngine.shared.applySimulatedSnapshot(maxSnapshot)

            XCTAssertEqual(popup.font?.pointSize, maxSnapshot.font(for: .footnote, weight: .medium).pointSize)
            XCTAssertEqual(search.font?.pointSize, maxSnapshot.font(for: .body).pointSize)
            XCTAssertEqual(segmented.font?.pointSize, maxSnapshot.font(for: .caption2).pointSize)
            XCTAssertEqual(button.font?.pointSize, maxSnapshot.font(for: .body).pointSize)
            XCTAssertEqual(checkbox.font?.pointSize, maxSnapshot.font(for: .footnote).pointSize)

            XCTAssertGreaterThan(try XCTUnwrap(popup.font?.pointSize), basePopupSize)
            XCTAssertGreaterThan(try XCTUnwrap(search.font?.pointSize), baseSearchSize)
            XCTAssertGreaterThan(try XCTUnwrap(segmented.font?.pointSize), baseSegmentedSize)
            XCTAssertGreaterThan(try XCTUnwrap(button.font?.pointSize), baseButtonSize)
            XCTAssertGreaterThan(try XCTUnwrap(checkbox.font?.pointSize), baseCheckboxSize)

            weakPopup = popup
            weakSearch = search
            weakSegmented = segmented
            weakButton = button
            weakCheckbox = checkbox
        }

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        XCTAssertNil(weakPopup)
        XCTAssertNil(weakSearch)
        XCTAssertNil(weakSegmented)
        XCTAssertNil(weakButton)
        XCTAssertNil(weakCheckbox)
    }

    func testHomeChecklistRowPillBadgeScalesLiveAtMaximumTextScale() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let row = HomeChecklistRowButton(
            title: "Open Search Palette",
            subtitle: nil,
            completed: false,
            actionBadgeTitle: "⌥⌘K",
            actionBadgeTint: DevTypeTheme.textSecondary,
            actionBadgeStyle: .caption2,
            actionBadgeWeight: .medium,
            actionBadgeFamily: .monospaced,
            target: nil,
            action: #selector(NSObject.description)
        )
        let badge = try XCTUnwrap(findView(ofType: PillBadgeView.self, in: row))
        let badgeLabel = try XCTUnwrap(findView(ofType: NSTextField.self, in: badge))
        let baseFontSize = try XCTUnwrap(badgeLabel.font?.pointSize)

        let maxSnapshot = ThemeSnapshot(textScale: ThemeSnapshot.maximumTextScale)
        ThemeEngine.shared.applySimulatedSnapshot(maxSnapshot)

        let scaledFontSize = try XCTUnwrap(badgeLabel.font?.pointSize)
        XCTAssertGreaterThan(scaledFontSize, baseFontSize)
        XCTAssertEqual(
            scaledFontSize,
            maxSnapshot.font(for: .caption2, weight: .medium, family: .monospaced).pointSize
        )
    }

    func testStarterTriggerChipButtonScalesFontAndHeightAndDeallocatesCleanly() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        let snippet = SnippetModel(title: "Greeting", triggerKeyword: ":hi", replacementText: "Hello")

        weak var weakChip: StarterTriggerChipButton?

        try autoreleasepool {
            let chip = StarterTriggerChipButton(snippet: snippet, target: nil, action: nil)
            let window = hostInWindow(chip)
            _ = window

            let baseHeight = chip.intrinsicContentSize.height
            let baseAttributedFont = try XCTUnwrap(
                chip.attributedTitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            )
            XCTAssertEqual(baseHeight, 24, accuracy: 0.5)

            let maxSnapshot = ThemeSnapshot(textScale: ThemeSnapshot.maximumTextScale)
            ThemeEngine.shared.applySimulatedSnapshot(maxSnapshot)

            let scaledHeight = chip.intrinsicContentSize.height
            let scaledAttributedFont = try XCTUnwrap(
                chip.attributedTitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            )
            XCTAssertGreaterThan(scaledHeight, baseHeight)
            XCTAssertGreaterThan(scaledAttributedFont.pointSize, baseAttributedFont.pointSize)
            XCTAssertEqual(
                scaledAttributedFont.pointSize,
                maxSnapshot.font(for: .caption, weight: .medium, family: .monospaced).pointSize
            )
            weakChip = chip
        }

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        XCTAssertNil(weakChip)
    }

    func testSnippetRowViewPreservesCompactAndNormalTextStylesAcrossScaleChanges() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        let snippet = SnippetModel(title: "Deploy Checklist", triggerKeyword: ":dep", replacementText: "Run tests")
        let row = SnippetRowView(frame: .zero)

        row.configure(with: snippet, usageCount: 3, isCompact: true)
        let titleLabel = try XCTUnwrap(
            findViews(ofType: ThemedLabel.self, in: row).first { $0.stringValue == snippet.displayTitle }
        )

        let maxSnapshot = ThemeSnapshot(textScale: ThemeSnapshot.maximumTextScale)
        ThemeEngine.shared.applySimulatedSnapshot(maxSnapshot)
        XCTAssertEqual(
            titleLabel.font?.pointSize,
            maxSnapshot.font(for: .footnote, weight: .semibold).pointSize,
            "Compact SnippetRowView title must scale as .footnote semibold"
        )

        row.configure(with: snippet, usageCount: 3, isCompact: false)
        XCTAssertEqual(
            titleLabel.font?.pointSize,
            maxSnapshot.font(for: .body, weight: .semibold).pointSize,
            "Normal SnippetRowView title must scale as .body semibold"
        )
    }

    func testThemedButtonAttributedTitleAndBoundHeightScaleAtMaximumTextScale() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        let button = ThemedButton(
            background: { DevTypeTheme.accent.withAlphaComponent(0.16) },
            cornerRadius: 6
        )
        button.setThemedAttributedTitle(
            "Remove",
            style: .tiny,
            weight: .semibold,
            color: { DevTypeTheme.accentBright }
        )
        let heightConstraint = button.dtBindHeight(base: 22)
        let baseFont = try XCTUnwrap(
            button.attributedTitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        )
        XCTAssertEqual(heightConstraint.constant, 22, accuracy: 0.5)

        let maxSnapshot = ThemeSnapshot(textScale: ThemeSnapshot.maximumTextScale)
        ThemeEngine.shared.applySimulatedSnapshot(maxSnapshot)

        let scaledFont = try XCTUnwrap(
            button.attributedTitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        )
        XCTAssertGreaterThan(scaledFont.pointSize, baseFont.pointSize)
        XCTAssertEqual(scaledFont.pointSize, maxSnapshot.font(for: .tiny, weight: .semibold).pointSize)
        XCTAssertGreaterThan(heightConstraint.constant, 22)
    }

    func testIndeterminateProgressBindingRespectsReduceMotionAndDeallocatesCleanly() {
        weak var weakSpinner: NSProgressIndicator?

        autoreleasepool {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.isIndeterminate = true

            DevTypeAccessibility.reduceMotionOverride = true
            spinner.dtBindIndeterminateProgress(isRunning: true)
            XCTAssertFalse(
                spinner.dtIsIndeterminateAnimatingForTesting,
                "Indeterminate spinner must remain idle when reduceMotionOverride is true"
            )

            ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: false))
            XCTAssertTrue(
                spinner.dtIsIndeterminateAnimatingForTesting,
                "Indeterminate spinner must start animating when Reduce Motion turns off"
            )

            ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: true))
            XCTAssertFalse(
                spinner.dtIsIndeterminateAnimatingForTesting,
                "Active indeterminate spinner must stop immediately when Reduce Motion turns on"
            )

            ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: false))
            spinner.dtBindIndeterminateProgress(isRunning: false)
            XCTAssertFalse(
                spinner.dtIsIndeterminateAnimatingForTesting,
                "Indeterminate spinner must stop when isRunning is set to false"
            )

            weakSpinner = spinner
        }

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: false))
        XCTAssertNil(weakSpinner)
    }

    func testNoRawUnboundNativeControlsInDevTypeAppCore() throws {
        let rawControlPattern = try NSRegularExpression(
            pattern: #"\b(?:NSPopUpButton|NSSearchField|NSSegmentedControl)\s*\(|\bNSButton\s*\(\s*(?:checkboxWithTitle|radioButtonWithTitle|title)\s*:"#
        )
        var violations: [String] = []
        for url in try appCoreSwiftFiles() where url.lastPathComponent != "DevTypeTheme.swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if rawControlPattern.firstMatch(in: text, range: range) != nil {
                violations.append(url.lastPathComponent)
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            "Raw NSPopUpButton/NSSearchField/NSSegmentedControl/NSButton(title:/checkboxWithTitle:/radioButtonWithTitle:) initializers are forbidden outside DevTypeTheme.swift; use DevTypeTheme.make* factories. Found in: \(violations.joined(separator: ", "))"
        )
    }

    func testPillBadgeViewHasNoCustomFontOverride() throws {
        let themeSource = try SourceTree.text("Sources/DevTypeAppCore/DevTypeTheme.swift")
        XCTAssertFalse(
            themeSource.contains("private let customFont: NSFont?"),
            "PillBadgeView must not store a one-shot customFont override"
        )

        let callPattern = try NSRegularExpression(pattern: #"\bPillBadgeView\s*\([^)]*\bfont\s*:"#)
        var violations: [String] = []
        for url in try appCoreSwiftFiles() {
            let text = try String(contentsOf: url, encoding: .utf8)
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if callPattern.firstMatch(in: text, range: range) != nil {
                violations.append(url.lastPathComponent)
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            "PillBadgeView(font:) is forbidden; pass semantic style/weight/family instead. Found in: \(violations.joined(separator: ", "))"
        )
    }

    func testSnippetRowViewDoesNotAssignTitleLabelFontDirectly() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/SnippetManagerViewController+Table.swift")
        XCTAssertFalse(
            source.contains("titleLabel.font ="),
            "SnippetRowView.configure must call ThemedLabel.setTextStyle(...) instead of assigning titleLabel.font directly"
        )
    }

    func testAllIndeterminateSpinnersAreGuardedOrBoundToThemeEngine() throws {
        let migratedFiles = [
            "Sources/DevTypeAppCore/DictationHistoryWindowController.swift",
            "Sources/DevTypeAppCore/SecretManagerViewController.swift",
            "Sources/DevTypeAppCore/VaultPassphraseSheetController.swift",
            "Sources/DevTypeAppCore/VaultRecoverySheet.swift",
            "Sources/DevTypeAppCore/Preferences/SnippetsPreferencesViewController.swift",
            "Sources/DevTypeAppCore/SnippetConflictResolverSheet.swift"
        ]
        for file in migratedFiles {
            let source = try SourceTree.text(file)
            XCTAssertTrue(
                source.contains("dtBindIndeterminateProgress(isRunning:"),
                "\(file) must use NSProgressIndicator.dtBindIndeterminateProgress(isRunning:)"
            )
            XCTAssertFalse(
                source.contains("startAnimation("),
                "\(file) must not call raw startAnimation(_:) directly"
            )
        }

        var unguarded: [String] = []
        for url in try appCoreSwiftFiles() where url.lastPathComponent != "ThemeEngine.swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains("startAnimation("),
               !text.contains("DevTypeAccessibility.reduceMotion"),
               !text.contains("snapshot.reduceMotion") {
                unguarded.append(url.lastPathComponent)
            }
        }
        XCTAssertTrue(
            unguarded.isEmpty,
            "Every startAnimation(_:) call in DevTypeAppCore must either use dtBindIndeterminateProgress(isRunning:) or guard with reduceMotion. Unguarded files: \(unguarded.joined(separator: ", "))"
        )
    }

    // MARK: - Width Bindings, Contrast Primitives & Nine-Surface Scaling Guardrails

    func testBoundWidthAndMinWidthScaleWithTextSizeAndDeallocateCleanly() {
        _ = NSApplication.shared
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        weak var weakFixed: NSView?
        weak var weakMin: NSView?

        autoreleasepool {
            let fixedView = NSView()
            let widthConstraint = fixedView.dtBindWidth(base: 196)
            XCTAssertTrue(widthConstraint.isActive)
            XCTAssertEqual(widthConstraint.relation, .equal)
            XCTAssertEqual(widthConstraint.constant, 196, accuracy: 0.001)

            let minView = NSView()
            let minWidthConstraint = minView.dtBindMinWidth(base: 52)
            XCTAssertTrue(minWidthConstraint.isActive)
            XCTAssertEqual(minWidthConstraint.relation, .greaterThanOrEqual)
            XCTAssertEqual(minWidthConstraint.constant, 52, accuracy: 0.001)

            ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
            XCTAssertEqual(widthConstraint.constant, 294, accuracy: 0.001)
            XCTAssertEqual(minWidthConstraint.constant, 78, accuracy: 0.001)

            weakFixed = fixedView
            weakMin = minView
        }

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        XCTAssertNil(weakFixed)
        XCTAssertNil(weakMin)
    }

    func testLibraryDiffReviewSheetScalesRowHeightsLiveAt15x() {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let added = SnippetModel(title: "Added", triggerKeyword: ":add", replacementText: "new body")
        let baseline = [SnippetGroup(name: "General", snippets: [])]
        let candidate = [SnippetGroup(name: "General", snippets: [added])]
        let diff = LibraryDiff.compute(from: baseline, to: candidate)
        let backup = SnippetStore.LibraryBackup(
            url: URL(fileURLWithPath: "/tmp/2026-01-01-save.json"),
            createdAt: Date(),
            kind: .save,
            snippetCount: 1
        )

        let sheet = LibraryDiffReviewSheet(
            mode: .backupRestore(backup: backup),
            diff: diff,
            onAction: { _ in }
        )
        _ = sheet.view

        XCTAssertEqual(sheet.tableView(sheet.tableView, heightOfRow: 0), 28, accuracy: 0.001)
        XCTAssertEqual(sheet.tableView(sheet.tableView, heightOfRow: 1), 58, accuracy: 0.001)
        XCTAssertEqual(sheet.tableView(sheet.tableView, heightOfRow: 99), 54, accuracy: 0.001)
        XCTAssertEqual(sheet.tableView.rowHeight, 54, accuracy: 0.001)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        XCTAssertEqual(sheet.tableView(sheet.tableView, heightOfRow: 0), 42, accuracy: 0.001)
        XCTAssertEqual(sheet.tableView(sheet.tableView, heightOfRow: 1), 87, accuracy: 0.001)
        XCTAssertEqual(sheet.tableView(sheet.tableView, heightOfRow: 99), 81, accuracy: 0.001)
        XCTAssertEqual(sheet.tableView.rowHeight, 81, accuracy: 0.001)
    }

    /// #405 owns the sidebar scaling: it grows with text size but is capped at 256pt
    /// (the nav list scrolls beyond that), so 1.5x lands on the cap rather than 294pt.
    func testPreferencesSidebarWidthScalesWithTextSizeAndCapsAt256() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        let controller = PreferencesViewController(hotkeyManager: nil)
        _ = controller.view

        let sidebarWidth = try XCTUnwrap(controller.sidebarWidthConstraintForTesting)
        XCTAssertEqual(sidebarWidth.constant, 196, accuracy: 0.001)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        XCTAssertEqual(sidebarWidth.constant, 256, accuracy: 0.001)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
    }

    func testSidebarNavRowContrastIndicatorAndBoundedTruncation() {
        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(
                textScale: 1.0,
                increaseContrast: false,
                differentiateWithoutColor: false
            )
        )
        let row = SidebarNavRow(tab: .general, index: 0, target: nil, action: nil)
        row.isSelectedRow = true
        let window = hostInWindow(row)
        _ = window

        XCTAssertFalse(row.isShowingSelectionIndicatorBar)
        XCTAssertEqual(row.activeSelectionBorderWidth, 1.0, accuracy: 0.001)

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(
                textScale: 1.5,
                increaseContrast: true,
                differentiateWithoutColor: true
            )
        )

        XCTAssertTrue(row.isShowingSelectionIndicatorBar)
        XCTAssertEqual(row.activeSelectionBorderWidth, 2.0, accuracy: 0.001)

        let narrowBounds = NSRect(x: 0, y: 0, width: 120, height: 45)
        let textRect = row.titleDrawingRect(for: narrowBounds, iconWidth: 18, textHeight: 20)
        XCTAssertGreaterThanOrEqual(textRect.minX, 34)
        XCTAssertLessThanOrEqual(textRect.maxX, narrowBounds.width)
        XCTAssertGreaterThan(textRect.width, 0)

        row.frame = narrowBounds
        row.display()
    }

    func testAccessibleSliderRowAndInventoryRowScaleMinWidthsAt15x() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let sliderRow = AccessibleSliderRow(
            title: "Speaking Rate",
            range: 0.5...2.0,
            value: 1.0,
            formatValue: { String(format: "%.1f×", $0) }
        )
        let inventoryRow = AccessibleInventoryRow(
            name: "Apple Speech",
            source: "Built-in",
            statusText: "Ready",
            statusColor: DevTypeTheme.statusGreen
        )

        let sliderWidth = try XCTUnwrap(
            sliderRow.valueLabel.constraints.first {
                $0.firstAttribute == .width && $0.relation == .greaterThanOrEqual
            }
        )
        let sourceWidth = try XCTUnwrap(
            inventoryRow.sourceLabel.constraints.first {
                $0.firstAttribute == .width && $0.relation == .greaterThanOrEqual
            }
        )

        XCTAssertEqual(sliderWidth.constant, 52, accuracy: 0.001)
        XCTAssertEqual(sourceWidth.constant, 76, accuracy: 0.001)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        XCTAssertEqual(sliderWidth.constant, 78, accuracy: 0.001)
        XCTAssertEqual(sourceWidth.constant, 114, accuracy: 0.001)
    }

    func testPreferencesTableRowLabelsScaleFontsLiveWithoutReload() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let pane = PreferencesPaneViewController()
        let table = NSTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("col"))
        table.addTableColumn(column)

        let monoLabel = pane.makeRowLabel(
            in: table,
            column: column,
            text: "⌘⇧K  ·  Insert",
            style: .caption2,
            family: .monospaced
        )
        let systemLabel = pane.makeRowLabel(
            in: table,
            column: nil,
            text: "Natural tone",
            style: .caption2,
            family: .system
        )

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ThemeEngineDelivery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let policyStore = AppInjectionPolicyStore(fileURL: tempDir.appendingPathComponent("policies.json"))
        let editor = DeliveryRulesEditorView(
            policyStore: policyStore,
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { _ in },
            feedbackSound: {}
        )
        editor.bundleIDField.stringValue = "com.example.Editor"
        editor.saveRuleTapped()
        let deliveryLabel = try XCTUnwrap(
            editor.tableView(editor.rulesTableView, viewFor: nil, row: 0) as? NSTextField
        )

        let baseMonoSize = try XCTUnwrap(monoLabel.font?.pointSize)
        let baseSystemSize = try XCTUnwrap(systemLabel.font?.pointSize)
        let baseDeliverySize = try XCTUnwrap(deliveryLabel.font?.pointSize)

        let maxSnapshot = ThemeSnapshot(textScale: 1.5)
        ThemeEngine.shared.applySimulatedSnapshot(maxSnapshot)

        XCTAssertGreaterThan(try XCTUnwrap(monoLabel.font?.pointSize), baseMonoSize)
        XCTAssertGreaterThan(try XCTUnwrap(systemLabel.font?.pointSize), baseSystemSize)
        XCTAssertGreaterThan(try XCTUnwrap(deliveryLabel.font?.pointSize), baseDeliverySize)
        XCTAssertEqual(
            monoLabel.font?.pointSize,
            maxSnapshot.font(for: .caption2, family: .monospaced).pointSize
        )
        XCTAssertEqual(
            systemLabel.font?.pointSize,
            maxSnapshot.font(for: .caption2, family: .system).pointSize
        )
        XCTAssertEqual(
            deliveryLabel.font?.pointSize,
            maxSnapshot.font(for: .caption2, family: .monospaced).pointSize
        )
    }

    func testIconBadgeViewRegeneratesSymbolBitmapOnContrastAndAppearanceChanges() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(increaseContrast: false))

        weak var weakBadge: IconBadgeView?

        try autoreleasepool {
            let badge = IconBadgeView(symbol: "gearshape", tint: DevTypeTheme.accent)
            let window = hostInWindow(badge)
            window.appearance = NSAppearance(named: .darkAqua)

            let imageView = try XCTUnwrap(findView(ofType: NSImageView.self, in: badge))
            let initialImage = try XCTUnwrap(imageView.image)
            XCTAssertEqual(badge.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)

            window.appearance = NSAppearance(named: .accessibilityHighContrastDarkAqua)
            ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(increaseContrast: true))

            let updatedImage = try XCTUnwrap(imageView.image)
            XCTAssertTrue(
                updatedImage !== initialImage,
                "IconBadgeView.applyTint must regenerate its tinted symbol bitmap on appearance/contrast updates"
            )
            XCTAssertEqual(badge.layer?.borderWidth ?? 0, 1.5, accuracy: 0.001)

            weakBadge = badge
        }

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(increaseContrast: false))
        XCTAssertNil(weakBadge)
    }

    func testStatsSparklineViewReactsToIncreaseContrastAndDifferentiateWithoutColor() {
        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(increaseContrast: false, differentiateWithoutColor: false)
        )

        weak var weakSparkline: StatsSparklineView?

        autoreleasepool {
            let sparkline = StatsSparklineView()
            sparkline.setPoints([1, 4, 2, 7, 5])
            let window = hostInWindow(sparkline)
            _ = window

            XCTAssertEqual(sparkline.strokeAlpha, 0.6, accuracy: 0.001)
            XCTAssertEqual(sparkline.strokeLineWidth, 2.0, accuracy: 0.001)
            XCTAssertFalse(sparkline.showsPointMarkers)

            ThemeEngine.shared.applySimulatedSnapshot(
                ThemeSnapshot(increaseContrast: true, differentiateWithoutColor: true)
            )

            XCTAssertEqual(sparkline.strokeAlpha, 1.0, accuracy: 0.001)
            XCTAssertEqual(sparkline.strokeLineWidth, 2.5, accuracy: 0.001)
            XCTAssertTrue(sparkline.showsPointMarkers)

            sparkline.display()
            weakSparkline = sparkline
        }

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(increaseContrast: false))
        XCTAssertNil(weakSparkline)
    }

    func testCrashReporterScrollsVerticallyAndKeepsFooterButtonsInBoundsAt15x() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        let incident = CrashIncidentRecord(
            appVersion: "1.4.0",
            macOSVersion: "Version 15.0",
            ipsFilename: nil,
            exceptionType: "EXC_BREAKPOINT",
            faultingQueue: "com.devtype.main"
        )
        let controller = CrashReporterWindowController(
            incident: incident,
            loadPreviewImmediately: false
        )
        defer { controller.close() }

        let window = try XCTUnwrap(controller.window)
        window.setContentSize(CrashReporterWindowController.minimumContentSize)
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        root.layoutSubtreeIfNeeded()

        let scrollContainer = try XCTUnwrap(findView(ofType: ThemedSheetScrollContainer.self, in: root))
        let status = try XCTUnwrap(controller.statusLabel)
        XCTAssertTrue(status.isDescendant(of: scrollContainer.bodyView))
        XCTAssertEqual(status.preferredMaxLayoutWidth, 0, accuracy: 0.001)

        let buttons = [
            try XCTUnwrap(controller.dismissButton),
            try XCTUnwrap(controller.reportIssueButton),
            try XCTUnwrap(controller.revealButton),
            try XCTUnwrap(controller.exportButton)
        ]
        for button in buttons {
            XCTAssertTrue(
                button.isDescendant(of: scrollContainer.footerView),
                "CrashReporter footer button \(button.title) must live inside ThemedSheetScrollContainer.footerView"
            )
            let frameInRoot = button.convert(button.bounds, to: root)
            XCTAssertTrue(
                root.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frameInRoot),
                "CrashReporter footer button \(button.title) (\(frameInRoot)) must stay inside window bounds (\(root.bounds)) at 1.5x"
            )
        }
    }

    func testPermissionDragCompanionScalesWidthLiveClampsToVisibleFrameAndDeallocates() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        weak var weakController: PermissionDragCompanionController?
        var simulatedVisibleFrame = NSRect(x: 0, y: 0, width: 1_440, height: 900)

        try autoreleasepool {
            let controller = PermissionDragCompanionController(
                probe: {
                    PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
                },
                isPackagedProvider: { true },
                bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
                revealInFinder: { _ in },
                copyPath: { _ in },
                pollInterval: 0,
                autoDismissDelay: 0,
                visibleFrameProvider: { simulatedVisibleFrame }
            )
            controller.show(for: .accessibility)
            let panel = try XCTUnwrap(controller.panelForTesting)
            XCTAssertEqual(panel.contentRect(forFrameRect: panel.frame).width, 300, accuracy: 0.5)

            ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
            XCTAssertEqual(panel.contentRect(forFrameRect: panel.frame).width, 450, accuracy: 0.5)

            controller.dismiss()

            simulatedVisibleFrame = NSRect(x: 0, y: 0, width: 400, height: 700)
            controller.show(for: .accessibility)
            let compactPanel = try XCTUnwrap(controller.panelForTesting)
            XCTAssertLessThanOrEqual(
                compactPanel.contentRect(forFrameRect: compactPanel.frame).width,
                376.5,
                "PermissionDragCompanionController must clamp scaled width to visibleFrame"
            )
            controller.dismiss()

            weakController = controller
        }

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        XCTAssertNil(weakController)
    }

    // MARK: - Additional Scaling & Font Source-Contract Guardrails

    private func staticFontAssignmentViolations(in text: String, fileName: String) throws -> [String] {
        let pattern = try NSRegularExpression(pattern: #"\.font\s*="#)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return pattern.firstMatch(in: text, range: range) != nil ? [fileName] : []
    }

    func testNoStaticFontAssignmentsInPreferencesSources() throws {
        let prefsRoot = SourceTree.root.appendingPathComponent("Sources/DevTypeAppCore/Preferences")
        guard let enumerator = FileManager.default.enumerator(
            at: prefsRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            XCTFail("Could not enumerate Sources/DevTypeAppCore/Preferences")
            return
        }

        var violations: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            violations.append(
                contentsOf: try staticFontAssignmentViolations(in: text, fileName: url.lastPathComponent)
            )
        }
        XCTAssertTrue(
            violations.isEmpty,
            "Static .font = assignments are forbidden in Preferences; bind fonts with dtBindFont(...) or DevTypeTheme.makeLabel(...). Found in: \(violations.joined(separator: ", "))"
        )

        let synthetic = "label.font = DevTypeTheme.mono(.caption2)"
        XCTAssertFalse(try staticFontAssignmentViolations(in: synthetic, fileName: "SyntheticPrefs.swift").isEmpty)
    }

    private func unscaledHeightOfRowViolations(in text: String, fileName: String) throws -> [String] {
        let signaturePattern = try NSRegularExpression(
            pattern: #"func\s+tableView\s*\([^)]*heightOfRow\s+[A-Za-z0-9_]+\s*:\s*Int\s*\)\s*->\s*CGFloat\s*\{"#
        )
        let literalReturnPattern = try NSRegularExpression(
            pattern: #"\breturn\s+[0-9]+(?:\.[0-9]+)?\b"#
        )
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var violations: [String] = []

        for match in signaturePattern.matches(in: text, range: range) {
            guard let matchRange = Range(match.range, in: text) else { continue }
            var depth = 0
            var cursor = text.index(before: matchRange.upperBound)
            var bodyEnd = text.endIndex
            while cursor < text.endIndex {
                let ch = text[cursor]
                if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        bodyEnd = text.index(after: cursor)
                        break
                    }
                }
                cursor = text.index(after: cursor)
            }
            let body = String(text[matchRange.lowerBound..<bodyEnd])
            let bodyRange = NSRange(body.startIndex..<body.endIndex, in: body)
            let hasLiteralReturn = literalReturnPattern.firstMatch(in: body, range: bodyRange) != nil
            let usesThemeScaling = body.contains("rowHeight(base:")
                || body.contains("ThemeEngine.shared.snapshot")
                || body.contains("ThemeEngine.currentSnapshot")
            if hasLiteralReturn || !usesThemeScaling {
                violations.append(fileName)
            }
        }
        return violations
    }

    func testAllHeightOfRowDelegatesScaleWithThemeSnapshot() throws {
        var violations: [String] = []
        for url in try appCoreSwiftFiles() {
            let text = try String(contentsOf: url, encoding: .utf8)
            violations.append(
                contentsOf: try unscaledHeightOfRowViolations(in: text, fileName: url.lastPathComponent)
            )
        }
        XCTAssertTrue(
            violations.isEmpty,
            "Every tableView(_:heightOfRow:) delegate must scale row heights via ThemeSnapshot. Found unscaled delegates in: \(violations.joined(separator: ", "))"
        )

        let synthetic = """
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            return 58
        }
        """
        XCTAssertFalse(
            try unscaledHeightOfRowViolations(in: synthetic, fileName: "SyntheticSheet.swift").isEmpty
        )
    }
}
