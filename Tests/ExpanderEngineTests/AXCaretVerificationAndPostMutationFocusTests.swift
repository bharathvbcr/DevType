import ApplicationServices
import Carbon.HIToolbox
import SourceTreeTestSupport
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

final class AXCaretVerificationAndPostMutationFocusTests: XCTestCase {

    // MARK: - AXTextWriter.attemptAXCaretPosition readback & capability checks

    func testAttemptAXCaretPositionVerifiesReadbackAndRejectsFalseSuccess() {
        let element = AXUIElementCreateApplication(4_242)

        // Truthful host: range updates on set and readback matches.
        var truthfulRange = CFRange(location: 12, length: 0)
        var writtenRange: CFRange?
        let truthfulWriter = AXTextWriter(access: .init(
            role: { _ in "AXTextArea" },
            selectedRange: { _ in truthfulRange },
            setSelectedRange: { _, range in
                writtenRange = range
                truthfulRange = range
                return .success
            },
            value: { _ in "hello world!" },
            setSelectedText: { _, _ in .success },
            selectedText: { _ in nil }
        ))
        XCTAssertTrue(truthfulWriter.attemptAXCaretPosition(utf16OffsetFromEnd: 4, focus: .resolved(element)))
        XCTAssertEqual(writtenRange?.location, 8)
        XCTAssertEqual(writtenRange?.length, 0)

        // False-success host: setSelectedRange returns .success but readback stays unchanged.
        var setCalls = 0
        let lyingWriter = AXTextWriter(access: .init(
            role: { _ in "AXTextArea" },
            selectedRange: { _ in CFRange(location: 12, length: 0) },
            setSelectedRange: { _, _ in
                setCalls += 1
                return .success
            },
            value: { _ in "hello world!" },
            setSelectedText: { _, _ in .success },
            selectedText: { _ in nil }
        ))
        XCTAssertFalse(lyingWriter.attemptAXCaretPosition(utf16OffsetFromEnd: 4, focus: .resolved(element)))
        XCTAssertEqual(setCalls, 1)

        // Unreadable readback after .success must fail closed so HID arrows can run.
        var reads = 0
        let unreadableReadbackWriter = AXTextWriter(access: .init(
            role: { _ in "AXTextArea" },
            selectedRange: { _ in
                reads += 1
                return reads == 1 ? CFRange(location: 12, length: 0) : nil
            },
            setSelectedRange: { _, _ in .success },
            value: { _ in "hello world!" },
            setSelectedText: { _, _ in .success },
            selectedText: { _ in nil }
        ))
        XCTAssertFalse(unreadableReadbackWriter.attemptAXCaretPosition(utf16OffsetFromEnd: 4, focus: .resolved(element)))

        // Non-collapsed readback (length != 0) must fail closed.
        var nonEmptyReads = 0
        let nonCollapsedReadbackWriter = AXTextWriter(access: .init(
            role: { _ in "AXTextArea" },
            selectedRange: { _ in
                nonEmptyReads += 1
                return nonEmptyReads == 1 ? CFRange(location: 12, length: 0) : CFRange(location: 8, length: 2)
            },
            setSelectedRange: { _, _ in .success },
            value: { _ in "hello world!" },
            setSelectedText: { _, _ in .success },
            selectedText: { _ in nil }
        ))
        XCTAssertFalse(nonCollapsedReadbackWriter.attemptAXCaretPosition(utf16OffsetFromEnd: 4, focus: .resolved(element)))
    }

    // MARK: - AXTextWriter.attemptAXAdvanceCaret readback checks

