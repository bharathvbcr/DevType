import AppKit
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

final class OrderedSegmentPipelineTests: XCTestCase {

    // MARK: - 1 & 2. MacroDocument key anchors & MacroRenderer ordered segments

    func testMacroDocumentSegmentsPreserveInlineAndAdjacentKeys() {
        let doc = MacroParser.renderDocument("Jane%key:tab%Doe%key:tab%%key:enter%")
        XCTAssertEqual(doc.text, "JaneDoe")
        XCTAssertEqual(doc.orderedKeyNames(), ["tab", "tab", "enter"])
        XCTAssertEqual(
            doc.segments(),
            [
                .text("Jane"),
                .key("tab"),
                .text("Doe"),
                .key("tab"),
                .key("enter")
            ]
        )
    }

    func testMacroDocumentCaseTransformPreservesKeyAnchors() {
        let result = MacroRenderer.expand("%case:upper%jane%key:tab%doe%caseend%")
        XCTAssertEqual(result.text, "JANEDOE")
        XCTAssertTrue(result.hasKeySegments)
        XCTAssertEqual(result.trailingKeys, ["tab"])
        XCTAssertEqual(
            result.segments,
            [
                .text("JANE"),
                .key("tab"),
                .text("DOE")
            ]
        )
    }

    func testMacroDocumentPropagatingCasePreservesKeyAnchors() {
        let doc = MacroParser.renderDocument("hello%key:tab%world")
        let upper = doc.propagatingCase(from: "SIG")
        XCTAssertEqual(upper.segments(), [.text("HELLO"), .key("tab"), .text("WORLD")])

        let cap = doc.propagatingCase(from: "Sig")
        XCTAssertEqual(cap.segments(), [.text("Hello"), .key("tab"), .text("world")])
    }

    func testMacroDocumentSliceAndReplacePreserveKeyAnchorsWithoutDuplication() {
        let doc = MacroParser.renderDocument("ab%key:tab%cd%key:enter%ef")
        // Boundary key at offset 2 should only belong to one side when slicing adjacent pieces,
        // and slice(in:) includes anchors within [location, upperBound].
        let left = doc.slice(in: NSRange(location: 0, length: 2))
        let right = doc.slice(in: NSRange(location: 2, length: 4))
        XCTAssertEqual(left.text, "ab")
        XCTAssertEqual(right.text, "cdef")
        XCTAssertEqual(right.orderedKeyNames(), ["tab", "enter"])

        var replaced = doc
        replaced.replace(NSRange(location: 0, length: 2), with: "wxyz")
        XCTAssertEqual(replaced.text, "wxyzcdef")
        XCTAssertEqual(
            replaced.segments(),
            [.text("wxyz"), .key("tab"), .text("cd"), .key("enter"), .text("ef")]
        )
    }

    func testMacroDocumentKeyOnlyAndLeadingKeySegments() {
        let keyOnly = MacroRenderer.expand("%key:tab%%key:shift-tab%")
        XCTAssertEqual(keyOnly.text, "")
        XCTAssertTrue(keyOnly.hasKeySegments)
        XCTAssertEqual(keyOnly.segments, [.key("tab"), .key("shift-tab")])

        let leading = MacroRenderer.expand("%key:home%prefix")
        XCTAssertEqual(leading.segments, [.key("home"), .text("prefix")])
    }

    func testMacroRendererKeyFreeSnippetProducesSingleTextSegment() {
        let plain = MacroRenderer.expand("Hello, world!")
        XCTAssertFalse(plain.hasKeySegments)
        XCTAssertEqual(plain.segments, [.text("Hello, world!")])
    }

    // MARK: - 3 & 4. HIDKeyPoster expanded key set, chords & guaranteed modifier cleanup

