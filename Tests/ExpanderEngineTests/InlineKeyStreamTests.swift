import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import ExpanderEngine

final class InlineKeyStreamTests: XCTestCase {

    // MARK: - MacroDocument / MacroParser / MacroRenderer inline key preservation

    func testInlineKeyAnchorsPreserveOrderAcrossTextAndMustacheTransforms() {
        let form = MacroRenderer.expand(content: "Jane%key:tab%Doe%key:tab%jane@example.com", clipboardText: "")
        XCTAssertNil(form.failure)
        XCTAssertEqual(form.text, "JaneDoejane@example.com")
        XCTAssertTrue(form.trailingKeys.isEmpty)
        XCTAssertEqual(
            form.inlineKeys,
            [
                InlineKeyAnchor(offset: 4, name: "tab"),
                InlineKeyAnchor(offset: 7, name: "tab")
            ]
        )

        let withTrailing = MacroRenderer.expand(content: "Jane%key:tab%Doe%key:enter%", clipboardText: "")
        XCTAssertEqual(withTrailing.text, "JaneDoe")
        XCTAssertTrue(withTrailing.trailingKeys.isEmpty)
        XCTAssertEqual(
            withTrailing.inlineKeys,
            [
                InlineKeyAnchor(offset: 4, name: "tab"),
                InlineKeyAnchor(offset: 7, name: "enter")
            ]
        )

        let withMustache = MacroRenderer.expand(
            content: "{{upper:ß}}%key:tab%{{calc:10+5}}%key:shift-tab%ok",
            clipboardText: ""
        )
        XCTAssertEqual(withMustache.text, "SS15ok")
        XCTAssertEqual(
            withMustache.inlineKeys,
            [
                InlineKeyAnchor(offset: 2, name: "tab"),
                InlineKeyAnchor(offset: 4, name: "shift-tab")
            ]
        )

        let insideCase = MacroRenderer.expand(
            content: "%case:upper%aß%key:tab%c%caseend%",
            clipboardText: ""
        )
        XCTAssertEqual(insideCase.text, "ASSC")
        XCTAssertEqual(insideCase.inlineKeys, [InlineKeyAnchor(offset: 3, name: "tab")])

        let propagated = MacroRenderer.expand(
            content: "aß%key:tab%c",
            clipboardText: "",
            caseShape: .allUpper
        )
        XCTAssertEqual(propagated.text, "ASSC")
        XCTAssertEqual(propagated.inlineKeys, [InlineKeyAnchor(offset: 3, name: "tab")])
    }

    func testTrailingOnlyKeysStayOnExistingTrailingKeysPath() {
        let trailing = MacroRenderer.expand(content: "Hello%key:enter%", clipboardText: "")
        XCTAssertEqual(trailing.text, "Hello")
        XCTAssertEqual(trailing.trailingKeys, ["enter"])
        XCTAssertTrue(trailing.inlineKeys.isEmpty)
        XCTAssertFalse(trailing.hasInlineKeys)

        let keyOnly = MacroRenderer.expand(content: "%key:tab%", clipboardText: "")
        XCTAssertTrue(keyOnly.text.isEmpty)
        XCTAssertEqual(keyOnly.trailingKeys, ["tab"])
        XCTAssertTrue(keyOnly.inlineKeys.isEmpty)
    }

    // MARK: - Key mapping and modifier chords

    func testKeyChordMapsNavigationDeleteAndModifierChords() {
        XCTAssertEqual(HIDKeyPoster.keyChord(forName: "up"), HIDKeyPoster.KeyChord(keyCode: CGKeyCode(kVK_UpArrow)))
        XCTAssertEqual(HIDKeyPoster.keyChord(forName: "down"), HIDKeyPoster.KeyChord(keyCode: CGKeyCode(kVK_DownArrow)))
        XCTAssertEqual(HIDKeyPoster.keyChord(forName: "left"), HIDKeyPoster.KeyChord(keyCode: CGKeyCode(kVK_LeftArrow)))
        XCTAssertEqual(HIDKeyPoster.keyChord(forName: "right"), HIDKeyPoster.KeyChord(keyCode: CGKeyCode(kVK_RightArrow)))
        XCTAssertEqual(HIDKeyPoster.keyChord(forName: "backspace"), HIDKeyPoster.KeyChord(keyCode: CGKeyCode(kVK_Delete)))
        XCTAssertEqual(HIDKeyPoster.keyChord(forName: "delete"), HIDKeyPoster.KeyChord(keyCode: CGKeyCode(kVK_ForwardDelete)))
        XCTAssertEqual(HIDKeyPoster.keyChord(forName: "home"), HIDKeyPoster.KeyChord(keyCode: CGKeyCode(kVK_Home)))
        XCTAssertEqual(HIDKeyPoster.keyChord(forName: "end"), HIDKeyPoster.KeyChord(keyCode: CGKeyCode(kVK_End)))
        XCTAssertEqual(HIDKeyPoster.keyChord(forName: "pageup"), HIDKeyPoster.KeyChord(keyCode: CGKeyCode(kVK_PageUp)))
        XCTAssertEqual(HIDKeyPoster.keyChord(forName: "pagedown"), HIDKeyPoster.KeyChord(keyCode: CGKeyCode(kVK_PageDown)))

        XCTAssertEqual(
            HIDKeyPoster.keyChord(forName: "Shift-Tab"),
            HIDKeyPoster.KeyChord(
                keyCode: CGKeyCode(kVK_Tab),
                modifiers: [CGKeyCode(kVK_Shift)],
                flags: .maskShift
            )
        )
        XCTAssertEqual(
            HIDKeyPoster.keyChord(forName: "cmd-shift-left"),
            HIDKeyPoster.KeyChord(
                keyCode: CGKeyCode(kVK_LeftArrow),
                modifiers: [CGKeyCode(kVK_Command), CGKeyCode(kVK_Shift)],
                flags: [.maskCommand, .maskShift]
            )
        )

        XCTAssertNil(HIDKeyPoster.keyChord(forName: ""))
        XCTAssertNil(HIDKeyPoster.keyChord(forName: "shift-"))
        XCTAssertNil(HIDKeyPoster.keyChord(forName: "boguskey"))
        XCTAssertNil(HIDKeyPoster.keyCode(forTrailingKeyName: "shift-tab"))
    }