    func testAttemptAXAdvanceCaretRejectsFalseSuccessAndUnreadableReadback() {
        let element = AXUIElementCreateApplication(4_242)

        // False-success host: setSelectedRange returns .success without moving the caret.
        var setCalls = 0
        let lyingWriter = AXTextWriter(access: .init(
            role: { _ in "AXTextArea" },
            selectedRange: { _ in CFRange(location: 5, length: 0) },
            setSelectedRange: { _, _ in
                setCalls += 1
                return .success
            },
            value: { _ in "func () {}" },
            setSelectedText: { _, _ in .success },
            selectedText: { _ in nil }
        ))
        XCTAssertFalse(lyingWriter.attemptAXAdvanceCaret(byUTF16Offset: 5, focus: .resolved(element)))
        XCTAssertEqual(setCalls, 1)

        // Unreadable readback after .success must return false.
        var reads = 0
        let unreadableReadbackWriter = AXTextWriter(access: .init(
            role: { _ in "AXTextArea" },
            selectedRange: { _ in
                reads += 1
                return reads == 1 ? CFRange(location: 5, length: 0) : nil
            },
            setSelectedRange: { _, _ in .success },
            value: { _ in "func () {}" },
            setSelectedText: { _, _ in .success },
            selectedText: { _ in nil }
        ))
        XCTAssertFalse(unreadableReadbackWriter.attemptAXAdvanceCaret(byUTF16Offset: 5, focus: .resolved(element)))

        // Non-zero length readback must return false.
        var nonEmptyReads = 0
        let nonCollapsedWriter = AXTextWriter(access: .init(
            role: { _ in "AXTextArea" },
            selectedRange: { _ in
                nonEmptyReads += 1
                return nonEmptyReads == 1 ? CFRange(location: 5, length: 0) : CFRange(location: 10, length: 1)
            },
            setSelectedRange: { _, _ in .success },
            value: { _ in "func () {}" },
            setSelectedText: { _, _ in .success },
            selectedText: { _ in nil }
        ))
        XCTAssertFalse(nonCollapsedWriter.attemptAXAdvanceCaret(byUTF16Offset: 5, focus: .resolved(element)))
    }

    // MARK: - Condemned capability skips

    func testCaretMovesSkipCondemnedCapabilitiesWithoutWriting() {
        let element = AXUIElementCreateApplication(4_242)
        let store = AXWriteCapabilityStore()
        let condemnedBundle = "dev.devtype.condemned-caret-host"
        store.recordFalseSuccess(bundleID: condemnedBundle, role: "AXTextArea")

        var currentRange = CFRange(location: 5, length: 0)
        var setCalls = 0
        let writer = AXTextWriter(
            access: .init(
                role: { _ in "AXTextArea" },
                selectedRange: { _ in currentRange },
                setSelectedRange: { _, range in
                    setCalls += 1
                    currentRange = range
                    return .success
                },
                value: { _ in "func () {}" },
                setSelectedText: { _, _ in .success },
                selectedText: { _ in nil }
            ),
            capabilityStore: store
        )

        // Learned condemnation for (bundleID, role) skips before any range write.
        XCTAssertFalse(
            writer.attemptAXCaretPosition(utf16OffsetFromEnd: 2, bundleID: condemnedBundle, focus: .resolved(element))
        )
        XCTAssertFalse(
            writer.attemptAXAdvanceCaret(byUTF16Offset: 5, bundleID: condemnedBundle, focus: .resolved(element))
        )
        XCTAssertEqual(setCalls, 0)

        // Seeded weak-AX bundle (e.g. Chrome) also skips immediately without touching AXSelectedTextRange.
        XCTAssertFalse(
            writer.attemptAXCaretPosition(utf16OffsetFromEnd: 2, bundleID: "com.google.Chrome", focus: .resolved(element))
        )
        XCTAssertFalse(
            writer.attemptAXAdvanceCaret(byUTF16Offset: 5, bundleID: "com.google.Chrome", focus: .resolved(element))
        )
        XCTAssertEqual(setCalls, 0)

        // An unknown native bundle proceeds and verifies readback.
        XCTAssertTrue(
            writer.attemptAXCaretPosition(utf16OffsetFromEnd: 2, bundleID: "com.apple.Notes", focus: .resolved(element))
        )
        XCTAssertEqual(currentRange.location, 3)
        XCTAssertTrue(
            writer.attemptAXAdvanceCaret(byUTF16Offset: 4, bundleID: "com.apple.Notes", focus: .resolved(element))
        )
        XCTAssertEqual(currentRange.location, 7)
        XCTAssertEqual(setCalls, 2)
    }

    // MARK: - Pipeline HID arrow fallbacks on false-success AX caret moves

