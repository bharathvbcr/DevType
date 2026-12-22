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
    func testShortcutRecorderAnnouncesTransitionsAndPostsValueChangedNotifications() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared

        var announcements: [String] = []
        let previousObserver = DevTypeAccessibility.announcementObserverForTesting
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }
        defer { DevTypeAccessibility.announcementObserverForTesting = previousObserver }

        let panel = makeKeyPanel()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        panel.contentView = root
        defer { panel.close() }

        let recorder = ShortcutRecorderView(
            shortcut: nil,
            accessibilityLabel: loc.s("prefs.hotkeys.inlineSearch")
        )
        var valueChangedPosts: [String] = []
        recorder.valueChangedObserverForTesting = { valueChangedPosts.append($0) }
        recorder.frame = NSRect(x: 16, y: 24, width: 180, height: 28)
        root.addSubview(recorder)
        XCTAssertTrue(panel.makeFirstResponder(recorder))

        XCTAssertTrue(announcements.isEmpty, "Initial setup must not emit VoiceOver announcements")
        XCTAssertTrue(valueChangedPosts.isEmpty, "Initial setup must not post .valueChanged")

        // Programmatic setShortcut must stay silent for VoiceOver announcements and avoid duplicate .valueChanged.
        recorder.setShortcut(.inlineSearchDefault)
        XCTAssertTrue(announcements.isEmpty, "Programmatic setShortcut(_:) must not announce")
        XCTAssertEqual(valueChangedPosts, [DevTypeShortcut.inlineSearchDefault.displayString])
        recorder.setShortcut(.inlineSearchDefault)
        XCTAssertEqual(valueChangedPosts.count, 1, "Unchanged shortcut must not post duplicate .valueChanged")
        valueChangedPosts.removeAll()

        func makeKeyEvent(
            type: NSEvent.EventType = .keyDown,
            keyCode: Int,
            characters: String,
            modifiers: NSEvent.ModifierFlags = []
        ) throws -> NSEvent {
            try XCTUnwrap(
                NSEvent.keyEvent(
                    with: type,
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

        // 1. Arm via accessibilityPerformPress -> announces recording prompt and posts .valueChanged once.
        XCTAssertTrue(recorder.accessibilityPerformPress())
        XCTAssertEqual(announcements, [loc.s("shortcut.recording")])
        XCTAssertEqual(valueChangedPosts, [loc.s("shortcut.recording")])
        announcements.removeAll()
        valueChangedPosts.removeAll()

        // 2. Capture chord -> announces saved shortcut and posts .valueChanged once (no duplicate).
        let chordEvent = try makeKeyEvent(
            keyCode: kVK_ANSI_K,
            characters: "k",
            modifiers: [.command, .option]
        )
        let expectedChord = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_K),
            carbonModifiers: UInt32(cmdKey | optionKey)
        )
        recorder.keyDown(with: chordEvent)
        XCTAssertEqual(recorder.shortcut, expectedChord)
        XCTAssertEqual(announcements, [loc.s("shortcut.saved", expectedChord.displayString)])
        XCTAssertEqual(valueChangedPosts, [expectedChord.displayString])
        announcements.removeAll()
        valueChangedPosts.removeAll()

        // 3. Arm via mouseDown and clear with Delete -> announces cleared and posts .valueChanged once.
        let mouseEvent = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            )
        )
        recorder.mouseDown(with: mouseEvent)
        XCTAssertEqual(announcements, [loc.s("shortcut.recording")])
        XCTAssertEqual(valueChangedPosts, [loc.s("shortcut.recording")])
        announcements.removeAll()
        valueChangedPosts.removeAll()

        let deleteEvent = try makeKeyEvent(keyCode: kVK_Delete, characters: "\u{7f}")
        recorder.keyDown(with: deleteEvent)
        XCTAssertNil(recorder.shortcut)
        XCTAssertEqual(announcements, [loc.s("shortcut.cleared")])
        XCTAssertEqual(valueChangedPosts, [loc.s("shortcut.none")])
        announcements.removeAll()
        valueChangedPosts.removeAll()

        // 4. Arm via Space keyDown and cancel with Escape -> announces cancelled and posts .valueChanged once.
        let spaceEvent = try makeKeyEvent(keyCode: kVK_Space, characters: " ")
        recorder.keyDown(with: spaceEvent)
        XCTAssertEqual(announcements, [loc.s("shortcut.recording")])
        XCTAssertEqual(valueChangedPosts, [loc.s("shortcut.recording")])
        announcements.removeAll()
        valueChangedPosts.removeAll()

        let escapeEvent = try makeKeyEvent(keyCode: kVK_Escape, characters: "\u{1B}")
        recorder.keyDown(with: escapeEvent)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(announcements, [loc.s("shortcut.cancelled")])
        XCTAssertEqual(valueChangedPosts, [loc.s("shortcut.none")])
        announcements.removeAll()
        valueChangedPosts.removeAll()

        // 5. Resigning first responder while armed must disarm without announcing.
        XCTAssertTrue(recorder.accessibilityPerformPress())
        announcements.removeAll()
        valueChangedPosts.removeAll()
        XCTAssertTrue(panel.makeFirstResponder(nil))
        XCTAssertFalse(recorder.isRecording)
        XCTAssertTrue(announcements.isEmpty, "resignFirstResponder() must not emit VoiceOver announcements")
        XCTAssertEqual(valueChangedPosts, [loc.s("shortcut.none")])
    }

    @MainActor
    func testShortcutRecorderAnnouncesModifierOnlyCapture() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared

        var announcements: [String] = []
        let previousObserver = DevTypeAccessibility.announcementObserverForTesting
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }
        defer { DevTypeAccessibility.announcementObserverForTesting = previousObserver }

        let panel = makeKeyPanel()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        panel.contentView = root
        defer { panel.close() }

        let recorder = ShortcutRecorderView(
            shortcut: nil,
            accessibilityLabel: "Voice Dictation",
            allowsModifierOnly: true
        )
        var valueChangedPosts: [String] = []
        recorder.valueChangedObserverForTesting = { valueChangedPosts.append($0) }
        recorder.frame = NSRect(x: 16, y: 24, width: 180, height: 28)
        root.addSubview(recorder)
        XCTAssertTrue(panel.makeFirstResponder(recorder))

        XCTAssertTrue(recorder.accessibilityPerformPress())
        XCTAssertEqual(announcements, [loc.s("shortcut.recording")])
        XCTAssertEqual(valueChangedPosts, [loc.s("shortcut.recording")])
        announcements.removeAll()
        valueChangedPosts.removeAll()

        let pressEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .flagsChanged,
                location: .zero,
                modifierFlags: [.option],
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: UInt16(kVK_RightOption)
            )
        )
        let releaseEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .flagsChanged,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: UInt16(kVK_RightOption)
            )
        )
        recorder.flagsChanged(with: pressEvent)
        recorder.flagsChanged(with: releaseEvent)

        let expectedModifier = DevTypeShortcut.modifierOnly(.rightOption)
        XCTAssertEqual(recorder.shortcut, expectedModifier)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(announcements, [loc.s("shortcut.saved", expectedModifier.displayString)])
        XCTAssertEqual(valueChangedPosts, [expectedModifier.displayString])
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

        // 8 since PR #318 added the Toggle Expansion and Toggle Mute recorders to Hotkeys; 12 since
        // PR #385 added Snippet from Selection / Snippet from Clipboard / Edit Last Expanded Snippet
        // and PR #411 added Cancel Active Task; 13 since PR #486 added Focus Activity HUD.
        XCTAssertEqual(recorders.count, 13, "Expected 13 ShortcutRecorderView instances across Preferences")
        let labels = recorders.compactMap { $0.accessibilityLabel() }.filter { !$0.isEmpty }
        XCTAssertEqual(labels.count, 13, "Every ShortcutRecorderView must expose a non-empty accessibilityLabel")
        XCTAssertEqual(Set(labels).count, 13, "All 13 ShortcutRecorderView instances must expose distinct labels")
    }

    @MainActor
    func testHotkeysResetAndClearButtonsHaveDistinctLocalizedLabels() {
        _ = NSApplication.shared
        let savedLanguage = LocalizationManager.shared.language
        defer { LocalizationManager.shared.language = savedLanguage }

        let resetShortcutKeys = [
            "prefs.hotkeys.inlineSearch",
            "prefs.hotkeys.speakSelection"
        ]
        let clearShortcutKeys = [
            "prefs.hotkeys.pauseResumeSpeech",
            "prefs.hotkeys.toggleExpansion",
            "prefs.hotkeys.toggleMuteFrontmostApp",
            "prefs.hotkeys.newSnippetFromSelection",
            "prefs.hotkeys.newSnippetFromClipboard",
            "prefs.hotkeys.editLastExpandedSnippet",
            "prefs.hotkeys.cancelActiveTask",
            "prefs.hotkeys.focusActivityHUD"
        ]

        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            let loc = LocalizationManager.shared
            let hotkeys = HotkeysPreferencesViewController()

            let buttons = descendants(of: hotkeys.view).compactMap { $0 as? CapsuleButton }
            let resetTitle = loc.s("prefs.hotkeys.reset")
            let clearTitle = loc.s("shortcut.clear")

            let resetButtons = buttons.filter { $0.title == resetTitle }
            let clearButtons = buttons.filter { $0.title == clearTitle }

            XCTAssertEqual(
                resetButtons.count,
                resetShortcutKeys.count,
                "\(language.rawValue): expected 2 Reset buttons in HotkeysPreferencesViewController"
            )
            XCTAssertEqual(
                clearButtons.count,
                clearShortcutKeys.count,
                "\(language.rawValue): expected 8 Clear buttons in HotkeysPreferencesViewController"
            )

            let expectedResetLabels = resetShortcutKeys.map { loc.s("ax.hotkeys.reset", loc.s($0)) }
            let expectedClearLabels = clearShortcutKeys.map { loc.s("ax.hotkeys.clear", loc.s($0)) }

            let resetLabels = resetButtons.compactMap { $0.accessibilityLabel() }.filter { !$0.isEmpty }
            let clearLabels = clearButtons.compactMap { $0.accessibilityLabel() }.filter { !$0.isEmpty }

            XCTAssertEqual(
                resetLabels,
                expectedResetLabels,
                "\(language.rawValue): Reset buttons must expose shortcut-specific accessibility labels"
            )
            XCTAssertEqual(
                clearLabels,
                expectedClearLabels,
                "\(language.rawValue): Clear buttons must expose shortcut-specific accessibility labels"
            )

            let allLabels = resetLabels + clearLabels
            XCTAssertEqual(
                Set(allLabels).count,
                10,
                "\(language.rawValue): all 10 Reset and Clear buttons must expose distinct accessibility labels"
            )
        }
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
            actionBadgeStyle: .micro,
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
    func testShortcutRecorderShowsFocusRingForClickFocusWithoutFullKeyboardAccess() {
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

    // MARK: - Shared Preferences accessibility primitives

    @MainActor
    func testAccessibleSliderRowSynchronizesValueLabelAndVoiceOverDescription() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en

        var observedValues: [Double] = []
        let row = AccessibleSliderRow(
            title: "Volume",
            range: 0.0...1.0,
            value: 0.5,
            onValueChanged: { observedValues.append($0) },
            formatValue: { "\(Int(($0 * 100).rounded()))%" }
        )

        XCTAssertEqual(row.slider.accessibilityLabel(), "Volume")
        XCTAssertEqual(row.valueLabel.stringValue, "50%")
        XCTAssertEqual(row.slider.accessibilityValueDescription(), "50%")

        row.setValue(0.8)
        XCTAssertEqual(row.valueLabel.stringValue, "80%")
        XCTAssertEqual(row.slider.accessibilityValueDescription(), "80%")

        // Simulate interactive slider drag action.
        row.slider.doubleValue = 0.25
        _ = row.slider.sendAction(row.slider.action, to: row.slider.target)
        XCTAssertEqual(row.valueLabel.stringValue, "25%")
        XCTAssertEqual(row.slider.accessibilityValueDescription(), "25%")
        XCTAssertEqual(observedValues.count, 1)
        XCTAssertEqual(try XCTUnwrap(observedValues.first), 0.25, accuracy: 0.001)

        // Verify Voice Preferences speech sliders expose formatted value descriptions on load and update.
        let savedRate = VoicePreferences.speechRate
        let savedPitch = VoicePreferences.speechPitch
        let savedVolume = VoicePreferences.speechVolume
        defer {
            VoicePreferences.speechRate = savedRate
            VoicePreferences.speechPitch = savedPitch
            VoicePreferences.speechVolume = savedVolume
        }

        let voice = VoicePreferencesViewController()
        _ = voice.view
        voice.reload()

        XCTAssertEqual(
            voice.voiceSpeechRateSlider.accessibilityValueDescription(),
            voice.voiceSpeechRateValueLabel.stringValue
        )
        XCTAssertEqual(
            voice.voiceSpeechPitchSlider.accessibilityValueDescription(),
            voice.voiceSpeechPitchValueLabel.stringValue
        )
        XCTAssertEqual(
            voice.voiceSpeechVolumeSlider.accessibilityValueDescription(),
            voice.voiceSpeechVolumeValueLabel.stringValue
        )

        voice.voiceSpeechPitchSlider.doubleValue = 1.25
        voice.voiceSpeechPitchSliderChanged(voice.voiceSpeechPitchSlider)
        XCTAssertEqual(voice.voiceSpeechPitchValueLabel.stringValue, "1.25x")
        XCTAssertEqual(voice.voiceSpeechPitchSlider.accessibilityValueDescription(), "1.25x")

        voice.voiceSpeechVolumeSlider.doubleValue = 0.4
        voice.voiceSpeechVolumeSliderChanged(voice.voiceSpeechVolumeSlider)
        XCTAssertEqual(voice.voiceSpeechVolumeValueLabel.stringValue, "40%")
        XCTAssertEqual(voice.voiceSpeechVolumeSlider.accessibilityValueDescription(), "40%")
    }

    @MainActor
    func testAccessibleChipRadioGroupManagesRadioSemanticsAndStyles() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en

        // Non-radio CapsuleButton must stay a push button for backward compatibility.
        let plainButton = CapsuleButton(title: "Save", style: .secondary, target: nil, action: nil)
        XCTAssertEqual(plainButton.accessibilityRole(), .button)

        var selectedHistory: [String] = []
        let group = AccessibleChipRadioGroup(
            items: [
                .init(id: "fn", title: "Fn"),
                .init(id: "rightOption", title: "Right Option"),
                .init(id: "rightCommand", title: "Right Command")
            ],
            accessibilityLabel: "Trigger Key",
            selectedID: "fn",
            onSelect: { selectedHistory.append($0) }
        )

        XCTAssertEqual(group.accessibilityRole(), .radioGroup)
        XCTAssertEqual(group.accessibilityLabel(), "Trigger Key")

        let fnButton = try XCTUnwrap(group.buttonsByID["fn"])
        let optButton = try XCTUnwrap(group.buttonsByID["rightOption"])
        XCTAssertEqual(fnButton.accessibilityRole(), .radioButton)
        XCTAssertEqual(optButton.accessibilityRole(), .radioButton)
        XCTAssertEqual(fnButton.style, .primary)
        XCTAssertEqual(optButton.style, .secondary)
        XCTAssertEqual(fnButton.accessibilityValue() as? Int, 1)
        XCTAssertEqual(optButton.accessibilityValue() as? Int, 0)

        // Clicking a chip updates style, radio accessibilityValue, and notifies onSelect.
        optButton.performClick(nil)
        XCTAssertEqual(group.selectedID, "rightOption")
        XCTAssertEqual(fnButton.style, .secondary)
        XCTAssertEqual(optButton.style, .primary)
        XCTAssertEqual(fnButton.accessibilityValue() as? Int, 0)
        XCTAssertEqual(optButton.accessibilityValue() as? Int, 1)
        XCTAssertEqual(selectedHistory, ["rightOption"])

        // Verify Voice Preferences quick-pick chips use AccessibleChipRadioGroup.
        let voice = VoicePreferencesViewController()
        _ = voice.view
        voice.reload()
        let quickPick = try XCTUnwrap(voice.voiceQuickPickGroup)
        XCTAssertEqual(quickPick.accessibilityRole(), .radioGroup)
        for button in quickPick.buttons {
            XCTAssertEqual(button.accessibilityRole(), .radioButton)
        }
        quickPick.select(VoiceModifierKey.rightCommand.rawValue)
        XCTAssertEqual(quickPick.buttonsByID[VoiceModifierKey.rightCommand.rawValue]?.accessibilityValue() as? Int, 1)
        XCTAssertEqual(quickPick.buttonsByID[VoiceModifierKey.fn.rawValue]?.accessibilityValue() as? Int, 0)
    }

    @MainActor
    func testAccessibleInventoryRowAtomicallyRefreshesRowLabelAndHelp() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en

        let row = AccessibleInventoryRow(
            name: "Whisper (Local)",
            source: "Local",
            statusText: "Checking...",
            statusColor: DevTypeTheme.statusGray,
            detail: "base.en"
        )

        XCTAssertTrue(row.isAccessibilityElement())
        XCTAssertEqual(row.accessibilityRole(), .row)
        XCTAssertEqual(row.accessibilityLabel(), "Whisper (Local), Local, Checking...")
        XCTAssertEqual(row.accessibilityHelp(), "base.en")
        XCTAssertFalse(row.nameLabel.isAccessibilityElement())
        XCTAssertFalse(row.sourceLabel.isAccessibilityElement())
        XCTAssertFalse(row.statusLabel.isAccessibilityElement())

        row.updateStatus(text: "Ready", color: DevTypeTheme.statusGreen, detail: "small.en")
        XCTAssertEqual(row.statusLabel.stringValue, "Ready")
        XCTAssertEqual(row.accessibilityLabel(), "Whisper (Local), Local, Ready")
        XCTAssertEqual(row.accessibilityHelp(), "small.en")

        // Verify Voice Preferences engine inventory rows update parent row accessibilityLabel live.
        let voice = VoicePreferencesViewController()
        _ = voice.view
        voice.reload()
        let whisperRow = try XCTUnwrap(voice.voiceEngineInventoryRows[.whisperLocal])
        whisperRow.updateStatus(text: "Ready", color: DevTypeTheme.statusGreen, detail: "medium")
        XCTAssertTrue(
            whisperRow.accessibilityLabel()?.contains("Ready") == true,
            "Engine inventory row must refresh its composite accessibilityLabel when status changes"
        )
        XCTAssertEqual(whisperRow.accessibilityHelp(), "medium")
    }

    @MainActor
    func testAccessibleDisclosureButtonCouplesTitleSymbolContainerAndExpandedState() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en

        let container = NSView()
        var toggledStates: [Bool] = []
        let disclosure = AccessibleDisclosureButton(
            collapsedTitle: "Show all",
            expandedTitle: "Hide all",
            targetContainer: container,
            isExpanded: false,
            onExpandedChanged: { toggledStates.append($0) }
        )

        XCTAssertFalse(disclosure.isExpanded)
        XCTAssertEqual(disclosure.title, "Show all")
        XCTAssertEqual(disclosure.symbol, "chevron.right")
        XCTAssertTrue(container.isHidden)
        XCTAssertFalse(disclosure.isAccessibilityExpanded())

        disclosure.performClick(nil)
        XCTAssertTrue(disclosure.isExpanded)
        XCTAssertEqual(disclosure.title, "Hide all")
        XCTAssertEqual(disclosure.symbol, "chevron.down")
        XCTAssertFalse(container.isHidden)
        XCTAssertTrue(disclosure.isAccessibilityExpanded())
        XCTAssertEqual(toggledStates, [true])

        // Verify AI Preferences Output Modes disclosure exposes live isAccessibilityExpanded().
        let ai = AIPreferencesViewController(featureAvailable: true, showExperimentalLappi: false)
        _ = ai.view
        ai.reload()
        let aiDisclosure = try XCTUnwrap(ai.outputModesDisclosureButton)
        XCTAssertFalse(aiDisclosure.isAccessibilityExpanded())
        aiDisclosure.performClick(nil)
        XCTAssertTrue(ai.isOutputModesExpanded)
        XCTAssertTrue(aiDisclosure.isAccessibilityExpanded())
        aiDisclosure.performClick(nil)
        XCTAssertFalse(ai.isOutputModesExpanded)
        XCTAssertFalse(aiDisclosure.isAccessibilityExpanded())
    }

    @MainActor
    func testPreferencesStatusAnnouncerDeduplicatesAndRoutesAsyncOutcomesWithoutAnnouncingInitialLoad() {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared

        // 1. Deduplication, reset(), and delegation to DevTypeAccessibility.announce.
        var directAnnouncements: [(String, NSAccessibilityPriorityLevel)] = []
        let announcer = PreferencesStatusAnnouncer { message, priority in
            directAnnouncements.append((message, priority))
        }
        announcer.announce("  ")
        XCTAssertTrue(directAnnouncements.isEmpty)

        announcer.announce("Scan complete", priority: .medium)
        announcer.announce("Scan complete", priority: .medium)
        XCTAssertEqual(directAnnouncements.count, 1)

        announcer.announce("Scan complete", priority: .medium, deduplicate: false)
        XCTAssertEqual(directAnnouncements.count, 2)

        announcer.reset()
        announcer.announce("Scan complete", priority: .high)
        XCTAssertEqual(directAnnouncements.count, 3)
        XCTAssertEqual(directAnnouncements.last?.1, .high)

        var centralAnnouncements: [(String, NSAccessibilityPriorityLevel)] = []
        let previousObserver = DevTypeAccessibility.announcementObserverForTesting
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            centralAnnouncements.append((message, priority))
        }
        defer { DevTypeAccessibility.announcementObserverForTesting = previousObserver }

        let defaultAnnouncer = PreferencesStatusAnnouncer()
        defaultAnnouncer.announce("Delegated", priority: .high)
        XCTAssertEqual(centralAnnouncements.count, 1)
        XCTAssertEqual(centralAnnouncements.first?.0, "Delegated")
        XCTAssertEqual(centralAnnouncements.first?.1, .high)

        // 2. AI Preferences: silent on initial load, announces Local LLM scan outcomes.
        var aiAnnouncements: [(String, NSAccessibilityPriorityLevel)] = []
        let ai = AIPreferencesViewController(featureAvailable: true, showExperimentalLappi: false)
        ai.statusAnnouncer = PreferencesStatusAnnouncer { aiAnnouncements.append(($0, $1)) }
        _ = ai.view
        ai.reload()
        XCTAssertTrue(aiAnnouncements.isEmpty, "Initial AI pane load must not emit announcements")

        ai.applyLocalModelScanResult([])
        XCTAssertEqual(aiAnnouncements.last?.0, loc.s("prefs.voice.cleanupModels.none"))
        XCTAssertEqual(aiAnnouncements.last?.1, .medium)

        ai.applyLocalModelScanResult(["llama3.2", "mistral"])
        XCTAssertEqual(aiAnnouncements.last?.0, loc.s("prefs.voice.cleanupModels.found", 2))
        XCTAssertEqual(aiAnnouncements.last?.1, .medium)

        // 3. Voice Preferences: silent on initial load, announces Local LLM scan outcomes.
        var voiceAnnouncements: [(String, NSAccessibilityPriorityLevel)] = []
        let voice = VoicePreferencesViewController()
        voice.statusAnnouncer = PreferencesStatusAnnouncer { voiceAnnouncements.append(($0, $1)) }
        _ = voice.view
        voice.reload()
        XCTAssertTrue(voiceAnnouncements.isEmpty, "Initial Voice pane load must not emit announcements")

        voice.applyLocalModelScanResult(["llama3.2"])
        XCTAssertEqual(voiceAnnouncements.last?.0, loc.s("prefs.voice.cleanupModels.found", 1))
        XCTAssertEqual(voiceAnnouncements.last?.1, .medium)

        // 4. Advanced Preferences: silent on initial load, announces maintenance outcomes with appropriate priorities.
        var advancedAnnouncements: [(String, NSAccessibilityPriorityLevel)] = []
        let center = AsyncOperationCenter()
        let advanced = AdvancedPreferencesViewController(operationCenter: center)
        advanced.statusAnnouncer = PreferencesStatusAnnouncer { advancedAnnouncements.append(($0, $1)) }
        _ = advanced.view
        advanced.reload()
        XCTAssertTrue(advancedAnnouncements.isEmpty, "Initial Advanced pane load must not emit announcements")

        advanced.applyOrphanCleanupResult(.completed(ImageAttachmentStore.OrphanCollectionReport()))
        XCTAssertEqual(advancedAnnouncements.last?.0, loc.s("prefs.advanced.orphans.none"))
        XCTAssertEqual(advancedAnnouncements.last?.1, .medium)

        advanced.applyOrphanCleanupResult(.refusedUnhealthy)
        XCTAssertEqual(advancedAnnouncements.last?.0, loc.s("prefs.advanced.orphans.blocked"))
        XCTAssertEqual(advancedAnnouncements.last?.1, .high)

        let repairSuccessExpectation = expectation(description: "Secret repair success announcement")
        advanced.performSecretStorageRepair(
            runner: { SecretMigrationSummary(migrated: 2, needsUser: 0, failed: 0) },
            onFinished: { _ in repairSuccessExpectation.fulfill() }
        )
        wait(for: [repairSuccessExpectation], timeout: 2.0)
        XCTAssertEqual(advancedAnnouncements.last?.0, loc.s("prefs.advanced.secretRepair.result", "2"))
        XCTAssertEqual(advancedAnnouncements.last?.1, .medium)

        let repairPartialExpectation = expectation(description: "Secret repair partial announcement")
        advanced.performSecretStorageRepair(
            runner: { SecretMigrationSummary(migrated: 0, needsUser: 1, failed: 1) },
            onFinished: { _ in repairPartialExpectation.fulfill() }
        )
        wait(for: [repairPartialExpectation], timeout: 2.0)
        XCTAssertEqual(advancedAnnouncements.last?.0, loc.s("prefs.advanced.secretRepair.partial", "2"))
        XCTAssertEqual(advancedAnnouncements.last?.1, .high)
    }

    func testPreferencesControllersUseSharedAccessibilityPrimitives() throws {
        let prefsRoot = SourceTree.root.appendingPathComponent("Sources/DevTypeAppCore/Preferences", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(at: prefsRoot, includingPropertiesForKeys: nil) else {
            XCTFail("Failed to enumerate Sources/DevTypeAppCore/Preferences")
            return
        }
        var preferenceFiles: [URL] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            preferenceFiles.append(url)
        }
        XCTAssertFalse(preferenceFiles.isEmpty)

        for url in preferenceFiles where url.lastPathComponent != "PreferencesAccessibilityPrimitives.swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            let name = url.lastPathComponent
            XCTAssertFalse(
                source.contains(".minValue =") || source.contains(".maxValue ="),
                "\(name) must configure sliders through AccessibleSliderRow instead of raw NSSlider bounds"
            )
            XCTAssertFalse(
                source.contains("\"chevron.right\"") || source.contains("\"chevron.down\""),
                "\(name) must use AccessibleDisclosureButton instead of manual disclosure chevrons"
            )
        }

        let speechOutput = try SourceTree.text("Sources/DevTypeAppCore/Preferences/Voice/VoicePreferences+SpeechOutput.swift")
        XCTAssertTrue(speechOutput.contains("AccessibleSliderRow("))

        let vocabulary = try SourceTree.text("Sources/DevTypeAppCore/Preferences/Voice/VoicePreferences+Vocabulary.swift")
        XCTAssertTrue(vocabulary.contains("AccessibleChipRadioGroup("))

        let engines = try SourceTree.text("Sources/DevTypeAppCore/Preferences/Voice/VoicePreferences+Engines.swift")
        XCTAssertTrue(engines.contains("AccessibleInventoryRow("))

        let ai = try SourceTree.text("Sources/DevTypeAppCore/Preferences/AIPreferencesViewController.swift")
        XCTAssertTrue(ai.contains("AccessibleDisclosureButton("))
        XCTAssertTrue(ai.contains("statusAnnouncer.announce("))

        let localLLM = try SourceTree.text("Sources/DevTypeAppCore/Preferences/Voice/VoicePreferences+LocalLLM.swift")
        XCTAssertTrue(localLLM.contains("statusAnnouncer.announce("))

        let advanced = try SourceTree.text("Sources/DevTypeAppCore/Preferences/AdvancedPreferencesViewController.swift")
        XCTAssertTrue(advanced.contains("statusAnnouncer.announce("))

        let primitives = try SourceTree.text("Sources/DevTypeAppCore/Preferences/PreferencesAccessibilityPrimitives.swift")
        XCTAssertTrue(primitives.contains("DevTypeAccessibility.announce("))
        XCTAssertFalse(
            primitives.contains("isVoiceCaptureActive") || primitives.contains("isSpeechPlaybackActive"),
            "PreferencesStatusAnnouncer must delegate suppression to DevTypeAccessibility.announce without duplicating it"
        )
    }
}