    func testHIDKeyPosterParsesExpandedKeySetAndChords() {
        let supportedNames = [
            "enter", "return", "tab", "escape", "esc", "space",
            "up", "down", "left", "right",
            "backspace", "delete", "forward-delete",
            "home", "end", "pageup", "pagedown",
            "shift-tab", "cmd-a", "command+v", "ctrl-shift-left", "opt-backspace"
        ]
        for name in supportedNames {
            XCTAssertTrue(HIDKeyPoster.isSupportedKeyName(name), "Expected supported key: \(name)")
            XCTAssertNotNil(HIDKeyPoster.parseKeySpec(name), "Expected parsed chord for: \(name)")
        }

        let shiftTab = HIDKeyPoster.parseKeySpec("shift-tab")
        XCTAssertEqual(shiftTab?.keyCode, CGKeyCode(kVK_Tab))
        XCTAssertEqual(shiftTab?.modifiers, [.maskShift])

        let cmdA = HIDKeyPoster.parseKeySpec("cmd-a")
        XCTAssertEqual(cmdA?.keyCode, CGKeyCode(kVK_ANSI_A))
        XCTAssertEqual(cmdA?.modifiers, [.maskCommand])

        let forwardDelete = HIDKeyPoster.parseKeySpec("forward-delete")
        XCTAssertEqual(forwardDelete?.keyCode, CGKeyCode(kVK_ForwardDelete))
        XCTAssertEqual(forwardDelete?.modifiers, [])

        for unsupported in ["", "   ", "f24custom", "cmd-", "shift", "cmd-f24custom"] {
            XCTAssertFalse(HIDKeyPoster.isSupportedKeyName(unsupported), "Expected unsupported: \(unsupported)")
            XCTAssertNil(HIDKeyPoster.parseKeySpec(unsupported))
        }
    }

    func testHIDKeyPosterFocusMovingKeyClassification() {
        for focusKey in ["tab", "shift-tab", "enter", "return", "escape", "esc"] {
            XCTAssertTrue(HIDKeyPoster.isFocusMovingKey(focusKey), "Expected focus-moving: \(focusKey)")
        }
        for nonFocusKey in ["space", "up", "down", "left", "right", "backspace", "home", "end"] {
            XCTAssertFalse(HIDKeyPoster.isFocusMovingKey(nonFocusKey), "Expected non-focus-moving: \(nonFocusKey)")
        }
    }

    func testHIDKeyPosterModifierChordPostsCleanLifecycleAndTagsEveryEvent() {
        var events: [CGEvent] = []
        let poster = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { true },
                post: { events.append($0) },
                pause: {}
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )

        XCTAssertTrue(poster.postKeySpec("shift-tab"))
        XCTAssertEqual(events.count, 4, "Expected Shift-down, Tab-down, Tab-up, Shift-up")

        let keyCodes = events.map { Int($0.getIntegerValueField(.keyboardEventKeycode)) }
        XCTAssertEqual(keyCodes, [kVK_Shift, kVK_Tab, kVK_Tab, kVK_Shift])
        XCTAssertTrue(events[0].flags.contains(.maskShift))
        XCTAssertEqual(events[1].type, .keyDown)
        XCTAssertTrue(events[1].flags.contains(.maskShift))
        XCTAssertEqual(events[2].type, .keyUp)
        XCTAssertFalse(events[3].flags.contains(.maskShift))