    func testFalseSuccessAXCaretPositionFallsBackToHIDLeftArrows() throws {
        var axCaretAttempts = 0
        let lyingAX = AXTextWriter(access: .init(
            role: { _ in "AXTextArea" },
            selectedRange: { _ in CFRange(location: 20, length: 0) },
            setSelectedRange: { _, range in
                if range.length == 0, range.location == 16 {
                    axCaretAttempts += 1
                }
                return .success
            },
            value: { _ in "say: Sincerely, Slim" },
            setSelectedText: { _, _ in .failure },
            selectedText: { _ in nil }
        ))
        let harness = try InjectionHarness(ax: lyingAX)
        let run = harness.typeExpansion(in: self, cursorFromEnd: 4)

        XCTAssertEqual(run.outcome, .succeeded, harness.timeline)
        XCTAssertGreaterThanOrEqual(axCaretAttempts, 1, "AX caret move should have been attempted first")
        let leftArrows = harness.log.filter { $0 == .key(kVK_LeftArrow) }.count
        XCTAssertEqual(leftArrows, 4, "False-success AX caret move must fall back to 4 HID left arrows: \(harness.timeline)")
    }

    func testFalseSuccessAXAdvanceCaretFallsBackToHIDRightArrowsOnUndo() throws {
        var axAdvanceAttempts = 0
        let lyingAX = AXTextWriter(access: .init(
            role: { _ in "AXTextArea" },
            selectedRange: { _ in CFRange(location: 5, length: 0) },
            setSelectedRange: { _, _ in
                axAdvanceAttempts += 1
                return .success
            },
            value: { _ in "func () {}" },
            setSelectedText: { _, _ in .failure },
            selectedText: { _ in nil }
        ))
        let harness = try InjectionHarness(ax: lyingAX)
        harness.seed("func () {}", caret: 5)
        harness.pipeline.recordUndoExpansion(
            .init(
                erasePlan: ErasePlan(text: ";fn"),
                injectedText: "func () {}",
                triggerText: ";fn ",
                bundleID: harness.frontmostBundleID,
                cursorOffset: 5
            ),
            target: .init(pid: InjectionHarness.hostPID, element: harness.field, range: NSRange(location: 5, length: 0))
        )
        let attempt = try XCTUnwrap(
            harness.pipeline.takeUndoAttempt(now: Date(), frontmostPID: InjectionHarness.hostPID)
        )
        var undoFinished = false
        harness.pipeline.onUndoCompleted = { _ in undoFinished = true }
        harness.resetLog()

        harness.pipeline.performUndo(attempt, heldBackspace: nil)
        harness.pump(in: self, timeout: 5, "mid-text undo with HID right arrows") { undoFinished }

        XCTAssertEqual(axAdvanceAttempts, 1, "AX advance caret should be attempted before HID fallback")
        let rightArrows = harness.log.filter { $0 == .key(kVK_RightArrow) }.count
        XCTAssertEqual(rightArrows, 5, "False-success AX advance must fall back to 5 HID right arrows: \(harness.timeline)")
    }

    // MARK: - Post-mutation focus swaps in finishPasteDelivery and AX finish paths

    func testPostMutationFocusSwapOnUnstableRolePreservesCursorAndTrailingKeys() throws {
        let harness = try InjectionHarness()
        let fieldKey = harness.page.key(harness.field)
        let replacementKey = harness.page.key(harness.replacementNode)
        harness.page.roles[fieldKey] = "AXComboBox"
        harness.page.roles[replacementKey] = "AXComboBox"
        // A combo box re-renders its node once the pasted value has committed: DevType reads the
        // landed paste on the captured node, then the host swaps the focused node (keeping the
        // text) before the cursor placement and trailing keys run. That window is what the
        // `.afterMutation` continue-checks in `finishPasteDelivery` exist for.
        //
        // This test used to swap the node at ⌘V key-up, before any read. The paste-hold tick
        // compares the focused node strictly, so it never confirmed delivery and the paste finished
        // `.postedUnverified` with no actions, which is correct for an unconfirmed paste and
        // unrelated to the post-mutation checks this test is about.
        let pasted = "Sincerely, Slim"
        let replacementNode = harness.replacementNode
        var logCountAtSwap: Int?
        harness.page.onRead = { [weak harness] page, element in
            guard logCountAtSwap == nil, page.key(element) == fieldKey,
                  page.values[fieldKey]?.contains(pasted) == true else { return }
            page.values[replacementKey] = page.values[fieldKey]
            page.selections[replacementKey] = page.selections[fieldKey]
            page.focused = replacementNode
            logCountAtSwap = harness?.log.count ?? 0
        }

        let run = harness.typeExpansion(
            in: self,
            result: pasted,
            cursorFromEnd: 4,
            trailingKeys: ["enter"]
        )

        let swapAt = try XCTUnwrap(logCountAtSwap, "the host must swap the node after the paste was read: \(harness.timeline)")
        XCTAssertEqual(run.outcome, .succeeded, harness.timeline)
        let firstLeftArrow = try XCTUnwrap(harness.log.firstIndex(of: .key(kVK_LeftArrow)), harness.timeline)
        XCTAssertGreaterThanOrEqual(firstLeftArrow, swapAt, "the cursor placement must run after the swap: \(harness.timeline)")
        let leftArrows = harness.log.filter { $0 == .key(kVK_LeftArrow) }.count
        let returns = harness.log.filter { $0 == .key(kVK_Return) }.count
        XCTAssertEqual(leftArrows, 4, "Unstable-role node swap after paste must not abort cursor placement: \(harness.timeline)")
        XCTAssertEqual(returns, 1, "Unstable-role node swap after paste must not abort trailing keys: \(harness.timeline)")
    }

