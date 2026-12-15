import AppKit
import Carbon.HIToolbox
import XCTest
import ExpanderEngine
import SourceTreeTestSupport
@testable import DevTypeAppCore

/// Accessibility source-contract and runtime tests for DevType's shared AppKit
/// control primitives (`DevTypeTheme.drawFocusRing`, `SplitCapsuleButton`,
/// `ShortcutRecorderView`, `HomeConflictBannerView`, `HomeChecklistRowButton`,
/// and `HomeSnippetRowButton`).
final class AccessibleControlPrimitivesTests: XCTestCase {

    override func tearDown() {
        DevTypeFocusRing.fullKeyboardAccessOverride = nil
        DevTypeFocusRing.keyWindowOverride = nil
        DevTypeAccessibility.increaseContrastOverride = nil
        super.tearDown()
    }

    // MARK: - Source-contract helpers

    private struct ClassDeclaration {
        let file: String
        let name: String
        let superclass: String
        let body: String
    }

    private func appCoreSwiftFiles() throws -> [URL] {
        let root = SourceTree.root.appendingPathComponent("Sources/DevTypeAppCore", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: nil
        ) else {
            XCTFail("Failed to enumerate Sources/DevTypeAppCore")
            return []
        }
        var urls: [URL] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            urls.append(url)
        }
        return urls.sorted { $0.path < $1.path }
    }

    /// Extracts top-level and nested `class Name: Superclass { ... }` declarations
    /// while skipping comments and string literals when balancing braces.
    private func extractClassDeclarations(from source: String, file: String) -> [ClassDeclaration] {
        let pattern = #"(?:private\s+|fileprivate\s+|internal\s+|public\s+)?(?:final\s+)?class\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*([A-Za-z_][A-Za-z0-9_]*)[^{]*\{"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsSource = source as NSString
        let matches = regex.matches(in: source, range: NSRange(location: 0, length: nsSource.length))
        var declarations: [ClassDeclaration] = []

        for match in matches {
            guard let nameRange = Range(match.range(at: 1), in: source),
                  let superRange = Range(match.range(at: 2), in: source),
                  let fullRange = Range(match.range, in: source) else {
                continue
            }
            let name = String(source[nameRange])
            let superclass = String(source[superRange])
            let openBraceIndex = source.index(before: fullRange.upperBound)
            if let closeBraceIndex = matchingClosingBrace(in: source, openBrace: openBraceIndex) {
                let body = String(source[openBraceIndex...closeBraceIndex])
                declarations.append(ClassDeclaration(
                    file: file,
                    name: name,
                    superclass: superclass,
                    body: body
                ))
            }
        }
        return declarations
    }

    private func matchingClosingBrace(in source: String, openBrace: String.Index) -> String.Index? {
        var depth = 0
        var index = openBrace
        var inString = false
        var inLineComment = false
        var inBlockComment = false

        while index < source.endIndex {
            let ch = source[index]
            let next = source.index(after: index)

            if inLineComment {
                if ch == "\n" { inLineComment = false }
                index = next
                continue
            }
            if inBlockComment {
                if ch == "*", next < source.endIndex, source[next] == "/" {
                    inBlockComment = false
                    index = source.index(after: next)
                    continue
                }
                index = next
                continue
            }
            if inString {
                if ch == "\\", next < source.endIndex {
                    index = source.index(after: next)
                    continue
                }
                if ch == "\"" { inString = false }
                index = next
                continue
            }

            if ch == "/", next < source.endIndex {
                if source[next] == "/" {
                    inLineComment = true
                    index = source.index(after: next)
                    continue
                }
                if source[next] == "*" {
                    inBlockComment = true
                    index = source.index(after: next)
                    continue
                }
            }
            if ch == "\"" {
                inString = true
                index = next
                continue
            }
            if ch == "{" {
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0 { return index }
            }
            index = next
        }
        return nil
    }

    // MARK: - Source-contract tests

    func testCustomInteractiveControlsDoNotSuppressFocusRingWithoutCustomDrawing() throws {
        let interactiveBaseClasses: Set<String> = ["NSButton", "NSControl", "NSTextField", "ThemedTextField"]
        let focusRingPattern = try NSRegularExpression(pattern: #"(?<![.\w])(?:self\.)?focusRingType\s*=\s*\.none\b"#)
        let borderlessPattern = try NSRegularExpression(pattern: #"(?<![.\w])(?:self\.)?isBordered\s*=\s*false\b"#)
        let wantsLayerPattern = try NSRegularExpression(pattern: #"(?<![.\w])(?:self\.)?wantsLayer\s*=\s*true\b"#)
        var checkedControls: [String] = []

        for url in try appCoreSwiftFiles() {
            let source = try String(contentsOf: url, encoding: .utf8)
            let relativePath = url.path.replacingOccurrences(of: SourceTree.root.path + "/", with: "")
            let classes = extractClassDeclarations(from: source, file: relativePath)

            for decl in classes {
                let isInteractiveControl = interactiveBaseClasses.contains(decl.superclass)
                    || (decl.superclass == "NSView" && decl.body.contains("acceptsFirstResponder"))
                let bodyRange = NSRange(location: 0, length: (decl.body as NSString).length)
                let suppressesFocusRing = focusRingPattern.firstMatch(in: decl.body, range: bodyRange) != nil
                let isBorderlessLayerBackedButton = decl.superclass == "NSButton"
                    && borderlessPattern.firstMatch(in: decl.body, range: bodyRange) != nil
                    && wantsLayerPattern.firstMatch(in: decl.body, range: bodyRange) != nil
                guard (isInteractiveControl && suppressesFocusRing) || isBorderlessLayerBackedButton else {
                    continue
                }
                checkedControls.append("\(decl.name) (\(decl.file))")

                XCTAssertTrue(
                    decl.body.contains("DevTypeTheme.drawFocusRing("),
                    "\(decl.name) in \(decl.file) must draw its focus ring through DevTypeTheme.drawFocusRing"
                )
                XCTAssertTrue(
                    decl.body.contains("func viewDidMoveToWindow()"),
                    "\(decl.name) in \(decl.file) must override viewDidMoveToWindow() to attach its DevTypeFocusRing"
                )
                XCTAssertTrue(
                    decl.body.contains("func becomeFirstResponder()"),
                    "\(decl.name) in \(decl.file) must override becomeFirstResponder() to redraw its focus ring"
                )
                XCTAssertTrue(
                    decl.body.contains("func resignFirstResponder()"),
                    "\(decl.name) in \(decl.file) must override resignFirstResponder() to clear its focus ring"
                )
                let usesExplicitFocusRing = decl.body.contains("DevTypeFocusRing(")
                    && decl.body.contains("focusRing.attach(")
                    && decl.body.contains("focusRing.didBecomeFirstResponder(")
                    && decl.body.contains("focusRing.didResignFirstResponder(")
                let usesExtensionFocusRing = decl.body.contains("dtAttachFocusRing(")
                    && decl.body.contains("dtFocusRingDidBecomeFirstResponder()")
                    && decl.body.contains("dtFocusRingDidResignFirstResponder()")
                XCTAssertTrue(
                    usesExplicitFocusRing || usesExtensionFocusRing,
                    "\(decl.name) in \(decl.file) must manage its focus ring via an explicit DevTypeFocusRing or NSView dt* focus-ring lifecycle helpers"
                )
            }
        }

        XCTAssertFalse(
            checkedControls.isEmpty,
            "Expected to verify at least one custom interactive control in Sources/DevTypeAppCore"
        )
        for expected in [
            "GlassTextField ",
            "ThemedButton ",
            "IconChoiceButton ",
            "ColorSwatchButton ",
            "HomeShortcutPillButton ",
            "CapsuleButton ",
            "GlassIconButton ",
            "SplitCapsuleSegmentButton ",
            "SidebarNavRow ",
            "HomeConflictBannerPrimaryButton ",
            "HomeChecklistRowButton ",
            "HomeSnippetRowButton ",
            "HUDActionPillButton ",
            "ShortcutRecorderView ",
            "SecretLockStatusButton "
        ] {
            XCTAssertTrue(
                checkedControls.contains { $0.hasPrefix(expected) },
                "Expected \(expected.trimmingCharacters(in: .whitespaces)) to be verified by the interactive focus-ring contract: \(checkedControls)"
            )
        }
    }

    func testDrawFocusRingResolvesAssociatedPolicyWithoutRawFirstResponderFallback() throws {
        let themeSource = try SourceTree.text("Sources/DevTypeAppCore/DevTypeTheme.swift")
        XCTAssertTrue(
            themeSource.contains("let resolvedPolicy = policy ?? view.dtFocusRing()"),
            "DevTypeTheme.drawFocusRing must resolve an omitted policy through view.dtFocusRing()"
        )
        XCTAssertFalse(
            themeSource.contains("guard view.window?.firstResponder === view else { return }"),
            "DevTypeTheme.drawFocusRing must not fall back to an unchecked firstResponder comparison"
        )
    }

    /// One focus-ring primitive: a control that keeps a `DevTypeFocusRing` policy (key window,
    /// Full Keyboard Access, field editor) still paints through `DevTypeTheme.drawFocusRing`,
    /// passing the policy, and never strokes a second ring of its own.
    func testFocusRingPolicyControlsPaintThroughTheSharedPrimitiveOnce() throws {
        var policyControls: [String] = []
        for url in try appCoreSwiftFiles() {
            let source = try String(contentsOf: url, encoding: .utf8)
            let relativePath = url.path.replacingOccurrences(of: SourceTree.root.path + "/", with: "")
            for decl in extractClassDeclarations(from: source, file: relativePath)
                where decl.body.contains("DevTypeFocusRing(") && decl.body.contains("override func draw(") {
                policyControls.append("\(decl.name) (\(decl.file))")
                let draws = decl.body.components(separatedBy: "DevTypeTheme.drawFocusRing(").count - 1
                XCTAssertEqual(draws, 1, "\(decl.name) in \(decl.file) must draw exactly one focus ring")
                XCTAssertTrue(
                    decl.body.contains("policy: focusRing"),
                    "\(decl.name) in \(decl.file) must pass its DevTypeFocusRing policy to DevTypeTheme.drawFocusRing"
                )
            }
        }
        for expected in [
            "ToggleChip ",
            "ComposerPillButton ",
            "FocusRingTextField ",
            "GlassTextField ",
            "ThemedButton ",
            "IconChoiceButton ",
            "ColorSwatchButton ",
            "HomeShortcutPillButton ",
            "StarterTriggerChipButton "
        ] {
            XCTAssertTrue(policyControls.contains { $0.hasPrefix(expected) }, "\(policyControls)")
        }
    }

    func testCustomButtonNSViewSubclassesImplementAccessibilityPerformPress() throws {
        let buttonRolePattern = try NSRegularExpression(
            pattern: #"(?<![.\w])(?:self\.)?setAccessibilityRole\(\s*(?:NSAccessibility\.Role)?\.button\s*\)"#
        )
        var customButtonViews: [String] = []

        for url in try appCoreSwiftFiles() {
            let source = try String(contentsOf: url, encoding: .utf8)
            let relativePath = url.path.replacingOccurrences(of: SourceTree.root.path + "/", with: "")
            let classes = extractClassDeclarations(from: source, file: relativePath)

            for decl in classes where decl.superclass == "NSView" {
                let bodyRange = NSRange(location: 0, length: (decl.body as NSString).length)
                let emulatesButton = buttonRolePattern.firstMatch(in: decl.body, range: bodyRange) != nil
                guard emulatesButton else { continue }
                customButtonViews.append("\(decl.name) (\(decl.file))")

                XCTAssertTrue(
                    decl.body.contains("func accessibilityPerformPress()"),
                    "\(decl.name) in \(decl.file) is an NSView with .button role and must implement accessibilityPerformPress()"
                )
            }
        }

        XCTAssertTrue(
            customButtonViews.contains(where: { $0.hasPrefix("ShortcutRecorderView ") }),
            "Expected ShortcutRecorderView to be verified by the custom .button NSView contract"
        )
    }

    // MARK: - Runtime AppKit control tests

    @MainActor
    private final class ActionSpy: NSObject {
        var primaryCount = 0
        var disclosureCount = 0

        @objc func primaryTapped() { primaryCount += 1 }
        @objc func disclosureTapped() { disclosureCount += 1 }
    }

    @MainActor
    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    @MainActor
    func testSplitCapsuleButtonComposesTwoNativeAccessibleButtons() {
        _ = NSApplication.shared
        let spy = ActionSpy()
        let split = SplitCapsuleButton(
            title: "New Snippet",
            symbol: "plus",
            disclosureTooltip: "Add from Template",
            target: spy,
            primaryAction: #selector(ActionSpy.primaryTapped),
            disclosureAction: #selector(ActionSpy.disclosureTapped)
        )

        XCTAssertEqual(split.accessibilityRole(), .group)
        XCTAssertEqual(split.primaryButton.accessibilityRole(), .button)
        XCTAssertEqual(split.disclosureButton.accessibilityRole(), .button)
        XCTAssertEqual(split.primaryButton.accessibilityLabel(), "New Snippet")
        XCTAssertEqual(split.disclosureButton.accessibilityLabel(), "Add from Template")
        XCTAssertTrue(split.primaryButton.superview === split)
        XCTAssertTrue(split.disclosureButton.superview === split)

        split.primaryButton.performClick(nil)
        split.disclosureButton.performClick(nil)

        XCTAssertEqual(spy.primaryCount, 1)
        XCTAssertEqual(spy.disclosureCount, 1)
    }

    @MainActor
    func testShortcutRecorderArmsViaAccessibilityPerformPressAndSurfacesBareKeyError() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let recorder = ShortcutRecorderView(
            shortcut: nil,
            accessibilityLabel: loc.s("prefs.hotkeys.inlineSearch")
        )

        XCTAssertEqual(recorder.accessibilityRole(), .button)
        XCTAssertEqual(recorder.accessibilityLabel(), loc.s("prefs.hotkeys.inlineSearch"))
        XCTAssertFalse(recorder.isRecording)
        XCTAssertTrue(recorder.errorCaptionLabel.isHidden)

        XCTAssertTrue(recorder.accessibilityPerformPress())
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(recorder.accessibilityValue() as? String, loc.s("shortcut.recording"))

        let bareKeyEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "a",
                charactersIgnoringModifiers: "a",
                isARepeat: false,
                keyCode: 0
            )
        )
        recorder.keyDown(with: bareKeyEvent)

        XCTAssertTrue(recorder.isRecording, "Recorder should stay armed after rejecting a bare key")
        XCTAssertEqual(recorder.validationMessage, loc.s("shortcut.needsModifier"))
        XCTAssertFalse(recorder.errorCaptionLabel.isHidden)
        XCTAssertEqual(recorder.errorCaptionLabel.stringValue, loc.s("shortcut.needsModifier"))
    }

    @MainActor
    func testAllFivePreferencesShortcutRecordersHaveDistinctLocalizedLabels() {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en

        let hotkeys = HotkeysPreferencesViewController()
        let ai = AIPreferencesViewController()
        let voice = VoicePreferencesViewController()

        let controllers: [NSViewController] = [hotkeys, ai, voice]
        let recorders = controllers.flatMap { controller in
            descendants(of: controller.view).compactMap { $0 as? ShortcutRecorderView }
        }

        XCTAssertEqual(recorders.count, 6, "Expected 6 ShortcutRecorderView instances across Preferences")
        let labels = recorders.compactMap { $0.accessibilityLabel() }.filter { !$0.isEmpty }
        XCTAssertEqual(labels.count, 6, "Every ShortcutRecorderView must expose a non-empty accessibilityLabel")
        XCTAssertEqual(Set(labels).count, 6, "All 6 ShortcutRecorderView instances must expose distinct labels")
    }

    @MainActor
    private func makeKeyPanel() -> FormKeyablePanel {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 220),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        return panel
    }

    @MainActor
    private func renderIntoBitmap(_ view: NSView) throws {
        let size = view.bounds.size
        let width = max(1, Int(ceil(size.width)))
        let height = max(1, Int(ceil(size.height)))
        let rep = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .calibratedRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        view.cacheDisplay(in: view.bounds, to: rep)
    }

    @MainActor
    func testGlassTextFieldShowsFocusRingWithoutFKAAndPreservesOnFocusCallback() throws {
        _ = NSApplication.shared
        let panel = makeKeyPanel()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 220))
        panel.contentView = root
        defer { panel.close() }

        let field = GlassTextField()
        field.frame = NSRect(x: 16, y: 20, width: 180, height: 24)
        let fallback = NSTextField(frame: NSRect(x: 16, y: 80, width: 120, height: 24))
        var focusCount = 0
        field.onFocus = { focusCount += 1 }
        root.addSubview(field)
        root.addSubview(fallback)

        XCTAssertEqual(field.focusRingType, .none)

        DevTypeFocusRing.fullKeyboardAccessOverride = false
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))

        XCTAssertTrue(panel.makeFirstResponder(field))
        XCTAssertEqual(focusCount, 1, "GlassTextField must preserve its onFocus callback")
        XCTAssertTrue(
            field.isShowingFocusRing,
            "GlassTextField must show its focus ring even when Full Keyboard Access is off"
        )
        try renderIntoBitmap(field)

        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertFalse(field.isShowingFocusRing, "GlassTextField must clear focus ring when window resigns key")

        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertTrue(field.isShowingFocusRing, "GlassTextField must restore focus ring when window becomes key")

        XCTAssertTrue(panel.makeFirstResponder(fallback))
        XCTAssertFalse(field.isShowingFocusRing, "GlassTextField must clear focus ring after resigning first responder")
    }

    @MainActor
    func testUpdatedBorderlessButtonsRespectFocusRingLifecycleAndFullKeyboardAccess() throws {
        _ = NSApplication.shared
        let panel = makeKeyPanel()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 220))
        panel.contentView = root
        defer { panel.close() }

        let themedButton = ThemedButton(
            background: { DevTypeTheme.subtleControlFill },
            cornerRadius: 6
        )
        themedButton.isBordered = false
        themedButton.title = "Action"

        let iconChoice = IconChoiceButton(symbolName: "star.fill", target: nil, action: nil)
        let colorSwatch = ColorSwatchButton(colorHex: "#DC2626", target: nil, action: nil)
        let pill = PillBadgeView(text: "⌥⌘A", tint: DevTypeTheme.accent)
        let shortcutPill = HomeShortcutPillButton(pill: pill, tooltip: "AI Shortcut", target: nil, action: nil)
        let starterChip = StarterTriggerChipButton(
            snippet: SnippetModel(title: "Signature", triggerKeyword: ";sig", replacementText: "Best"),
            target: nil,
            action: nil
        )
        let fallback = NSTextField(frame: NSRect(x: 16, y: 140, width: 120, height: 24))

        let controls: [(String, NSButton, () -> Bool)] = [
            ("ThemedButton", themedButton, { themedButton.isShowingFocusRing }),
            ("IconChoiceButton", iconChoice, { iconChoice.isShowingFocusRing }),
            ("ColorSwatchButton", colorSwatch, { colorSwatch.isShowingFocusRing }),
            ("HomeShortcutPillButton", shortcutPill, { shortcutPill.isShowingFocusRing }),
            ("StarterTriggerChipButton", starterChip, { starterChip.isShowingFocusRing })
        ]

        for (index, (name, button, _)) in controls.enumerated() {
            XCTAssertEqual(button.focusRingType, .none, "\(name) must suppress AppKit default focus ring")
            button.frame = NSRect(x: 16 + CGFloat(index) * 90, y: 24, width: 76, height: 28)
            root.addSubview(button)
        }
        root.addSubview(fallback)
        root.layoutSubtreeIfNeeded()

        // HomeShortcutPillButton must stack its focus-ring overlay above PillBadgeView without stealing clicks.
        let pillIndex = try XCTUnwrap(shortcutPill.subviews.firstIndex { $0 === pill })
        XCTAssertGreaterThan(
            shortcutPill.subviews.count - 1,
            pillIndex,
            "HomeShortcutPillButton must render its focus ring in a subview stacked above PillBadgeView"
        )
        let centerInRoot = NSPoint(x: shortcutPill.frame.midX, y: shortcutPill.frame.midY)
        XCTAssertTrue(
            shortcutPill.hitTest(centerInRoot) === shortcutPill,
            "HomeShortcutPillButton focus-ring overlay must not intercept pointer hit testing"
        )

        DevTypeFocusRing.fullKeyboardAccessOverride = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))

        for (name, button, isShowing) in controls {
            XCTAssertTrue(panel.makeFirstResponder(button), "\(name) must accept first responder")
            XCTAssertTrue(isShowing(), "\(name) must show focus ring while first responder in key window")
            try renderIntoBitmap(button)

            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            XCTAssertFalse(isShowing(), "\(name) must clear focus ring when window resigns key")

            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            XCTAssertTrue(isShowing(), "\(name) must restore focus ring when window becomes key")

            DevTypeFocusRing.fullKeyboardAccessOverride = false
            XCTAssertFalse(isShowing(), "\(name) must hide focus ring when Full Keyboard Access is off")
            DevTypeFocusRing.fullKeyboardAccessOverride = true

            XCTAssertTrue(panel.makeFirstResponder(fallback))
            XCTAssertFalse(isShowing(), "\(name) must clear focus ring after resigning first responder")
        }
    }

    func testImportPreviewDiagnosticFilterChipsUseThemedButton() throws {
        let chipBarSource = try SourceTree.text("Sources/DevTypeAppCore/AccessibleFilterChipBar.swift")
        XCTAssertTrue(
            chipBarSource.contains("let btn = ThemedButton("),
            "AccessibleFilterChipBar must construct filter chips with ThemedButton to inherit DevTypeFocusRing"
        )
        let importSource = try SourceTree.text("Sources/DevTypeAppCore/SnippetImportPreviewSheet.swift")
        XCTAssertTrue(
            importSource.contains("AccessibleFilterChipBar<DiagnosticFilter>"),
            "SnippetImportPreviewSheet diagnostic filter chips must use AccessibleFilterChipBar"
        )
        let diffSource = try SourceTree.text("Sources/DevTypeAppCore/LibraryDiffReviewSheet.swift")
        XCTAssertTrue(
            diffSource.contains("AccessibleFilterChipBar<ChangeFilter>"),
            "LibraryDiffReviewSheet change filter chips must use AccessibleFilterChipBar"
        )
    }

    @MainActor
    func testExtensionManagedControlsRespectKeyWindowFullKeyboardAccessAndDeallocation() throws {
        _ = NSApplication.shared
        let panel = makeKeyPanel()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        panel.contentView = root
        defer { panel.close() }

        let spy = ActionSpy()
        let capsule = CapsuleButton(title: "All", style: .secondary, target: nil, action: nil)
        let iconButton = GlassIconButton(symbol: "plus", accessibilityLabel: "Add", target: nil, action: nil)
        let split = SplitCapsuleButton(
            title: "New Snippet",
            symbol: "plus",
            disclosureTooltip: "Add from Template",
            target: spy,
            primaryAction: #selector(ActionSpy.primaryTapped),
            disclosureAction: #selector(ActionSpy.disclosureTapped)
        )
        let sidebarRow = SidebarNavRow(tab: .general, index: 0, target: nil, action: nil)
        let conflictPrimary = HomeConflictBannerPrimaryButton(
            tooltip: "View conflicts",
            target: spy,
            action: #selector(ActionSpy.primaryTapped)
        )
        let checklistRow = HomeChecklistRowButton(
            title: "Create snippet",
            subtitle: nil,
            completed: false,
            actionBadgeTitle: "Try",
            actionBadgeTint: DevTypeTheme.accent,
            actionBadgeFont: DevTypeTheme.font(.micro, .semibold),
            target: spy,
            action: #selector(ActionSpy.primaryTapped)
        )
        let snippetRow = HomeSnippetRowButton(
            snippet: SnippetModel(title: "Greeting", triggerKeyword: ";hi", replacementText: "Hello"),
            tooltip: "Open snippet",
            target: nil,
            action: nil
        )
        let recorder = ShortcutRecorderView(shortcut: nil, accessibilityLabel: "Inline search")
        let fallback = NSTextField(frame: NSRect(x: 16, y: 260, width: 120, height: 24))

        let topLevelControls: [NSView] = [
            capsule,
            iconButton,
            split,
            sidebarRow,
            conflictPrimary,
            checklistRow,
            snippetRow,
            recorder
        ]
        for (index, view) in topLevelControls.enumerated() {
            view.frame = NSRect(x: 16, y: CGFloat(index) * 30, width: 180, height: 26)
            root.addSubview(view)
        }
        root.addSubview(fallback)
        root.layoutSubtreeIfNeeded()

        let focusTargets: [(String, NSView)] = [
            ("CapsuleButton", capsule),
            ("GlassIconButton", iconButton),
            ("SplitCapsuleSegmentButton.primary", split.primaryButton),
            ("SplitCapsuleSegmentButton.disclosure", split.disclosureButton),
            ("SidebarNavRow", sidebarRow),
            ("HomeConflictBannerPrimaryButton", conflictPrimary),
            ("HomeChecklistRowButton", checklistRow),
            ("HomeSnippetRowButton", snippetRow),
            ("ShortcutRecorderView", recorder)
        ]

        DevTypeFocusRing.fullKeyboardAccessOverride = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))

        for (name, control) in focusTargets {
            XCTAssertEqual(control.focusRingType, .none, "\(name) must suppress AppKit default focus ring")
            XCTAssertTrue(panel.makeFirstResponder(control), "\(name) must accept first responder")
            XCTAssertTrue(control.dtIsShowingFocusRing, "\(name) must show focus ring while first responder in key window")
            try renderIntoBitmap(control)

            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            XCTAssertFalse(control.dtIsShowingFocusRing, "\(name) must clear focus ring when window resigns key")

            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            XCTAssertTrue(control.dtIsShowingFocusRing, "\(name) must restore focus ring when window becomes key")

            DevTypeFocusRing.fullKeyboardAccessOverride = false
            if control === recorder {
                // ShortcutRecorderView is a click-to-record field: its ring must not depend on
                // Full Keyboard Access, like FocusRingTextField.
                XCTAssertTrue(control.dtIsShowingFocusRing, "\(name) must keep its focus ring when Full Keyboard Access is off")
            } else {
                XCTAssertFalse(control.dtIsShowingFocusRing, "\(name) must hide focus ring when Full Keyboard Access is off")
            }
            DevTypeFocusRing.fullKeyboardAccessOverride = true

            XCTAssertTrue(panel.makeFirstResponder(fallback))
            XCTAssertFalse(control.dtIsShowingFocusRing, "\(name) must clear focus ring after resigning first responder")
        }

        // Associated DevTypeFocusRing instances must deallocate with their host view and detach observers cleanly.
        weak var weakButton: CapsuleButton?
        weak var weakRing: DevTypeFocusRing?
        autoreleasepool {
            let transient = CapsuleButton(title: "Transient", style: .secondary, target: nil, action: nil)
            transient.frame = NSRect(x: 240, y: 16, width: 96, height: 28)
            root.addSubview(transient)
            weakButton = transient
            weakRing = transient.dtFocusRing()
            XCTAssertNotNil(weakRing)
            transient.removeFromSuperview()
        }
        XCTAssertNil(weakButton, "Extension-managed control must deallocate cleanly")
        XCTAssertNil(weakRing, "Associated DevTypeFocusRing must deallocate with its host view")
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }

    @MainActor
    func testShortcutRecorderShowsFocusRingForClickFocusWithoutFullKeyboardAccess() throws {
        _ = NSApplication.shared
        let panel = makeKeyPanel()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        panel.contentView = root
        defer { panel.close() }

        DevTypeFocusRing.fullKeyboardAccessOverride = false
        let recorder = ShortcutRecorderView(shortcut: nil, accessibilityLabel: "Inline search")
        recorder.frame = NSRect(x: 16, y: 16, width: 200, height: 28)
        root.addSubview(recorder)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))

        XCTAssertFalse(recorder.dtFocusRing().requiresFullKeyboardAccess)
        XCTAssertTrue(panel.makeFirstResponder(recorder))
        XCTAssertTrue(
            recorder.dtIsShowingFocusRing,
            "A click-to-record field must show its focus ring without Full Keyboard Access"
        )
    }

    @MainActor
    func testExplicitFocusRingPolicyReplacesALazilyCreatedDefault() {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
        XCTAssertTrue(view.dtFocusRing().requiresFullKeyboardAccess)
        view.dtAttachFocusRing(requiresFullKeyboardAccess: false)
        XCTAssertFalse(
            view.dtFocusRing().requiresFullKeyboardAccess,
            "An explicit attach policy must win over a ring created lazily with the default"
        )
    }

    @MainActor
    func testExtensionManagedControlsScrollIntoViewOnBecomeFirstResponder() {
        _ = NSApplication.shared
        let panel = makeKeyPanel()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 220))
        panel.contentView = root
        defer { panel.close() }

        let horizontalScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 160, height: 48))
        horizontalScroll.hasHorizontalScroller = true
        let horizontalDoc = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 48))
        let overflowChip = CapsuleButton(title: "Disabled", style: .secondary, target: nil, action: nil)
        overflowChip.frame = NSRect(x: 480, y: 8, width: 96, height: 28)
        horizontalDoc.addSubview(overflowChip)
        horizontalScroll.documentView = horizontalDoc
        root.addSubview(horizontalScroll)

        let verticalScroll = NSScrollView(frame: NSRect(x: 0, y: 60, width: 320, height: 120))
        verticalScroll.hasVerticalScroller = true
        let verticalDoc = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 520))
        let overflowRow = HomeSnippetRowButton(
            snippet: SnippetModel(title: "Overflow", triggerKeyword: ";ovf", replacementText: "Overflow"),
            tooltip: "Open snippet",
            target: nil,
            action: nil
        )
        overflowRow.frame = NSRect(x: 8, y: 420, width: 280, height: 28)
        verticalDoc.addSubview(overflowRow)
        verticalScroll.documentView = verticalDoc
        root.addSubview(verticalScroll)
        root.layoutSubtreeIfNeeded()

        XCTAssertFalse(
            horizontalScroll.documentVisibleRect.intersects(overflowChip.frame),
            "Overflow filter chip should start outside the horizontal scroll viewport"
        )
        XCTAssertTrue(panel.makeFirstResponder(overflowChip))
        XCTAssertTrue(
            horizontalScroll.documentVisibleRect.intersects(overflowChip.frame),
            "Focusing an overflow CapsuleButton must scroll it into view"
        )

        XCTAssertFalse(
            verticalScroll.documentVisibleRect.intersects(overflowRow.frame),
            "Overflow Home row should start outside the vertical scroll viewport"
        )
        XCTAssertTrue(panel.makeFirstResponder(overflowRow))
        XCTAssertTrue(
            verticalScroll.documentVisibleRect.intersects(overflowRow.frame),
            "Focusing an overflow HomeSnippetRowButton must scroll it into view"
        )
    }

    @MainActor
    func testShortcutRecorderArmsOnSpaceReturnAndKeypadEnter() throws {
        _ = NSApplication.shared
        let panel = makeKeyPanel()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        panel.contentView = root
        defer { panel.close() }

        let recorder = ShortcutRecorderView(shortcut: nil, accessibilityLabel: "Inline search")
        recorder.frame = NSRect(x: 16, y: 24, width: 180, height: 28)
        root.addSubview(recorder)
        XCTAssertTrue(panel.makeFirstResponder(recorder))

        func makeKeyEvent(
            keyCode: Int,
            characters: String,
            modifiers: NSEvent.ModifierFlags = []
        ) throws -> NSEvent {
            try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: modifiers,
                    timestamp: 0,
                    windowNumber: panel.windowNumber,
                    context: nil,
                    characters: characters,
                    charactersIgnoringModifiers: characters,
                    isARepeat: false,
                    keyCode: UInt16(keyCode)
                )
            )
        }

        let escapeEvent = try makeKeyEvent(keyCode: kVK_Escape, characters: "\u{1B}")

        let armingEvents: [(String, NSEvent)] = [
            ("Space", try makeKeyEvent(keyCode: kVK_Space, characters: " ")),
            ("Return", try makeKeyEvent(keyCode: kVK_Return, characters: "\r")),
            ("Keypad Enter", try makeKeyEvent(keyCode: kVK_ANSI_KeypadEnter, characters: "\u{03}", modifiers: [.numericPad]))
        ]

        for (label, event) in armingEvents {
            XCTAssertFalse(recorder.isRecording)
            recorder.keyDown(with: event)
            XCTAssertTrue(recorder.isRecording, "ShortcutRecorderView must arm recording on \(label)")
            recorder.keyDown(with: escapeEvent)
            XCTAssertFalse(recorder.isRecording, "Escape must disarm ShortcutRecorderView after \(label)")
        }

        let commandReturn = try makeKeyEvent(keyCode: kVK_Return, characters: "\r", modifiers: [.command])
        recorder.keyDown(with: commandReturn)
        XCTAssertFalse(recorder.isRecording, "Chord-modified Return must not arm ShortcutRecorderView")
    }
}
