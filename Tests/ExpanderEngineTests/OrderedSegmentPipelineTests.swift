import AppKit
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

final class OrderedSegmentPipelineTests: XCTestCase {

    // MARK: - 1 & 2. MacroDocument key anchors & MacroRenderer ordered segments

    private func document(_ pieces: [ExpansionSegment]) -> MacroDocument {
        var doc = MacroDocument()
        for piece in pieces {
            switch piece {
            case .text(let value, _): doc.append(value)
            case .key(let name): doc.key(name)
            }
        }
        return doc
    }

    func testRenderedSegmentsPreserveInlineAndAdjacentKeys() {
        let result = MacroRenderer.expand(content: "Jane%key:tab%Doe%key:tab%%key:enter%", clipboardText: "")
        XCTAssertEqual(result.text, "JaneDoe")
        XCTAssertEqual(result.trailingKeys, ["tab", "tab", "enter"])
        XCTAssertTrue(result.hasKeySegments)
        XCTAssertEqual(
            result.segments,
            [.text("Jane"), .key("tab"), .text("Doe"), .key("tab"), .key("enter")]
        )
    }

    func testMacroDocumentCaseTransformPreservesKeyAnchors() {
        let upper = document([.text("jane"), .key("tab"), .text("doe")])
            .transformed(.upper, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(upper.text, "JANEDOE")
        XCTAssertEqual(upper.segments(), [.text("JANE", literalRanges: [NSRange(location: 0, length: 4)]),
                                          .key("tab"),
                                          .text("DOE", literalRanges: [NSRange(location: 0, length: 3)])])
    }

    func testMacroDocumentPropagatingCasePreservesKeyAnchors() {
        let doc = document([.text("hello"), .key("tab"), .text("world")])
        let upper = doc.propagatingCase(.allUpper, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(upper.text, "HELLOWORLD")
        XCTAssertEqual(upper.orderedKeyNames(), ["tab"])
        XCTAssertEqual(upper.segments().filter(\.isKey), [.key("tab")])
        XCTAssertEqual(upper.segments().count, 3, "the key stays between the two halves")
    }

    func testMacroDocumentSliceAndReplacePreserveKeyAnchorsWithoutDuplication() {
        let doc = document([.text("ab"), .key("tab"), .text("cd"), .key("enter"), .text("ef")])
        let right = doc.slice(NSRange(location: 2, length: 4))
        XCTAssertEqual(right.text, "cdef")
        XCTAssertEqual(right.orderedKeyNames(), ["tab", "enter"])

        var replaced = doc
        replaced.replace(NSRange(location: 0, length: 2), with: MacroDocument("wxyz"))
        XCTAssertEqual(replaced.text, "wxyzcdef")
        XCTAssertEqual(
            replaced.segments(),
            [.text("wxyz"), .key("tab"), .text("cd"), .key("enter"), .text("ef")]
        )
    }

    func testRenderedKeyOnlyAndLeadingKeySegments() {
        let keyOnly = MacroRenderer.expand(content: "%key:tab%%key:shift-tab%", clipboardText: "")
        XCTAssertEqual(keyOnly.text, "")
        XCTAssertTrue(keyOnly.hasKeySegments)
        XCTAssertEqual(keyOnly.segments, [.key("tab"), .key("shift-tab")])

        let leading = MacroRenderer.expand(content: "%key:home%prefix", clipboardText: "")
        XCTAssertEqual(leading.segments, [.key("home"), .text("prefix")])
    }

    func testMacroRendererKeyFreeSnippetProducesSingleTextSegment() {
        let plain = MacroRenderer.expand(content: "Hello, world!", clipboardText: "")
        XCTAssertFalse(plain.hasKeySegments)
        XCTAssertEqual(plain.segments, [.text("Hello, world!")])
    }

    // MARK: - 3 & 4. HIDKeyPoster key set, Shift-Tab & guaranteed modifier cleanup

    func testHIDKeyPosterParsesTheUnmodifiedKeySetAndShiftTab() {
        let supportedNames = [
            "enter", "return", "tab", "escape", "esc", "space",
            "up", "down", "left", "right",
            "backspace", "delete", "forward-delete",
            "home", "end", "pageup", "pagedown",
            "shift-tab", "shift+tab"
        ]
        for name in supportedNames {
            XCTAssertTrue(HIDKeyPoster.isSupportedKeyName(name), "Expected supported key: \(name)")
            XCTAssertNotNil(HIDKeyPoster.parseKeySpec(name), "Expected parsed key for: \(name)")
        }

        let shiftTab = HIDKeyPoster.parseKeySpec("shift-tab")
        XCTAssertEqual(shiftTab?.keyCode, CGKeyCode(kVK_Tab))
        XCTAssertEqual(shiftTab?.modifiers, [.maskShift])

        let forwardDelete = HIDKeyPoster.parseKeySpec("forward-delete")
        XCTAssertEqual(forwardDelete?.keyCode, CGKeyCode(kVK_ForwardDelete))
        XCTAssertEqual(forwardDelete?.modifiers, [])

        for unsupported in ["", "   ", "f24custom", "cmd-", "shift", "cmd-f24custom"] {
            XCTAssertFalse(HIDKeyPoster.isSupportedKeyName(unsupported), "Expected unsupported: \(unsupported)")
            XCTAssertNil(HIDKeyPoster.parseKeySpec(unsupported))
        }
    }

    /// An imported snippet must not be able to quit, select-all-and-delete, or lock whatever the
    /// user is typing in: no Command/Control/Option/Fn chord parses, nor does a function key or a
    /// bare letter, and posting one sends nothing.
    func testHIDKeyPosterRejectsModifierChordsFunctionKeysAndLetters() {
        let refused = [
            "cmd-q", "cmd+q", "cmd-a", "command+v", "meta-w", "ctrl-shift-left", "control-c",
            "opt-backspace", "alt-left", "option+delete", "fn-left", "cmd-shift-tab", "ctrl-tab",
            "shift-a", "shift-enter", "f1", "f12", "f13", "f20", "a", "q", "1"
        ]
        var events: [CGEvent] = []
        let poster = HIDKeyPoster(
            commandEventIO: .init(canPost: { true }, post: { events.append($0) }, pause: {}),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )
        for name in refused {
            XCTAssertNil(HIDKeyPoster.parseKeySpec(name), "\(name) must not parse")
            XCTAssertFalse(HIDKeyPoster.isSupportedKeyName(name), "\(name) must be unsupported")
            XCTAssertFalse(poster.postKeySpec(name), "\(name) must not post")
        }
        XCTAssertTrue(events.isEmpty, "a refused key name posts no event at all")
    }

    func testHIDKeyPosterFocusMovingKeyClassification() {
        for focusKey in ["tab", "shift-tab", "enter", "return", "escape", "esc"] {
            XCTAssertTrue(HIDKeyPoster.isFocusMovingKey(focusKey), "Expected focus-moving: \(focusKey)")
        }
        for nonFocusKey in ["space", "up", "down", "left", "right", "backspace", "home", "end"] {
            XCTAssertFalse(HIDKeyPoster.isFocusMovingKey(nonFocusKey), "Expected non-focus-moving: \(nonFocusKey)")
        }
    }

    func testHIDKeyPosterShiftTabPostsCleanLifecycleAndTagsEveryEvent() {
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

    func testHIDKeyPosterShiftTabReleasesShiftWhenCancelledMidFlight() {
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
        let axOnlySnapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        let planner = InjectionPlanner()

        guard case .refuse = planner.plan(snapshot: axOnlySnapshot, isTerminal: false, hasKeySegments: true) else {
            return XCTFail("key segments without Post Events must be refused")
        }
        XCTAssertEqual(planner.plan(snapshot: axOnlySnapshot, isTerminal: false, hasKeySegments: false), .axOnly)

        XCTAssertEqual(
            InjectionPlanner.emptyExpansionDecision(text: "", cursorOffset: nil, hasKeySegments: true),
            .insert,
            "a key-only snippet still runs"
        )
        XCTAssertEqual(
            InjectionPlanner.emptyExpansionDecision(text: "", cursorOffset: nil, hasKeySegments: false),
            .refuse
        )
    }

    // MARK: - 9. ExpansionUndoPolicy disables undo when any key segment is present

    func testExpansionUndoPolicyRefusesUndoForKeySegmentsAndPreservesKeyFreeUndo() {
        XCTAssertFalse(
            ExpansionUndoPolicy.undoPointAllowed(trailingKeys: [], cursorOffset: nil, totalUTF16: 7, hasKeySegments: true)
        )
        XCTAssertFalse(
            ExpansionUndoPolicy.undoPointAllowed(
                segments: [.text("Jane"), .key("tab"), .text("Doe")], cursorOffset: nil, totalUTF16: 7
            )
        )
        XCTAssertTrue(
            ExpansionUndoPolicy.undoPointAllowed(segments: [.text("Jane Doe")], cursorOffset: nil, totalUTF16: 8)
        )
        XCTAssertTrue(
            ExpansionUndoPolicy.undoPointAllowed(trailingKeys: [], cursorOffset: nil, totalUTF16: 8, hasKeySegments: false)
        )
    }

    // MARK: - 5, 6, 7. Sequential multi-segment execution via InjectionHarness

    private func makeTempPolicyStore() throws -> (URL, AppInjectionPolicyStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OrderedSegmentPipelineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, AppInjectionPolicyStore(fileURL: dir.appendingPathComponent("injection-policies.json")))
    }

    /// Readies `elsewhere` as an empty second field that a posted Tab moves focus to.
    private func prepareSecondField(_ harness: InjectionHarness, role: String = "AXTextArea") {
        let field2Key = harness.page.key(harness.elsewhere)
        harness.page.values[field2Key] = ""
        harness.page.selections[field2Key] = NSRange(location: 0, length: 0)
        harness.page.roles[field2Key] = role
        harness.onPostedKey = { h, code in
            if code == kVK_Tab { h.page.focused = h.elsewhere }
        }
    }

    private func runFormFill(
        _ harness: InjectionHarness,
        trigger: String,
        segments: [ExpansionSegment] = [.text("Jane"), .key("tab"), .text("Doe")],
        isSecret: Bool = false
    ) -> PermissionCoordinator.InjectOutcome? {
        harness.seed(trigger)
        let snippet = SnippetModel(
            title: "Form",
            triggerKeyword: trigger,
            replacementText: "Jane%key:tab%Doe",
            isSecret: isSecret
        )
        let text = segments.compactMap { segment -> String? in
            if case .text(let value, _) = segment { return value }
            return nil
        }.joined()
        let keys = segments.compactMap { segment -> String? in
            if case .key(let name) = segment { return name }
            return nil
        }
        var outcome: PermissionCoordinator.InjectOutcome?
        var finished = false
        harness.pipeline.inject(
            snippet: snippet,
            triggerLength: (trigger as NSString).length,
            swallowed: .notSwallowed,
            erasePlan: ErasePlan(text: trigger),
            preResolvedText: text,
            preResolvedSegments: segments,
            trailingKeys: keys,
            targetFocus: .resolved(harness.field),
            completion: {
                outcome = $0
                finished = true
            }
        )
        harness.pump(in: self, timeout: 10, "multi-segment expansion \(trigger)") { finished }
        return outcome
    }

    func testMultiSegmentClipboardFormFillDeliversAcrossTwoFieldsAndRestoresClipboardOnce() throws {
        let harness = try InjectionHarness()
        let userClipboard = "original-user-clipboard"
        harness.seedUserClipboard(userClipboard)
        var tabCount = 0
        prepareSecondField(harness)
        harness.onPostedKey = { h, code in
            if code == kVK_Tab {
                tabCount += 1
                h.page.focused = h.elsewhere
            }
        }

        let outcome = runFormFill(harness, trigger: ";form")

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

    /// A Unicode post is never read back, but explicit multi-segment inline `%key:` macros are
    /// decoupled from the global `.disabled` `postPasteActions` default and proceed after the
    /// host-aware settle delay and a fresh continuation check.
    func testAnUnconfirmedUnicodeSegmentContinuesAfterSettleByDefault() throws {
        let (dir, store) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let harness = try InjectionHarness(policyStore: store)
        harness.landUnicodeKeys = true
        let bundleID = try XCTUnwrap(harness.frontmostBundleID)
        store.setPolicy(AppInjectionPolicy(backend: .unicode), for: bundleID)
        prepareSecondField(harness)

        let outcome = runFormFill(harness, trigger: ";uform")

        XCTAssertEqual(outcome, .postedUnverified, "an unconfirmed segment never reports a confirmed success")
        XCTAssertEqual(harness.page.value(of: harness.field), "Jane")
        XCTAssertEqual(harness.page.value(of: harness.elsewhere), "Doe")
        XCTAssertTrue(harness.log.contains(.key(kVK_Tab)), "inline Tab should follow an unconfirmed Unicode segment")
    }

    /// Opting the app into `.cursorAndTrailingKeys` lets the key follow an unconfirmed segment,
    /// after the host settle delay and a fresh continuation check.
    func testAnUnconfirmedUnicodeSegmentContinuesWhenTheAppAllowsKeysAfterUnverifiedPastes() throws {
        let (dir, store) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let harness = try InjectionHarness(policyStore: store)
        harness.landUnicodeKeys = true
        let bundleID = try XCTUnwrap(harness.frontmostBundleID)
        store.setPolicy(
            AppInjectionPolicy(backend: .unicode, postPasteActions: .cursorAndTrailingKeys),
            for: bundleID
        )
        prepareSecondField(harness)

        let outcome = runFormFill(harness, trigger: ";uform")

        XCTAssertEqual(outcome, .postedUnverified, "an unconfirmed segment never reports a confirmed success")
        XCTAssertEqual(harness.page.value(of: harness.field), "Jane")
        XCTAssertEqual(harness.page.value(of: harness.elsewhere), "Doe")
    }

    /// A Tab that lands on something that is not an editable text field ends the run: the next
    /// segment is not pasted into a button.
    func testATabThatLandsOnANonTextControlAbandonsTheRun() throws {
        let harness = try InjectionHarness()
        harness.seedUserClipboard("keep")
        prepareSecondField(harness, role: "AXButton")

        let outcome = runFormFill(harness, trigger: ";btn")

        XCTAssertEqual(outcome, .failedSilent)
        XCTAssertEqual(harness.page.value(of: harness.field), "Jane")
        XCTAssertEqual(harness.page.value(of: harness.elsewhere), "", "nothing is pasted into a non-text control")
        XCTAssertEqual(harness.chords, 1, "only the first segment's paste went out")
    }

    func testATabThatLandsOnAPasswordFieldAbandonsTheRun() throws {
        let harness = try InjectionHarness()
        harness.seedUserClipboard("keep")
        prepareSecondField(harness, role: "AXSecureTextField")

        let outcome = runFormFill(harness, trigger: ";pwd")

        XCTAssertEqual(outcome, .failedSilent)
        XCTAssertEqual(harness.page.value(of: harness.elsewhere), "", "nothing is typed into a password field")
        XCTAssertEqual(harness.chords, 1)
    }

    func testATabThatLeavesNoFocusedElementAbandonsTheRun() throws {
        let harness = try InjectionHarness()
        harness.seedUserClipboard("keep")
        prepareSecondField(harness)
        harness.onPostedKey = { h, code in
            if code == kVK_Tab { h.page.focused = nil }
        }

        let outcome = runFormFill(harness, trigger: ";nil")

        XCTAssertEqual(outcome, .failedSilent)
        XCTAssertEqual(harness.chords, 1)
    }

    func testTheTargetPolicyNeedsAnEditableNonSecureElement() {
        typealias P = TextInjectionPipeline
        XCTAssertTrue(P.multiSegmentTextTargetAllowed(
            elementPresent: true, role: "AXTextField", isSecure: false, acceptsTextMutation: nil
        ))
        XCTAssertTrue(P.multiSegmentTextTargetAllowed(
            elementPresent: true, role: "AXWebArea", isSecure: false, acceptsTextMutation: true
        ))
        XCTAssertFalse(P.multiSegmentTextTargetAllowed(
            elementPresent: true, role: "AXTextField", isSecure: false, acceptsTextMutation: false
        ),
        "a read-only text field is not a target")
        XCTAssertFalse(P.multiSegmentTextTargetAllowed(
            elementPresent: true, role: "AXButton", isSecure: false, acceptsTextMutation: nil
        ))
        XCTAssertFalse(P.multiSegmentTextTargetAllowed(
            elementPresent: true, role: nil, isSecure: false, acceptsTextMutation: nil
        ))
        XCTAssertFalse(P.multiSegmentTextTargetAllowed(
            elementPresent: false, role: "AXTextField", isSecure: false, acceptsTextMutation: true
        ))
        XCTAssertTrue(P.multiSegmentTextTargetAllowed(
            elementPresent: false, role: nil, isSecure: false, acceptsTextMutation: nil,
            allowOpaqueNilElement: true
        ))
        XCTAssertFalse(P.multiSegmentTextTargetAllowed(
            elementPresent: false, role: nil, isSecure: true, acceptsTextMutation: nil,
            allowOpaqueNilElement: true
        ))
        XCTAssertFalse(P.multiSegmentTextTargetAllowed(
            elementPresent: true, role: "AXButton", isSecure: false, acceptsTextMutation: nil,
            allowOpaqueNilElement: true
        ))
        XCTAssertFalse(P.multiSegmentTextTargetAllowed(
            elementPresent: true, role: "AXTextField", isSecure: true, acceptsTextMutation: true
        ))
        XCTAssertFalse(P.multiSegmentTextTargetAllowed(
            elementPresent: true, role: "AXSecureTextField", isSecure: false, acceptsTextMutation: true
        ))
    }

    func testMultiSegmentAbortsImmediatelyOnAppSwitch() throws {
        let harness = try InjectionHarness()
        prepareSecondField(harness)
        harness.onPostedKey = { h, code in
            if code == kVK_Tab {
                // Simulate user switching to another application right as Tab fires.
                h.frontmostPID = InjectionHarness.hostPID + 42
                h.page.focused = h.elsewhere
            }
        }

        let outcome = runFormFill(harness, trigger: ";switch")

        XCTAssertEqual(outcome, .failedSilent)
        XCTAssertEqual(harness.page.value(of: harness.field), "Jane")
        XCTAssertEqual(harness.page.value(of: harness.elsewhere), "", "Second segment must not be delivered after app switch")
    }

    // MARK: - Bounds and secrets

    func testTheKeySegmentLimitIsThirtyTwo() {
        let atLimit = Array(repeating: ExpansionSegment.key("tab"), count: 32)
        let overLimit = atLimit + [.key("tab")]
        XCTAssertFalse(TextInjectionPipeline.exceedsKeySegmentLimit(segments: atLimit, trailingKeys: []))
        XCTAssertTrue(TextInjectionPipeline.exceedsKeySegmentLimit(segments: overLimit, trailingKeys: []))
        XCTAssertTrue(TextInjectionPipeline.exceedsKeySegmentLimit(
            segments: [.text("a")], trailingKeys: Array(repeating: "enter", count: 33)
        ))
    }

    /// Over the limit, nothing is touched: the trigger stays, no key goes out, no paste.
    func testAnExpansionOverTheKeyLimitIsRefusedBeforeAnyMutation() throws {
        let harness = try InjectionHarness()
        harness.seedUserClipboard("keep")
        prepareSecondField(harness)
        var segments: [ExpansionSegment] = [.text("A")]
        for _ in 0..<33 { segments += [.key("tab"), .text("B")] }

        let outcome = runFormFill(harness, trigger: ";many", segments: segments)

        guard case .refused = outcome else { return XCTFail("expected a refusal, got \(String(describing: outcome))") }
        XCTAssertEqual(harness.backspaces, 0, "the trigger is left in place")
        XCTAssertEqual(harness.page.value(of: harness.field), ";many")
        XCTAssertFalse(harness.log.contains(.key(kVK_Tab)))
        XCTAssertEqual(harness.chords, 0)
    }

    /// A secret is never typed segment by segment.
    func testASecretWithAnInlineKeyIsRefusedBeforeAnyMutation() throws {
        let harness = try InjectionHarness()
        harness.seedUserClipboard("keep")
        prepareSecondField(harness)

        let outcome = runFormFill(harness, trigger: ";sec", isSecret: true)

        XCTAssertEqual(outcome, .refused(PermissionCoordinator.sanitizedRefusalReason(
            TextInjectionPipeline.inlineKeyRefusalMessage,
            path: InjectRefusalKind.inlineKeyRefusalPath
        )))
        XCTAssertEqual(harness.backspaces, 0)
        XCTAssertEqual(harness.chords, 0)
        XCTAssertFalse(harness.log.contains(.key(kVK_Tab)))
        XCTAssertEqual(harness.board.string(forType: .string), "keep")
    }

    /// The secure paste path (Inline Search, palette, hotkeys) never runs inline keys: it pastes
    /// with Secure Input allowed, so a key between two pieces could move a password.
    func testTheSecureClipboardPastePathRefusesInlineKeys() throws {
        let harness = try InjectionHarness()
        let userClipboard = "secure-original-clipboard"
        harness.seedUserClipboard(userClipboard)
        harness.seed("")
        prepareSecondField(harness)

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
        harness.pump(in: self, timeout: 10, "secure multi-segment refusal") { finished }

        XCTAssertEqual(outcome, .refused(PermissionCoordinator.sanitizedRefusalReason(
            TextInjectionPipeline.inlineKeyRefusalMessage,
            path: InjectRefusalKind.inlineKeyRefusalPath
        )))
        XCTAssertEqual(harness.chords, 0)
        XCTAssertFalse(harness.log.contains(.key(kVK_Tab)))
        XCTAssertEqual(harness.page.value(of: harness.field), "")
        XCTAssertEqual(harness.board.string(forType: .string), userClipboard)
    }

    // MARK: - PostPasteActionCoordinator owns "keys after an unconfirmed segment"

    func testTheCoordinatorAllowsAXUnreadableInlineKeyAndStopsOnReadableMiss() throws {
        let (dir, store) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        var scheduled: [TimeInterval] = []
        let coordinator = PostPasteActionCoordinator(
            timing: InjectTimingStore(),
            policyStore: store,
            schedule: { delay, work in scheduled.append(delay); work() },
            legacyActionsAfterUnverifiedPasteOverride: { nil }
        )

        for mode in [PostPasteActionMode.disabled, .cursorOnly, .cursorAndTrailingKeys] {
            store.setPolicy(AppInjectionPolicy(postPasteActions: mode), for: "com.example.app")
            var result: String?
            coordinator.continueAfterUnverifiedSegment(
                bundleID: "com.example.app",
                unverifiedReason: .axUnreadable,
                canContinue: { true },
                proceed: { result = "proceed" },
                stop: { result = "stop" }
            )
            XCTAssertEqual(result, "proceed", "\(mode) must still allow inline key after .axUnreadable segment")
        }
        XCTAssertEqual(scheduled.count, 3, "each .axUnreadable continuation waits the host settle delay")

        scheduled.removeAll()
        store.setPolicy(AppInjectionPolicy(postPasteActions: .cursorAndTrailingKeys), for: "com.example.app")
        var missResult: String?
        coordinator.continueAfterUnverifiedSegment(
            bundleID: "com.example.app",
            unverifiedReason: .axReadableMiss,
            canContinue: { true },
            proceed: { missResult = "proceed" },
            stop: { missResult = "stop" }
        )
        XCTAssertEqual(missResult, "stop", "an AX-readable delivery miss must stop immediately")
        XCTAssertTrue(scheduled.isEmpty, "an AX-readable miss does not wait")

        var recheck: String?
        coordinator.continueAfterUnverifiedSegment(
            bundleID: "com.example.app",
            unverifiedReason: .axUnreadable,
            canContinue: { false },
            proceed: { recheck = "proceed" },
            stop: { recheck = "stop" }
        )
        XCTAssertEqual(recheck, "stop", "the continuation is re-checked after the settle delay")
    }

    // MARK: - 10. TEImporter unsupported %key: diagnostic

    func testTEImporterFlagsChordsAndUnknownKeysAsUnsupported() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TEImporterKeyMacroTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let plist: [String: Any] = [
            "name": "Key Macro Group",
            "uuidString": UUID().uuidString,
            "snippetPlists": [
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
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";quit",
                    "plainText": "bye%key:cmd-q%",
                    "label": "Chord",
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

        XCTAssertEqual(result.snippetCount, 3)
        // Supported keys are never "unsupported"; the inline ones still carry the secure-paste
        // warning, because Inline Search and the palette refuse inline keys.
        let supportedDiags = result.diagnostics.filter { $0.trigger == ";supported" }
        XCTAssertEqual(supportedDiags.map(\.reason), [.inlineKeyMacro])

        for trigger in [";unknown", ";quit"] {
            XCTAssertTrue(result.diagnostics.contains {
                $0.trigger == trigger && $0.severity == .downgraded && $0.reason == .unsupportedKeyMacro
            }, "\(trigger) must be flagged unsupported")
        }
    }

    // MARK: - 11. PaletteMacros exposes the supported inline keys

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