    /// The other half of the combo-box swap above: once the paste has been read, focus moves to a
    /// *different* control in the same app (here a text field 300 pt lower holding its own text).
    /// The `.afterMutation` gate skips the element comparison for an unstable captured role, so
    /// on its own it is a pid-only check; the post-paste keys must still go only to the control
    /// the paste targeted, or to a vouched replacement of it. None reach the other control.
    func testAControlThatTookFocusAfterThePasteGetsNoCaretKeysOrTrailingKeys() throws {
        let harness = try InjectionHarness()
        let fieldKey = harness.page.key(harness.field)
        let otherKey = harness.page.key(harness.elsewhere)
        harness.page.roles[fieldKey] = "AXComboBox"
        harness.page.roles[otherKey] = "AXTextField"
        harness.page.frames[otherKey] = harness.frame.offsetBy(dx: 0, dy: 300)
        harness.page.values[otherKey] = "other form"
        harness.page.selections[otherKey] = NSRange(location: 10, length: 0)
        let pasted = "Sincerely, Slim"
        let other = harness.elsewhere
        var logCountAtSwap: Int?
        harness.page.onRead = { [weak harness] page, element in
            guard logCountAtSwap == nil, page.key(element) == fieldKey,
                  page.values[fieldKey]?.contains(pasted) == true else { return }
            page.focused = other
            logCountAtSwap = harness?.log.count ?? 0
        }

        let run = harness.typeExpansion(in: self, result: pasted, cursorFromEnd: 4, trailingKeys: ["enter"])

        let swapAt = try XCTUnwrap(logCountAtSwap, "focus must move after the paste was read: \(harness.timeline)")
        XCTAssertTrue(harness.log.contains(.paste(landed: true)), harness.timeline)
        let keysAfterSwap = harness.log[swapAt...].filter {
            $0 == .key(kVK_LeftArrow) || $0 == .key(kVK_RightArrow) || $0 == .key(kVK_Return)
        }
        XCTAssertEqual(keysAfterSwap, [], "a control that took focus must get no caret or trailing keys: \(harness.timeline)")
        XCTAssertEqual(harness.page.value(of: other), "other form")
        XCTAssertNotEqual(run.outcome, .succeeded, "the post-paste work was not done: \(harness.timeline)")
    }

    /// Focus moves to the other control *during* cursor placement, after the paste guard passed:
    /// the check before each remaining arrow, and before the trailing keys, is what stops them.
    func testAControlThatTookFocusDuringCursorPlacementGetsNoFurtherKeys() throws {
        let harness = try InjectionHarness()
        let fieldKey = harness.page.key(harness.field)
        let otherKey = harness.page.key(harness.elsewhere)
        harness.page.roles[fieldKey] = "AXComboBox"
        harness.page.roles[otherKey] = "AXTextField"
        harness.page.frames[otherKey] = harness.frame.offsetBy(dx: 0, dy: 300)
        harness.page.values[otherKey] = "other form"
        var logCountAtMove: Int?
        harness.onPostedKey = { harness, code in
            guard code == kVK_LeftArrow, logCountAtMove == nil else { return }
            harness.page.focused = harness.elsewhere
            logCountAtMove = harness.log.count
        }

        _ = harness.typeExpansion(in: self, cursorFromEnd: 4, trailingKeys: ["enter"])

        let movedAt = try XCTUnwrap(logCountAtMove, "the first cursor arrow must be posted: \(harness.timeline)")
        let keysAfterMove = harness.log[movedAt...].filter {
            $0 == .key(kVK_LeftArrow) || $0 == .key(kVK_RightArrow) || $0 == .key(kVK_Return)
        }
        XCTAssertEqual(keysAfterMove, [], "no further caret or trailing keys after focus moved: \(harness.timeline)")
        XCTAssertEqual(harness.page.value(of: harness.elsewhere), "other form")
    }

