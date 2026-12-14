import AppKit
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
                    decl.body.contains("func becomeFirstResponder()"),
                    "\(decl.name) in \(decl.file) must override becomeFirstResponder() to redraw its focus ring"
                )
                XCTAssertTrue(
                    decl.body.contains("func resignFirstResponder()"),
                    "\(decl.name) in \(decl.file) must override resignFirstResponder() to clear its focus ring"
                )
            }
        }

        XCTAssertFalse(
            checkedControls.isEmpty,
            "Expected to verify at least one custom interactive control in Sources/DevTypeAppCore"
        )
        for expected in ["GlassTextField ", "ThemedButton ", "IconChoiceButton ", "ColorSwatchButton ", "HomeShortcutPillButton "] {
            XCTAssertTrue(
                checkedControls.contains { $0.hasPrefix(expected) },
                "Expected \(expected.trimmingCharacters(in: .whitespaces)) to be verified by the interactive focus-ring contract: \(checkedControls)"
            )
        }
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
        let source = try SourceTree.text("Sources/DevTypeAppCore/SnippetImportPreviewSheet.swift")
        XCTAssertTrue(
            source.contains("private var filterButtons: [(filter: DiagnosticFilter, button: ThemedButton)]"),
            "SnippetImportPreviewSheet diagnostic filter chips must use ThemedButton to inherit DevTypeFocusRing"
        )
        XCTAssertTrue(
            source.contains("let btn = ThemedButton("),
            "SnippetImportPreviewSheet must construct diagnostic filter chips with ThemedButton"
        )
    }
}
