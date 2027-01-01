import Carbon.HIToolbox
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

/// The continue-checks of an inject, driven on the shared harness: an insert that erases nothing is
/// still held to them, cursor placement checks them between arrows, and the deferred re-verify is
/// read-only — it may upgrade a recorded outcome on evidence, never mint proof a host's mirror can
/// be trusted in the hold window, and never act for an operation that has been superseded.
final class InjectionContinuationTests: XCTestCase {

    // MARK: An empty erase is not a pass

    func testAnInsertThatErasesNothingIsHeldToTheContinueCheck() throws {
        let control = try InjectionHarness()
        XCTAssertEqual(control.typeExpansion(in: self, erasing: false).text, "say: Sincerely, Slim")

        let harness = try InjectionHarness()
        // Input lands after the inject resolved focus: the very next live read finds the
        // operation stale, however little there is to erase.
        harness.onFocusRead = { harness in harness.pipeline.noteDeliveryInput() }
        let run = harness.typeExpansion(in: self, erasing: false)

        XCTAssertNotEqual(run.outcome, .succeeded, harness.timeline)
        XCTAssertEqual(harness.chords, 0, "an insert with nothing to erase still pasted over a stale operation")
        XCTAssertEqual(run.text, "say: ")
    }

    // MARK: Cursor placement

    private func arrows(_ harness: InjectionHarness) -> Int {
        harness.log.filter { $0 == .key(kVK_LeftArrow) }.count
    }

    func testCursorPlacementPostsOneArrowPerGraphemeAfterTheOffset() throws {
        let harness = try InjectionHarness()
        let run = harness.typeExpansion(in: self, cursorFromEnd: 4)
        XCTAssertEqual(run.text, "say: Sincerely, Slim")
        XCTAssertEqual(arrows(harness), 4, harness.timeline)
    }

    /// The arrows are a burst checked between pairs: when the operation stops being the user's part
    /// way through, the rest are not sent.
    func testCursorPlacementStopsWhenTheOperationMovesBetweenArrows() throws {
        let harness = try InjectionHarness()
        harness.onFocusRead = { harness in
            if harness.log.contains(.key(kVK_LeftArrow)) { harness.page.focused = harness.window }
        }
        harness.typeExpansion(in: self, cursorFromEnd: 4)
        XCTAssertEqual(arrows(harness), 1, "one arrow went before focus moved, none after: \(harness.timeline)")
    }

    // MARK: The deferred re-verify

    private func fieldKey(_ harness: InjectionHarness) -> String { harness.page.key(harness.field) }