    /// The kept delimiter is typed back after the expansion. Its gate (`finishSucceeded`) is the
    /// same pid-only check for an unstable role, so it must not type the delimiter into a control
    /// that took focus while the cursor was being placed. The first run, with no move, shows the
    /// replay is observable here.
    func testTheKeptDelimiterIsNotTypedIntoAControlThatTookFocusDuringCursorPlacement() throws {
        let space = SwallowedKey(didSwallow: true, unicode: " ", keyCode: Int64(kVK_Space), flags: [])

        func run(movingFocusAfterTheCursor moveFocus: Bool) throws -> (spaces: Int, other: String?) {
            let harness = try InjectionHarness()
            let fieldKey = harness.page.key(harness.field)
            let otherKey = harness.page.key(harness.elsewhere)
            harness.page.roles[fieldKey] = "AXComboBox"
            harness.page.roles[otherKey] = "AXTextField"
            harness.page.frames[otherKey] = harness.frame.offsetBy(dx: 0, dy: 300)
            harness.page.values[otherKey] = "other form"
            harness.landUnicodeKeys = true
            var leftArrows = 0
            harness.onPostedKey = { harness, code in
                guard moveFocus, code == kVK_LeftArrow else { return }
                leftArrows += 1
                if leftArrows == 4 { harness.page.focused = harness.elsewhere }
            }
            harness.pipeline.oweSwallowedKey(space)
            _ = harness.typeExpansion(
                in: self, swallowed: space, cursorFromEnd: 4, replayKeptDelimiter: true
            )
            if moveFocus {
                XCTAssertEqual(leftArrows, 4, "the cursor must be placed before focus moves: \(harness.timeline)")
            }
            return (harness.log.filter { $0 == .key(kVK_Space) }.count, harness.page.value(of: harness.elsewhere))
        }

        let stayed = try run(movingFocusAfterTheCursor: false)
        XCTAssertEqual(stayed.spaces, 1, "with focus kept, the kept delimiter is typed back once")
        let moved = try run(movingFocusAfterTheCursor: true)
        XCTAssertEqual(moved.spaces, 0, "the kept delimiter must not be typed into the control that took focus")
        XCTAssertEqual(moved.other, "other form")
    }

    func testFinishPasteDeliveryNotPostedAbortsRestoreOnUnrelatedAppSwitch() throws {
        let harness = try InjectionHarness()
        let fieldKey = harness.page.key(harness.field)
        harness.page.roles[fieldKey] = "AXComboBox"
        // Force broker to refuse Cmd+V (.notPosted) and simulate switching to another app PID.
        harness.brokerRefusesTarget = true
        harness.onFocusRead = { harness in
            if harness.backspaces > 0 {
                harness.frontmostPID = InjectionHarness.hostPID + 99
            }
        }

        let run = harness.typeExpansion(in: self)

        XCTAssertNotEqual(run.outcome, .succeeded, harness.timeline)
        XCTAssertEqual(harness.chords, 0, "Unrelated app switch must abort trigger restoration after .notPosted: \(harness.timeline)")
    }