    // MARK: - Stream compilation

    func testUnicodeInsertEventsCompilesInterleavedTextAndKeys() {
        let events = HIDKeyPoster.unicodeInsertEvents(
            for: "JaneDoe",
            inlineKeys: [InlineKeyAnchor(offset: 4, name: "tab")]
        )
        XCTAssertEqual(
            events,
            [
                .text("J"),
                .text("a"),
                .text("n"),
                .text("e"),
                .key(CGKeyCode(kVK_Tab), modifiers: [], flags: [], settleDelay: InjectTiming.inlineKeyFocusSettleDelay),
                .text("D"),
                .text("o"),
                .text("e")
            ]
        )

        // Disallowed control scalar or unknown key name refuses the whole stream.
        XCTAssertNil(
            HIDKeyPoster.unicodeInsertEvents(
                for: "Jane\u{0008}Doe",
                inlineKeys: [InlineKeyAnchor(offset: 4, name: "tab")]
            )
        )
        XCTAssertNil(
            HIDKeyPoster.unicodeInsertEvents(
                for: "JaneDoe",
                inlineKeys: [InlineKeyAnchor(offset: 4, name: "not-a-key")]
            )
        )
    }

    // MARK: - Async burst chunking, settle pauses, and cancellation

    func testAsyncStreamSchedulesSettlePausesAndStopsOnCancellation() {
        let events: [HIDKeyPoster.UnicodeInsertEvent] = [
            .text("a"),
            .key(CGKeyCode(kVK_Tab), settleDelay: InjectTiming.inlineKeyFocusSettleDelay),
            .text("b"),
            .key(CGKeyCode(kVK_Tab), settleDelay: InjectTiming.inlineKeyFocusSettleDelay),
            .text("c")
        ]

        var postedEvents: [HIDKeyPoster.UnicodeInsertEvent] = []
        var scheduled: [(delay: TimeInterval, action: () -> Void)] = []
        var completedCounts: [Int] = []
        var allowContinue = true

        HIDKeyPoster.deliverUnicodeInsertAsync(
            events: events,
            shouldContinue: { allowContinue },
            post: { event in
                postedEvents.append(event)
                return true
            },
            schedule: { delay, action in
                scheduled.append((delay, action))
            },
            completion: { count in
                completedCounts.append(count)
            }
        )

        XCTAssertEqual(postedEvents.count, 2)
        XCTAssertEqual(scheduled.count, 1)
        XCTAssertEqual(scheduled[0].delay, InjectTiming.inlineKeyFocusSettleDelay)
        XCTAssertTrue(completedCounts.isEmpty)

        // Resume after first settle pause.
        let firstResume = scheduled.removeFirst().action
        firstResume()
        XCTAssertEqual(postedEvents.count, 4)
        XCTAssertEqual(scheduled.count, 1)

        // Cancel before second settle pause completes.
        allowContinue = false
        let secondResume = scheduled.removeFirst().action
        secondResume()
        XCTAssertEqual(postedEvents.count, 4)
        XCTAssertEqual(completedCounts, [4])
    }

    func testAsyncStreamChunksAcrossMaxKeyPairsPerBurst() {
        let total = HIDKeyPoster.maxKeyPairsPerBurst + 5
        let events = Array(repeating: HIDKeyPoster.UnicodeInsertEvent.text("x"), count: total)
        var postedCount = 0
        var completedCounts: [Int] = []

        HIDKeyPoster.deliverUnicodeInsertAsync(
            events: events,
            shouldContinue: { true },
            post: { _ in
                postedCount += 1
                return true
            },
            schedule: { _, action in action() },
            completion: { count in
                completedCounts.append(count)
            }
        )

        XCTAssertEqual(postedCount, total)
        XCTAssertEqual(completedCounts, [total])
    }

    // MARK: - Modifier press/release and cleanup on cancellation

    private struct RecordedKeyEvent: Equatable {
        let keyCode: Int
        let isDown: Bool
    }