        for event in events {
            XCTAssertEqual(
                event.getIntegerValueField(.eventSourceUserData),
                SyntheticEventMarker.magicUserData,
                "Every synthetic CGEvent must carry SyntheticEventMarker.magicUserData"
            )
        }
    }

    func testHIDKeyPosterModifierChordReleasesModifiersWhenCancelledMidFlight() {
        var events: [CGEvent] = []
        var checks = 0
        let poster = HIDKeyPoster(
            commandEventIO: .init(
                canPost: {
                    checks += 1
                    // Allow initial check and modifier-down, then revoke before key-down.
                    return checks <= 2
                },
                post: { events.append($0) },
                pause: {}
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )

        XCTAssertFalse(poster.postKeySpec("shift-tab"))
        // Modifier down was posted, so modifier up MUST be posted for cleanup even after refusal.
        let keyCodes = events.map { Int($0.getIntegerValueField(.keyboardEventKeycode)) }
        XCTAssertEqual(keyCodes, [kVK_Shift, kVK_Shift])
        XCTAssertTrue(events[0].flags.contains(.maskShift))
        XCTAssertFalse(events[1].flags.contains(.maskShift))
    }

    // MARK: - 8. InjectionPlanner refusal without Post Events

    func testInjectionPlannerRefusesKeySegmentsWithoutPostEvents() {
        let axOnlySnapshot = PermissionSnapshot(
            canListenTap: true,
            canUseAX: true,
            canPostEvents: false
        )
        let capabilities = TargetCapabilities(
            axReadable: true,
            axSelectedTextWritable: true,
            axSelectionReadable: true
        )

        let keyPlan = InjectionPlanner.plan(
            snapshot: axOnlySnapshot,
            target: capabilities,
            strategy: .direct,
            requiresErase: false,
            hasKeySegments: true
        )
        XCTAssertEqual(keyPlan.delivery, .refuse)

        let plainPlan = InjectionPlanner.plan(
            snapshot: axOnlySnapshot,
            target: capabilities,
            strategy: .direct,
            requiresErase: false,
            hasKeySegments: false
        )
        XCTAssertEqual(plainPlan.delivery, .axSelectedText)

        let keyOnlyEmpty = InjectionPlanner.emptyExpansionDecision(
            hasTrailingKeys: false,
            hasKeySegments: true
        )
        XCTAssertEqual(keyOnlyEmpty, .proceed)
    }

    // MARK: - 9. ExpansionUndoPolicy disables undo when any key segment is present

    func testExpansionUndoPolicyRefusesUndoForKeySegmentsAndPreservesKeyFreeUndo() {
        XCTAssertFalse(
            ExpansionUndoPolicy.undoPointAllowed(
                replacesSelection: false,
                hasKeySegments: true
            )
        )
        XCTAssertFalse(
            ExpansionUndoPolicy.undoPointAllowed(
                replacesSelection: false,
                segments: [.text("Jane"), .key("tab"), .text("Doe")]
            )
        )
        XCTAssertTrue(
            ExpansionUndoPolicy.undoPointAllowed(
                replacesSelection: false,
                segments: [.text("Jane Doe")]
            )
        )
        XCTAssertTrue(
            ExpansionUndoPolicy.undoPointAllowed(
                replacesSelection: false,
                hasKeySegments: false
            )
        )
    }

    // MARK: - 5, 6, 7. Sequential multi-segment execution via InjectionHarness

    func testMultiSegmentClipboardFormFillDeliversAcrossTwoFieldsAndRestoresClipboardOnce() throws {
        let harness = try InjectionHarness()
        let userClipboard = "original-user-clipboard"
        harness.seedUserClipboard(userClipboard)
        harness.seed(";form")

        let field2Key = harness.page.key(harness.elsewhere)
        harness.page.values[field2Key] = ""
        harness.page.selections[field2Key] = NSRange(location: 0, length: 0)

        var tabCount = 0
        harness.onPostedKey = { h, code in
            if code == kVK_Tab {
                tabCount += 1
                h.page.focused = h.elsewhere
            }
        }

        let snippet = SnippetModel(
            title: "Form",
            triggerKeyword: ";form",
            replacementText: "Jane%key:tab%Doe"
        )
        var outcome: PermissionCoordinator.InjectOutcome?
        var finished = false
        harness.pipeline.inject(
            snippet: snippet,
            triggerLength: 5,
            swallowed: .notSwallowed,
            erasePlan: ErasePlan(text: ";form"),
            preResolvedText: "JaneDoe",
            preResolvedSegments: [.text("Jane"), .key("tab"), .text("Doe")],
            trailingKeys: ["tab"],
            targetFocus: .resolved(harness.field),
            completion: {
                outcome = $0
                finished = true
            }
        )

        harness.pump(in: self, timeout: 10, "multi-segment clipboard expansion") { finished }

        XCTAssertEqual(outcome, .succeeded)
        XCTAssertEqual(tabCount, 1)
        XCTAssertEqual(harness.page.value(of: harness.field), "Jane")
        XCTAssertEqual(harness.page.value(of: harness.elsewhere), "Doe")
        XCTAssertEqual(harness.backspaces, 5, "Trigger must be erased exactly once")

        // Wait for clipboard restore after the final segment completes.
        harness.pump(in: self, timeout: 5, "clipboard restoration") {
            harness.board.string(forType: .string) == userClipboard
        }
        XCTAssertEqual(harness.board.string(forType: .string), userClipboard)
    }

    func testMultiSegmentUnicodeFormFillDeliversAcrossTwoFields() throws {
        let harness = try InjectionHarness()
        harness.landUnicodeKeys = true
        harness.seed(";uform")

        let field2Key = harness.page.key(harness.elsewhere)
        harness.page.values[field2Key] = ""
        harness.page.selections[field2Key] = NSRange(location: 0, length: 0)

        harness.onPostedKey = { h, code in
            if code == kVK_Tab {
                h.page.focused = h.elsewhere
            }
        }

        let snippet = SnippetModel(
            title: "Unicode Form",
            triggerKeyword: ";uform",
            replacementText: "Jane%key:tab%Doe"
        )
        let unicodePlan = InjectionPlan(
            erase: .hid,
            delivery: .unicode,
            cursor: .hid,
            clipboardRestore: false,
            fallbackOrder: [.unicode, .clipboard],
            reason: "test unicode multi-segment"
        )
        var outcome: PermissionCoordinator.InjectOutcome?
        var finished = false
        harness.pipeline.inject(
            snippet: snippet,
            triggerLength: 6,
            swallowed: .notSwallowed,
            plan: unicodePlan,
            erasePlan: ErasePlan(text: ";uform"),
            preResolvedText: "JaneDoe",
            preResolvedSegments: [.text("Jane"), .key("tab"), .text("Doe")],
            trailingKeys: ["tab"],
            targetFocus: .resolved(harness.field),
            completion: {
                outcome = $0
                finished = true
            }
        )

        harness.pump(in: self, timeout: 10, "multi-segment unicode expansion") { finished }

        XCTAssertEqual(outcome, .postedUnverified)
        XCTAssertEqual(harness.page.value(of: harness.field), "Jane")
        XCTAssertEqual(harness.page.value(of: harness.elsewhere), "Doe")
    }

    func testMultiSegmentSecureClipboardPasteDeliversAcrossTwoFields() throws {
        let harness = try InjectionHarness()
        let userClipboard = "secure-original-clipboard"
        harness.seedUserClipboard(userClipboard)
        harness.seed("")

        let field2Key = harness.page.key(harness.elsewhere)
        harness.page.values[field2Key] = ""
        harness.page.selections[field2Key] = NSRange(location: 0, length: 0)

        harness.onPostedKey = { h, code in
            if code == kVK_Tab {
                h.page.focused = h.elsewhere
            }
        }

        var outcome: PermissionCoordinator.InjectOutcome?
        var finished = false
        harness.pipeline.injectSecureClipboardPasteOnMain(
            snippet: SnippetModel(title: "Secure Form", triggerKeyword: "", replacementText: "Jane%key:tab%Doe"),
            clipboardOverride: nil,
            swallowed: .notSwallowed,
            preResolvedText: "JaneDoe",
            preResolvedSegments: [.text("Jane"), .key("tab"), .text("Doe")],
            trailingKeys: ["tab"],
            snippetLookup: nil,
            focus: .resolved(harness.field),
            replacesSelection: false,
            shouldContinue: { true },
            operationIsCurrent: { true },
            completion: {
                outcome = $0
                finished = true
            }
        )

        harness.pump(in: self, timeout: 10, "secure multi-segment expansion") { finished }

        XCTAssertEqual(outcome, .succeeded)
        XCTAssertEqual(harness.page.value(of: harness.field), "Jane")
        XCTAssertEqual(harness.page.value(of: harness.elsewhere), "Doe")

        harness.pump(in: self, timeout: 5, "secure clipboard restoration") {
            harness.board.string(forType: .string) == userClipboard
        }
        XCTAssertEqual(harness.board.string(forType: .string), userClipboard)
    }

    func testMultiSegmentAbortsImmediatelyOnAppSwitch() throws {
        let harness = try InjectionHarness()
        harness.seed(";switch")

        let field2Key = harness.page.key(harness.elsewhere)
        harness.page.values[field2Key] = ""
        harness.page.selections[field2Key] = NSRange(location: 0, length: 0)

        harness.onPostedKey = { h, code in
            if code == kVK_Tab {
                // Simulate user switching to another application right as Tab fires.
                h.frontmostPID = InjectionHarness.hostPID + 42
                h.page.focused = h.elsewhere
            }
        }

        let snippet = SnippetModel(
            title: "Switch Guard",
            triggerKeyword: ";switch",
            replacementText: "Jane%key:tab%Doe"
        )
        var outcome: PermissionCoordinator.InjectOutcome?
        var finished = false
        harness.pipeline.inject(
            snippet: snippet,
            triggerLength: 7,
            swallowed: .notSwallowed,
            erasePlan: ErasePlan(text: ";switch"),
            preResolvedText: "JaneDoe",
            preResolvedSegments: [.text("Jane"), .key("tab"), .text("Doe")],
            trailingKeys: ["tab"],
            targetFocus: .resolved(harness.field),
            completion: {
                outcome = $0
                finished = true
            }
        )

        harness.pump(in: self, timeout: 10, "app-switch abort") { finished }

        XCTAssertEqual(outcome, .failedSilent)
        XCTAssertEqual(harness.page.value(of: harness.field), "Jane")
        XCTAssertEqual(harness.page.value(of: harness.elsewhere), "", "Second segment must not be delivered after app switch")
    }

    // MARK: - 10. TEImporter unsupported %key: diagnostic

    func testTEImporterEmitsDiagnosticOnlyForUnsupportedKeyMacros() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TEImporterKeyMacroTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let plist: [String: Any] = [
            "name": "Key Macro Group",
            "snippetsTE2": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";supported",
                    "plainText": "Jane%key:tab%Doe%key:shift-tab%%key:enter%",
                    "label": "Supported Keys",
                    "snippetType": 0,
                    "abbreviationMode": 0,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";unknown",
                    "plainText": "Hello%key:f24custom%World",
                    "label": "Unknown Key",
                    "snippetType": 0,
                    "abbreviationMode": 0,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ]
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: dir.appendingPathComponent("group_keys.xml"))

        let result = try TEImporter.importFolder(dir)

        let supportedDiags = result.diagnostics.filter { $0.trigger == ";supported" }
        XCTAssertTrue(supportedDiags.isEmpty, "Supported %key: macros should emit zero warnings")

        let unknownDiags = result.diagnostics.filter { $0.trigger == ";unknown" }
        XCTAssertTrue(unknownDiags.contains {
            $0.severity == .downgraded && $0.reason == .unsupportedKeyMacro
        })
    }

    // MARK: - 11. PaletteMacros exposes expanded inline keys

    func testPaletteMacrosExposesSupportedInlineKeyEntries() {
        let keyEntries = PaletteMacroTable.all.filter { $0.category == .keys }
        let ids = Set(keyEntries.map(\.id))
        let expectedIDs: Set<String> = [
            "key.enter", "key.tab", "key.shiftTab", "key.escape", "key.space",
            "key.up", "key.down", "key.left", "key.right",
            "key.backspace", "key.forwardDelete", "key.home", "key.end",
            "key.pageUp", "key.pageDown"
        ]
        XCTAssertTrue(expectedIDs.isSubset(of: ids))

        for entry in keyEntries {
            let tokens = MacroParser.parse(entry.token)
            XCTAssertEqual(tokens.count, 1, "Expected single key token for \(entry.id)")
            if case .key(let name) = tokens.first {
                XCTAssertTrue(HIDKeyPoster.isSupportedKeyName(name), "Palette key \(entry.id) must be supported")
            } else {
                XCTFail("Expected .key token for \(entry.id)")
            }
        }
    }
}