    func testPostMutationWiringUsesAfterMutationInAXFinishAndPasteDelivery() throws {
        let pipeline = SourceContractTests.strippingComments(
            try SourceTree.text("Sources/ExpanderEngine/Engine/TextInjectionPipeline.swift")
        )
        let finishAXOnly = try SourceTree.functionBody("func finishAXOnly(", in: pipeline)
        XCTAssertTrue(
            finishAXOnly.contains("shouldContinue: canProceedAfterMutation"),
            "finishAXOnly must pass canProceedAfterMutation to positionCursorIfNeeded"
        )
        let finishAXRange = try SourceTree.functionBody("func finishAXRange(", in: pipeline)
        XCTAssertEqual(
            finishAXRange.components(separatedBy: "shouldContinue: canProceedAfterMutation").count - 1,
            2,
            "finishAXRange must pass canProceedAfterMutation to both positionCursorIfNeeded and postTrailingKeys"
        )
        // After the paste the post-mutation owner is `followsVouchedReplacement`: the
        // `.afterMutation` relaxation for an unstable role, with the focused control still
        // required to be the captured one or its vouched replacement. A bare
        // `canContinue(context, phase: .afterMutation)` here is pid-only for a combo box.
        let finishPaste = try SourceTree.functionBody("private func finishPasteDelivery(", in: pipeline)
        XCTAssertTrue(
            finishPaste.contains("let stillOurs = { self.followsVouchedReplacement(context) }"),
            "finishPasteDelivery stillOurs guard must be followsVouchedReplacement"
        )
        XCTAssertTrue(
            finishPaste.contains("canContinue: stillOurs"),
            "finishPasteDelivery PostPasteActionCoordinator hook must use the same guard"
        )
        XCTAssertFalse(
            finishPaste.contains("canContinue(context, phase: .afterMutation)"),
            "finishPasteDelivery must not gate post-paste keys on a pid-only continue-check"
        )
    }

    /// The secure clipboard paste places `{{cursor}}` through the same AX caret move as the
    /// ordinary path, so a `(bundle, role)` already condemned as a false-success AX host must be
    /// skipped there too: straight to HID arrows, with no AXSelectedTextRange write first. Covers
    /// the Unicode route and the unverified clipboard route (opted into post-paste actions).
    func testSecureClipboardPasteSkipsCondemnedAXCaretMove() throws {
        let condemnedBundle = "dev.devtype.condemned-secure-caret-host"
        let routes: [(name: String, policy: AppInjectionPolicy, landUnicode: Bool)] = [
            ("unicode", AppInjectionPolicy(backend: .unicode), true),
            ("unverified clipboard", AppInjectionPolicy(backend: .clipboard, postPasteActions: .cursorAndTrailingKeys), false)
        ]
        for route in routes {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("DevTypeCondemnedCaret-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let policyStore = AppInjectionPolicyStore(fileURL: dir.appendingPathComponent("policies.json"))
            policyStore.setPolicy(route.policy, for: condemnedBundle)

            let store = AXWriteCapabilityStore()
            store.recordFalseSuccess(bundleID: condemnedBundle, role: "AXTextArea")
            var caretWrites = 0
            let writer = AXTextWriter(
                access: .init(
                    role: { _ in "AXTextArea" },
                    selectedRange: { _ in CFRange(location: 11, length: 0) },
                    setSelectedRange: { _, _ in
                        caretWrites += 1
                        return .success
                    },
                    value: { _ in "hello world" },
                    setSelectedText: { _, _ in .failure },
                    selectedText: { _ in nil }
                ),
                capabilityStore: store
            )
            let harness = try InjectionHarness(policyStore: policyStore, ax: writer)
            harness.frontmostBundleID = condemnedBundle
            harness.landUnicodeKeys = route.landUnicode
            harness.seed("")

            let snippet = SnippetModel(title: "Condemned", triggerKeyword: "", replacementText: "hello {{cursor}}world")
            var outcome: PermissionCoordinator.InjectOutcome?
            var finished = false
            harness.pipeline.injectSecureClipboardPasteOnMain(
                snippet: snippet,
                clipboardOverride: nil,
                swallowed: .notSwallowed,
                preResolvedText: "hello world",
                preResolvedCursorOffset: 6,
                trailingKeys: [],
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
            harness.pump(in: self, timeout: 10, "secure paste into a condemned caret host (\(route.name))") { finished }

            XCTAssertEqual(outcome, .postedUnverified, "\(route.name): \(harness.timeline)")
            XCTAssertEqual(
                caretWrites, 0,
                "\(route.name): a condemned (bundle, role) must not get an AX caret write: \(harness.timeline)"
            )
            XCTAssertEqual(
                harness.log.filter { $0 == .key(kVK_LeftArrow) }.count,
                5,
                "\(route.name): the caret still lands, by HID arrows past 'world': \(harness.timeline)"
            )
        }
    }
}