    func testShiftTabPostsModifierDownKeyAndModifierUpAndCleansUpOnCancel() {
        var recorded: [CGEvent] = []
        let poster = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { true },
                post: { recorded.append($0) },
                pause: {}
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )

        let shiftTab = HIDKeyPoster.UnicodeInsertEvent.key(
            CGKeyCode(kVK_Tab),
            modifiers: [CGKeyCode(kVK_Shift)],
            flags: .maskShift,
            settleDelay: 0
        )
        let posted = poster.postUnicodeInsert([shiftTab])
        XCTAssertEqual(posted, 1)
        XCTAssertEqual(
            recorded.map {
                RecordedKeyEvent(
                    keyCode: Int($0.getIntegerValueField(.keyboardEventKeycode)),
                    isDown: $0.type == .keyDown
                )
            },
            [
                RecordedKeyEvent(keyCode: kVK_Shift, isDown: true),
                RecordedKeyEvent(keyCode: kVK_Tab, isDown: true),
                RecordedKeyEvent(keyCode: kVK_Tab, isDown: false),
                RecordedKeyEvent(keyCode: kVK_Shift, isDown: false)
            ]
        )

        // Cancel right after Shift-down: Tab must not fire, and Shift-up must still post.
        var cancelledRecorded: [CGEvent] = []
        var checks = 0
        let cancelPoster = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { true },
                post: { cancelledRecorded.append($0) },
                pause: {}
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )
        let cancelledPosted = cancelPoster.postUnicodeInsert([shiftTab]) {
            checks += 1
            // Checks 1 & 2 authorize the event and Shift-down; check 3 cancels before Tab-down.
            return checks <= 2
        }
        XCTAssertEqual(cancelledPosted, 0)
        XCTAssertEqual(
            cancelledRecorded.map {
                RecordedKeyEvent(
                    keyCode: Int($0.getIntegerValueField(.keyboardEventKeycode)),
                    isDown: $0.type == .keyDown
                )
            },
            [
                RecordedKeyEvent(keyCode: kVK_Shift, isDown: true),
                RecordedKeyEvent(keyCode: kVK_Shift, isDown: false)
            ]
        )
    }

    // MARK: - InjectionPlanner & ExpansionUndoPolicy

    func testInjectionPlannerRefusesInlineKeysWithoutPostEvents() {
        let planner = InjectionPlanner()
        let axOnlySnap = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        if case .refuse(let reason) = planner.plan(
            snapshot: axOnlySnap,
            isTerminal: false,
            hasInlineKeys: true
        ) {
            XCTAssertTrue(reason.localizedCaseInsensitiveContains("Post Events"))
        } else {
            XCTFail("Expected refusal when Post Events is missing for inline-key snippets")
        }

        let fullSnap = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        XCTAssertEqual(
            planner.plan(snapshot: fullSnap, isTerminal: false, hasInlineKeys: true),
            .axPlusHID
        )
    }

    func testUndoPointDisallowedForInlineOrTrailingKeys() {
        XCTAssertFalse(
            ExpansionUndoPolicy.undoPointAllowed(
                trailingKeys: [],
                inlineKeys: [InlineKeyAnchor(offset: 4, name: "tab")],
                cursorOffset: nil,
                totalUTF16: 7
            )
        )
        XCTAssertFalse(
            ExpansionUndoPolicy.undoPointAllowed(
                trailingKeys: ["enter"],
                inlineKeys: [],
                cursorOffset: nil,
                totalUTF16: 7
            )
        )
        XCTAssertTrue(
            ExpansionUndoPolicy.undoPointAllowed(
                trailingKeys: [],
                inlineKeys: [],
                cursorOffset: nil,
                totalUTF16: 7
            )
        )
    }

    // MARK: - TEImporter diagnostics

    func testTEImporterEmitsDowngradedDiagnosticsForUnsupportedAndRichInlineKeys() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-te-inline-keys-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let plist: [String: Any] = [
            "name": "Inline Key Group",
            "expandAfterMode": 0,
            "snippetPlists": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";badkey",
                    "plainText": "Hello%key:hyper-f13%World",
                    "label": "Unknown Key",
                    "snippetType": 0,
                    "abbreviationMode": 0,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";richform",
                    "plainText": "Jane%key:tab%Doe",
                    "label": "Rich Form",
                    "snippetType": 1,
                    "abbreviationMode": 0,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";plainform",
                    "plainText": "Jane%key:tab%Doe",
                    "label": "Plain Form",
                    "snippetType": 0,
                    "abbreviationMode": 0,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ]
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: dir.appendingPathComponent("group_1.xml"))

        let result = try TEImporter.importFolder(dir)
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ";badkey"
                && $0.severity == .downgraded
                && $0.reason == .unsupportedKeyMacro
        })
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ";richform"
                && $0.severity == .downgraded
                && $0.reason == .richTextInlineKeysDowngraded
        })
        XCTAssertFalse(result.diagnostics.contains {
            $0.trigger == ";plainform"
                && ($0.reason == .unsupportedKeyMacro || $0.reason == .richTextInlineKeysDowngraded)
        })
    }
}