    /// A host whose mirror cannot be read for the whole hold window, then can: the paste is
    /// recorded unverified and then upgraded by the re-verify, which reads the field after the
    /// settle. The upgrade is not proof: the mirror caught up only after the window, so its reads
    /// are still not trusted inside one.
    private func unreadableThroughTheHold(_ harness: InjectionHarness, readableAgainAfter delay: TimeInterval) {
        harness.afterPaste = { harness in
            harness.page.unreadable.insert(self.fieldKey(harness))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                harness.page.unreadable.remove(self.fieldKey(harness))
            }
        }
    }

    private func settleForTheReverify(_ harness: InjectionHarness) {
        let until = InputClock.monotonicNow() + InjectTiming.pasteReverifyDelay + 0.2
        harness.pump(in: self, timeout: 3, "the deferred re-verify") { InputClock.monotonicNow() > until }
    }

    func testALateConfirmationUpgradesTheOutcomeButMintsNoReadProof() throws {
        let harness = try InjectionHarness()
        unreadableThroughTheHold(harness, readableAgainAfter: InjectTiming.pasteDeliveryHoldTimeout + 0.1)
        let run = harness.typeExpansion(in: self)
        XCTAssertEqual(run.outcome, .postedUnverified, harness.timeline)
        XCTAssertEqual(PermissionCoordinator.shared.lastRecordedInjectOutcome, .postedUnverified)

        settleForTheReverify(harness)

        XCTAssertEqual(PermissionCoordinator.shared.lastRecordedInjectOutcome, .succeeded,
                       "the re-verify read the pasted text and upgraded the record")
        XCTAssertFalse(
            AXWriteCapabilityStore.shared.hasProvenDeliveryReads(
                bundleID: harness.frontmostBundleID ?? "", role: "AXTextArea"
            ),
            "a late confirmation must not mint read proof"
        )
    }

    /// The control for the proof above: a delivery confirmed inside the hold window *does* earn it.
    func testADeliveryConfirmedInsideTheWindowEarnsReadProof() throws {
        let harness = try InjectionHarness()
        let run = harness.typeExpansion(in: self)
        XCTAssertEqual(run.outcome, .succeeded, harness.timeline)
        XCTAssertTrue(AXWriteCapabilityStore.shared.hasProvenDeliveryReads(
            bundleID: harness.frontmostBundleID ?? "", role: "AXTextArea"
        ))
    }

    /// The re-verify is read-only and keeps only the operation half of the continue-check: an
    /// operation that was superseded before it ran has no claim on the record.
    func testASupersededOperationIsNotUpgradedByTheReverify() throws {
        let harness = try InjectionHarness()
        unreadableThroughTheHold(harness, readableAgainAfter: InjectTiming.pasteDeliveryHoldTimeout + 0.1)
        let run = harness.typeExpansion(in: self)
        XCTAssertEqual(run.outcome, .postedUnverified, harness.timeline)
        harness.pipeline.cancelCurrentInjection()

        settleForTheReverify(harness)

        XCTAssertEqual(PermissionCoordinator.shared.lastRecordedInjectOutcome, .postedUnverified)
    }

    /// A different field that happens to be focused when the re-verify reads proves nothing: the
    /// text must be in the control the paste went to, or in one the verifier vouches for.
    func testADifferentFieldNeverVerifiesThePaste() throws {
        let harness = try InjectionHarness()
        unreadableThroughTheHold(harness, readableAgainAfter: InjectTiming.pasteDeliveryHoldTimeout + 0.1)
        let elsewhereKey = harness.page.key(harness.elsewhere)
        harness.page.values[elsewhereKey] = "an unrelated field"
        harness.page.selections[elsewhereKey] = NSRange(location: 18, length: 0)
        let run = harness.typeExpansion(in: self)
        XCTAssertEqual(run.outcome, .postedUnverified, harness.timeline)
        // The user (or the page) moved on to another field and the paste's own field is gone.
        harness.page.focused = harness.elsewhere
        harness.page.values[fieldKey(harness)] = nil

        settleForTheReverify(harness)

        XCTAssertEqual(PermissionCoordinator.shared.lastRecordedInjectOutcome, .postedUnverified)
    }

    // MARK: Multi-segment continuation and AX-opaque focus handling

    private func makeTempPolicyStore() throws -> (URL, AppInjectionPolicyStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("InjectionContinuationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, AppInjectionPolicyStore(fileURL: dir.appendingPathComponent("injection-policies.json")))
    }

    private func runMultiSegment(
        _ harness: InjectionHarness,
        trigger: String,
        segments: [ExpansionSegment] = [.text("First"), .key("tab"), .text("Second")]
    ) -> PermissionCoordinator.InjectOutcome? {
        harness.seed(trigger)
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
            snippet: SnippetModel(title: "Multi", triggerKeyword: trigger, replacementText: text),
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

    /// An AX-readable host that reports a delivery miss on segment 1 must still abort before
    /// pressing `%key:tab%` or delivering segment 2.
    func testMultiSegmentAbortsOnAXReadableDeliveryMissBeforeKeyMacro() throws {
        let harness = try InjectionHarness()
        let field2Key = harness.page.key(harness.elsewhere)
        harness.page.values[field2Key] = ""
        harness.page.selections[field2Key] = NSRange(location: 0, length: 0)
        harness.page.roles[field2Key] = "AXTextArea"
        // Host ignores Cmd+V while AX remains readable, producing `.axReadableMiss`.
        harness.hostPastes = false
        harness.onPostedKey = { h, code in
            if code == kVK_Tab { h.page.focused = h.elsewhere }
        }

        let outcome = runMultiSegment(harness, trigger: ";miss")

        XCTAssertEqual(outcome, .failedSilent)
        XCTAssertFalse(harness.log.contains(.key(kVK_Tab)), "Tab must not fire after an AX-readable delivery miss")
        XCTAssertEqual(harness.chords, 1)
    }

    // MARK: - Where `.axReadableMiss` comes from

    /// One verified clipboard paste into the harness field, hold capped so the test stays short.
    private func pasteReport(
        _ harness: InjectionHarness, payload: String = "PAYLOAD"
    ) throws -> PasteboardBroker.PasteDeliveryReport {
        let baseline = try XCTUnwrap(harness.verifier.captureFocusedTextObservation(focus: .resolved(harness.field)))
        var report: PasteboardBroker.PasteDeliveryReport?
        harness.broker.pasteViaClipboardDetailed(
            text: payload,
            expectedText: payload,
            baseline: baseline,
            focus: .resolved(harness.field),
            holdTimeoutOverride: 0.3
        ) { report = $0 }
        harness.pump(in: self, timeout: 5, "paste report") { report != nil }
        return try XCTUnwrap(report)
    }

    /// The broker is the only producer of `.axReadableMiss` that the multi-segment guard sees. A
    /// field that stays readable and still reads exactly as it did before ⌘V is a host that ignored
    /// the paste, and has to be reported as such rather than as unreadable.
    func testReadableFieldThatIgnoresThePasteReportsAReadableMiss() throws {
        let harness = try InjectionHarness()
        harness.seed("see ")
        harness.hostPastes = false

        let report = try pasteReport(harness)

        XCTAssertEqual(report, .init(result: .unavailable, unverifiedReason: .axReadableMiss))
    }

    func testUnreadableFieldReportsAxUnreadableNotAReadableMiss() throws {
        let harness = try InjectionHarness()
        harness.seed("see ")
        harness.page.unreadable.insert(harness.page.key(harness.field))
        harness.hostPastes = false

        let report = try pasteReport(harness)

        XCTAssertEqual(report, .init(result: .unavailable, unverifiedReason: .axUnreadable))
    }

    func testReadableFieldThatTakesThePasteIsDelivered() throws {
        let harness = try InjectionHarness()
        harness.seed("see ")

        let report = try pasteReport(harness)

        XCTAssertEqual(report, .init(result: .delivered))
        XCTAssertEqual(harness.page.value(of: harness.field), "see PAYLOAD")
    }

    /// A selection that already holds the payload reads the same whether ⌘V landed or not, so an
    /// unchanged field there is no evidence of a miss.
    func testUnchangedFieldIsNoMissWhenALandedPasteWouldReadTheSame() throws {
        let harness = try InjectionHarness()
        harness.seed("see PAYLOAD", caret: 4, selection: 7)
        harness.hostPastes = false

        let report = try pasteReport(harness)

        XCTAssertEqual(report, .init(result: .unavailable, unverifiedReason: .axUnreadable))
    }

    /// Activating Secure Input or receiving user typing before the inline key fires must abort
    /// the multi-segment expansion during the post-segment settle check.
    func testMultiSegmentAbortsWhenSecureInputOrUserInputOccursBeforeKeyMacro() throws {
        let (dir, store) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Case 1: Secure Input activates right after segment 1's Unicode post.
        let secureHarness = try InjectionHarness(policyStore: store)
        secureHarness.frontmostBundleID = "com.microsoft.VSCode"
        secureHarness.landUnicodeKeys = true
        secureHarness.onPostedKey = { h, code in
            if code == 0 { h.secureInput = true }
        }
        let secureOutcome = runMultiSegment(
            secureHarness,
            trigger: ";si",
            segments: [.text("A"), .key("tab"), .text("B")]
        )
        XCTAssertEqual(secureOutcome, .failedSilent)
        XCTAssertFalse(secureHarness.log.contains(.key(kVK_Tab)),
                       "Tab must not fire once Secure Input activates")

        // Case 2: User types during the settle window after segment 1's Unicode post.
        let typingHarness = try InjectionHarness(policyStore: store)
        typingHarness.frontmostBundleID = "com.microsoft.VSCode"
        typingHarness.landUnicodeKeys = true
        typingHarness.onPostedKey = { h, code in
            if code == 0 { h.pipeline.noteDeliveryInput() }
        }
        let typingOutcome = runMultiSegment(
            typingHarness,
            trigger: ";type",
            segments: [.text("A"), .key("tab"), .text("B")]
        )
        XCTAssertEqual(typingOutcome, .failedSilent)
        XCTAssertFalse(typingHarness.log.contains(.key(kVK_Tab)),
                       "Tab must not fire once user typing supersedes the expansion")
    }

    /// In an AX-opaque host (e.g. Electron / VS Code), a focus-moving key that leaves `liveElement`
    /// as `nil` must proceed when the frontmost process matches and Secure Input is off, and must
    /// still abort if Secure Input activates, the frontmost app changes, or focus lands on a
    /// secure field or non-text AX control.
    func testAXOpaqueNilFocusAfterTabProceedsWhenSafeAndAbortsWhenUnsafe() throws {
        let (dir, store) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Safe nil liveElement in an Electron host: proceeds.
        let okHarness = try InjectionHarness(policyStore: store)
        let electronBundle = "com.electron.opaque-ok.\(UUID().uuidString)"
        okHarness.frontmostBundleID = electronBundle
        okHarness.page.unreadable.insert(okHarness.page.key(okHarness.field))
        okHarness.onPostedKey = { h, code in
            if code == kVK_Tab { h.page.focused = nil }
        }
        let okOutcome = runMultiSegment(okHarness, trigger: ";ok")
        XCTAssertEqual(okOutcome, .postedUnverified)
        XCTAssertEqual(okHarness.chords, 2, "second segment should proceed on nil liveElement in AX-opaque host")

        // Secure Input activates when focus becomes nil: aborts.
        let siHarness = try InjectionHarness(policyStore: store)
        siHarness.frontmostBundleID = "com.electron.opaque-si.\(UUID().uuidString)"
        siHarness.page.unreadable.insert(siHarness.page.key(siHarness.field))
        siHarness.onPostedKey = { h, code in
            if code == kVK_Tab {
                h.page.focused = nil
                h.secureInput = true
            }
        }
        let siOutcome = runMultiSegment(siHarness, trigger: ";osi")
        XCTAssertEqual(siOutcome, .failedSilent)
        XCTAssertEqual(siHarness.chords, 1, "Secure Input must block nil liveElement even in AX-opaque host")

        // Focus lands on a password field in an Electron host: aborts.
        let pwdHarness = try InjectionHarness(policyStore: store)
        pwdHarness.frontmostBundleID = "com.electron.opaque-pwd.\(UUID().uuidString)"
        pwdHarness.page.unreadable.insert(pwdHarness.page.key(pwdHarness.field))
        pwdHarness.page.roles[pwdHarness.page.key(pwdHarness.elsewhere)] = "AXSecureTextField"
        pwdHarness.onPostedKey = { h, code in
            if code == kVK_Tab { h.page.focused = h.elsewhere }
        }
        let pwdOutcome = runMultiSegment(pwdHarness, trigger: ";opwd")
        XCTAssertEqual(pwdOutcome, .failedSilent)
        XCTAssertEqual(pwdHarness.chords, 1, "secure fields must remain blocked in AX-opaque hosts")

        // Focus lands on a non-text button in an Electron host: aborts.
        let btnHarness = try InjectionHarness(policyStore: store)
        btnHarness.frontmostBundleID = "com.electron.opaque-btn.\(UUID().uuidString)"
        btnHarness.page.unreadable.insert(btnHarness.page.key(btnHarness.field))
        btnHarness.page.roles[btnHarness.page.key(btnHarness.elsewhere)] = "AXButton"
        btnHarness.onPostedKey = { h, code in
            if code == kVK_Tab { h.page.focused = h.elsewhere }
        }
        let btnOutcome = runMultiSegment(btnHarness, trigger: ";obtn")
        XCTAssertEqual(btnOutcome, .failedSilent)
        XCTAssertEqual(btnHarness.chords, 1, "non-text AX controls must remain blocked in AX-opaque hosts")
    }

    /// Direct `ClipboardSession` residency test: pacing `.supersedesOwnPayload` keeps segment 1 on
    /// the pasteboard for its settle hold before segment 2 overwrites it, and `endClipboardSession`
    /// holds the user's clipboard restore until the latest residency deadline across all segments.
    func testClipboardSessionPacesSupersedingPublicationsAndTracksLatestResidencyDeadline() throws {
        let harness = try InjectionHarness()
        let userClipboard = "session-user-clipboard"
        harness.seedUserClipboard(userClipboard)
        let session = harness.broker.beginClipboardSession()

        let seg1Done = expectation(description: "segment 1 posted")
        var seg1PostedAt = 0.0
        harness.broker.pasteViaClipboard(
            text: "SEGMENT-1",
            expectedText: nil,
            baseline: nil,
            focus: .resolved(harness.field),
            holdTimeoutOverride: 0.55,
            publicationGate: .supersedesOwnPayload,
            clipboardSession: session
        ) { result in
            XCTAssertEqual(result, .unavailable)
            seg1PostedAt = InputClock.monotonicNow()
            seg1Done.fulfill()
        }
        wait(for: [seg1Done], timeout: 5)
        let firstDeadline = try XCTUnwrap(session.currentLatestResidencyDeadline)

        // Immediately publish segment 2 with `.supersedesOwnPayload` inside the same session.
        let seg2Done = expectation(description: "segment 2 posted")
        var seg2PostedAt = 0.0
        harness.broker.pasteViaClipboard(
            text: "SEGMENT-2",
            expectedText: nil,
            baseline: nil,
            focus: .resolved(harness.field),
            publicationGate: .supersedesOwnPayload,
            clipboardSession: session
        ) { result in
            XCTAssertEqual(result, .unavailable)
            seg2PostedAt = InputClock.monotonicNow()
            seg2Done.fulfill()
        }

        // Segment 1 must still occupy the pasteboard immediately after segment 2 was requested.
        XCTAssertEqual(harness.board.string(forType: .string), "SEGMENT-1",
                       "segment 2 must wait for segment 1's unverified settle hold before overwriting")
        wait(for: [seg2Done], timeout: 5)
        XCTAssertGreaterThanOrEqual(seg2PostedAt - seg1PostedAt, 0.45,
                                    "segment 2 must not post before segment 1's residency hold completes")
        let secondDeadline = try XCTUnwrap(session.currentLatestResidencyDeadline)
        XCTAssertGreaterThanOrEqual(secondDeadline, firstDeadline)

        let ended = expectation(description: "session ended")
        var restoredAt = 0.0
        harness.broker.endClipboardSession(session) {
            restoredAt = InputClock.monotonicNow()
            ended.fulfill()
        }
        wait(for: [ended], timeout: 5)
        XCTAssertGreaterThanOrEqual(restoredAt, secondDeadline - 0.05,
                                    "user clipboard must not be restored before the latest residency deadline")
        XCTAssertEqual(harness.board.string(forType: .string), userClipboard)
    }

    /// An external copy landing between segments inside a `ClipboardSession` must become the
    /// clipboard restored at `endClipboardSession` rather than being overwritten by the stale
    /// pre-expansion snapshot.
    func testClipboardSessionPreservesExternalCopyBetweenSegments() throws {
        let harness = try InjectionHarness()
        harness.seedUserClipboard("initial-user-clipboard")
        let session = harness.broker.beginClipboardSession()

        let seg1Done = expectation(description: "segment 1 posted")
        harness.broker.pasteViaClipboard(
            text: "SEGMENT-1",
            expectedText: nil,
            baseline: nil,
            focus: .resolved(harness.field),
            holdTimeoutOverride: 0.05,
            publicationGate: .supersedesOwnPayload,
            clipboardSession: session
        ) { result in
            XCTAssertEqual(result, .unavailable)
            seg1Done.fulfill()
        }
        wait(for: [seg1Done], timeout: 5)

        // Simulate a concurrent user copy landing after segment 1 and before segment 2.
        let externalCopy = "external-copy-between-segments"
        harness.seedUserClipboard(externalCopy)

        let seg2Done = expectation(description: "segment 2 posted")
        harness.broker.pasteViaClipboard(
            text: "SEGMENT-2",
            expectedText: nil,
            baseline: nil,
            focus: .resolved(harness.field),
            holdTimeoutOverride: 0.05,
            publicationGate: .supersedesOwnPayload,
            clipboardSession: session
        ) { result in
            XCTAssertEqual(result, .unavailable)
            seg2Done.fulfill()
        }
        wait(for: [seg2Done], timeout: 5)

        let ended = expectation(description: "session ended")
        harness.broker.endClipboardSession(session) {
            ended.fulfill()
        }
        wait(for: [ended], timeout: 5)
        XCTAssertEqual(
            harness.board.string(forType: .string),
            externalCopy,
            "endClipboardSession must restore the external copy rather than the stale pre-expansion snapshot"
        )
    }
}
