import AppKit
import CoreGraphics
import SourceTreeTestSupport
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

final class GuardedClipboardAndDeferredMacroTests: XCTestCase {

    // MARK: - GuardedClipboardReader

    func testGuardedClipboardReaderRejectsConcealedWithoutMaterializingBytes() {
        var didRead = false
        let value = GuardedClipboardReader.readString(
            types: [PasteboardBroker.concealedType, .string],
            readString: {
                didRead = true
                return "super-secret-password"
            }
        )
        XCTAssertNil(value)
        XCTAssertFalse(didRead, "Concealed payloads must be rejected before reading .string bytes")
    }

    func testGuardedClipboardReaderRespectsRejectTransientFlag() {
        var reads = 0
        let allowed = GuardedClipboardReader.readString(
            types: [PasteboardBroker.transientType, .string],
            readString: {
                reads += 1
                return "temporary-value"
            },
            rejectTransient: false
        )
        XCTAssertEqual(allowed, "temporary-value")
        XCTAssertEqual(reads, 1)

        let rejected = GuardedClipboardReader.readString(
            types: [PasteboardBroker.transientType, .string],
            readString: {
                reads += 1
                return "temporary-value"
            },
            rejectTransient: true
        )
        XCTAssertNil(rejected)
        XCTAssertEqual(reads, 1, "Transient payloads must be rejected without reading when rejectTransient is true")
    }

    func testGuardedClipboardReaderRejectsConcealedOnPrivatePasteboard() {
        let board = NSPasteboard(name: NSPasteboard.Name("dev.devtype.test.guarded.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }

        let concealedItem = NSPasteboardItem()
        concealedItem.setData(Data(), forType: PasteboardBroker.concealedType)
        concealedItem.setString("s3cr3t-token", forType: .string)
        board.clearContents()
        XCTAssertTrue(board.writeObjects([concealedItem]))
        XCTAssertNil(GuardedClipboardReader.readString(from: board))

        board.clearContents()
        XCTAssertTrue(board.setString("plain-clipboard-text", forType: .string))
        XCTAssertEqual(GuardedClipboardReader.readString(from: board), "plain-clipboard-text")
    }

    // MARK: - DynamicTemplateEngine & MacroRenderer implicit pasteboard removal

    func testDynamicTemplateEngineNeverReadsPasteboardWhenClipboardOmitted() {
        let result = DynamicTemplateEngine.shared.resolve("clip={{clipboard}}")
        XCTAssertEqual(result.text, "clip=")
        XCTAssertNil(result.failure)
    }

    func testDynamicTemplateEngineUsesMacroEnvironmentClipboardProvider() {
        var providerCalls = 0
        let env = MacroEnvironment(clipboardProvider: {
            providerCalls += 1
            return "from-env"
        })
        let withTag = DynamicTemplateEngine.shared.resolve("clip={{clipboard}}", environment: env)
        XCTAssertEqual(withTag.text, "clip=from-env")
        XCTAssertEqual(providerCalls, 1)

        let withoutTag = DynamicTemplateEngine.shared.resolve("plain text", environment: env)
        XCTAssertEqual(withoutTag.text, "plain text")
        XCTAssertEqual(providerCalls, 1, "Provider must not be called when template has no clipboard tag")
    }

    func testMacroRendererNeverReadsPasteboardWhenClipboardOmitted() {
        let mustache = MacroRenderer.expand(content: "A={{clipboard}}")
        XCTAssertEqual(mustache.text, "A=")
        XCTAssertNil(mustache.failure)

        let percent = MacroRenderer.expand(content: "B=%clipboard")
        XCTAssertEqual(percent.text, "B=")
        XCTAssertNil(percent.failure)
    }

    func testMacroRendererUsesMacroEnvironmentClipboardProvider() {
        let env = MacroEnvironment(clipboardProvider: { "env-clipboard" })
        let mustache = MacroRenderer.expand(content: "A={{clipboard}}", environment: env)
        XCTAssertEqual(mustache.text, "A=env-clipboard")

        let percent = MacroRenderer.expand(content: "B=%clipboard", environment: env)
        XCTAssertEqual(percent.text, "B=env-clipboard")
    }

    func testMacroRendererReferencesClipboardDetectsBothSyntaxesAndNestedSnippets() {
        XCTAssertTrue(MacroRenderer.referencesClipboard("Hello {{clipboard}}"))
        XCTAssertTrue(MacroRenderer.referencesClipboard("Hello %clipboard"))
        XCTAssertFalse(MacroRenderer.referencesClipboard("Hello {{date}}"))

        let lookup: (String) -> String? = { key in
            key == "clip" ? "nested={{clipboard}}" : nil
        }
        XCTAssertTrue(MacroRenderer.referencesClipboard("prefix {{snippet:clip}}", lookup: lookup))
        XCTAssertTrue(MacroRenderer.referencesClipboard("prefix %snippet:clip%", lookup: lookup))
    }

    // MARK: - TextInjectionPipeline deferred render + BoardHoldOff

    /// The board reads busy to the caller's precondition and twice to `BoardHoldOff`, then free:
    /// inside its budget, however slow the machine is.
    private func leaveABoardThatFreesDuringTheHoldOff(_ harness: InjectionHarness) {
        harness.scriptLeaseReadings([0.09, 0.09, 0.04])
    }

    func testPipelineDeferredMacroRenderRunsAfterBoardHoldOffFreesAndReadsRestoredClipboard() throws {
        let harness = try InjectionHarness()
        harness.leaveAnUnreadPayload(in: self, text: "DEVTYPE_INFLIGHT_PAYLOAD")
        leaveABoardThatFreesDuringTheHoldOff(harness)
        XCTAssertGreaterThan(harness.broker.publicationGateRemaining(), 0, "board must still be busy when inject starts")

        harness.seed("say: `clip")
        var renderedClipboard: String?
        var boardBusyAtRender: Bool?
        var finished = false
        let snippet = SnippetModel(title: "Clip", triggerKeyword: "`clip", replacementText: "got: {{clipboard}}")

        harness.pipeline.inject(
            snippet: snippet,
            triggerLength: ("`clip" as NSString).length,
            swallowed: .notSwallowed,
            erasePlan: ErasePlan(text: "`clip"),
            targetFocus: .resolved(harness.field),
            deferredMacroRender: { clipboardText in
                renderedClipboard = clipboardText
                boardBusyAtRender = harness.broker.publicationGateRemaining() > 0
                let expanded = MacroRenderer.expand(content: snippet.replacementText, clipboardText: clipboardText)
                return .ready(
                    TextInjectionPipeline.DeferredMacroPayload(
                        text: expanded.text,
                        cursorOffset: expanded.cursorOffset,
                        literalRanges: expanded.literalRanges,
                        segments: expanded.segments,
                        trailingKeys: expanded.trailingKeys,
                        clipboardText: clipboardText
                    )
                )
            },
            completion: { _ in finished = true }
        )
        harness.pump(in: self, timeout: 5, "deferred clipboard expansion to finish") { finished }

        XCTAssertEqual(harness.scriptedLeaseReadingsLeft, 0, "the hold-off must have waited on a busy board")
        XCTAssertEqual(boardBusyAtRender, false, "Deferred render must run only after BoardHoldOff completes")
        XCTAssertEqual(renderedClipboard, "the user's own clipboard")
        XCTAssertEqual(harness.page.value(of: harness.field), "say: got: the user's own clipboard")
    }

    func testPipelineWaivedBoardHoldOffSkipsClipboardReadAndPassesEmptyString() throws {
        let harness = try InjectionHarness()
        harness.leaveAnUnreadPayload(in: self, text: "DEVTYPE_INFLIGHT_PAYLOAD")
        XCTAssertGreaterThan(harness.broker.publicationGateRemaining(), BoardHoldOff.budget + 0.1)

        harness.seed("say: `clip")
        var clipboardReadCalls = 0
        var renderedClipboard: String?
        var finished = false
        let snippet = SnippetModel(title: "Clip", triggerKeyword: "`clip", replacementText: "got:[{{clipboard}}]")

        harness.pipeline.inject(
            snippet: snippet,
            triggerLength: ("`clip" as NSString).length,
            swallowed: .notSwallowed,
            erasePlan: ErasePlan(text: "`clip"),
            targetFocus: .resolved(harness.field),
            deferredMacroRender: { clipboardText in
                renderedClipboard = clipboardText
                let expanded = MacroRenderer.expand(content: snippet.replacementText, clipboardText: clipboardText)
                return .ready(
                    TextInjectionPipeline.DeferredMacroPayload(
                        text: expanded.text,
                        cursorOffset: expanded.cursorOffset,
                        literalRanges: expanded.literalRanges,
                        segments: expanded.segments,
                        trailingKeys: expanded.trailingKeys,
                        clipboardText: clipboardText
                    )
                )
            },
            deferredClipboardReader: {
                clipboardReadCalls += 1
                return "SHOULD_NOT_BE_READ"
            },
            completion: { _ in finished = true }
        )
        harness.pump(in: self, timeout: 5, "waived deferred clipboard expansion to finish") { finished }

        XCTAssertEqual(clipboardReadCalls, 0, "Waived BoardHoldOff must never read the pasteboard")
        XCTAssertEqual(renderedClipboard, "")
        XCTAssertEqual(harness.page.value(of: harness.field), "say: got:[]")
    }

    // MARK: - EventTapEngine end-to-end deferred clipboard macros

    private func makeEventTapDriver(
        snippets: [SnippetModel],
        expansionPolicyOverride: ExpansionPolicy? = nil,
        clipboardReader: @escaping () -> String?
    ) throws -> (harness: InjectionHarness, engine: EventTapEngine) {
        let harness = try InjectionHarness()
        harness.frontmostBundleID = "dev.devtype.deferred-clipboard-test"
        harness.page.values[harness.page.key(harness.field)] = ""
        harness.page.selections[harness.page.key(harness.field)] = NSRange(location: 0, length: 0)

        let engine = EventTapEngine()
        engine.pipeline = harness.pipeline
        engine.snippets = snippets
        engine.typeAheadReplayPoster = { _ in }
        engine.swallowedKeyPoster = { _ in }
        engine.liveSecureInputProbe = { [weak harness] in harness?.secureInput ?? false }

        var env = EventTapEngine.ExpansionEnvironment()
        env.permissionSnapshot = { [weak harness] in
            PermissionSnapshot(
                canListenTap: true,
                canUseAX: harness?.trusted ?? false,
                canPostEvents: harness?.canPostEvents ?? false
            )
        }
        env.queryFocusedElement = { [weak harness] _ in
            guard let focused = harness?.page.focused else { return .missing }
            return .available(focused)
        }
        env.evaluateExpandGate = { [weak harness] canUseAX, _, focus in
            let allowed = canUseAX && harness?.trusted == true
            let reason = allowed ? "ok" : "blocked"
            let snapshot = DiagnosticReport.ExpandGateSnapshot(
                canUseAX: canUseAX,
                axTrusted: harness?.trusted ?? false,
                focusedAvailable: focus.element != nil,
                isSecureField: false,
                hasIMEMarkedText: false,
                shouldBlockExpand: !allowed,
                blockReason: reason,
                focusedRole: focus.element.flatMap { harness?.page.roles[harness?.page.key($0) ?? ""] }
            )
            return AXContextChecker.ExpandGateDecision(
                shouldBlock: !allowed,
                reason: reason,
                snapshot: snapshot,
                focus: focus
            )
        }
        env.secureInputActive = { [weak harness] in harness?.secureInput ?? false }
        env.clipboardString = clipboardReader
        env.frontmostPID = { [weak harness] in harness?.frontmostPID }
        env.isFrontmostShellLikeContext = { _ in false }
        env.focusRetry = AXSettleRetry(
            isMainThread: { true },
            sleep: { _ in },
            scheduleOnMain: { _, work in work() }
        )
        env.telemetry = harness.telemetry
        env.recordInjectOutcome = { _, _, _ in }
        engine.expansionEnvironment = env

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        engine.setFrontmostContextForTesting(EventTapEngine.FrontmostContext(
            bundleID: harness.frontmostBundleID,
            processID: harness.frontmostPID,
            isMuted: false,
            isTerminal: false,
            expansionPolicyOverride: expansionPolicyOverride
        ))

        return (harness, engine)
    }

    private func typeTrigger(
        _ trigger: String,
        into engine: EventTapEngine,
        harness: InjectionHarness,
        timeout: TimeInterval = 5.0
    ) {
        harness.page.values[harness.page.key(harness.field)] = ""
        harness.page.selections[harness.page.key(harness.field)] = NSRange(location: 0, length: 0)
        engine.resetBuffer()

        var completed = false
        let previous = engine.onExpansionSucceeded
        engine.onExpansionSucceeded = { _ in completed = true }
        defer { engine.onExpansionSucceeded = previous }

        for character in trigger {
            let text = String(character)
            let source = CGEventSource(stateID: .privateState)
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) else {
                XCTFail("Failed to construct CGEvent")
                return
            }
            let units = Array(text.utf16)
            units.withUnsafeBufferPointer {
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress)
            }
            event.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
            if engine.handleTapEvent(type: .keyDown, event: event) != nil {
                harness.page.insert(text, into: harness.field)
            }
        }

        let deadline = Date(timeIntervalSinceNow: timeout)
        while !completed || engine.isExpanding, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
        }
        XCTAssertTrue(completed && !engine.isExpanding, "Timed out waiting for trigger \(trigger)")
    }

    func testEventTapEngineResolvesMustacheAndPercentClipboardOnlyAfterBoardHoldOff() throws {
        var readBoardBusyStates: [Bool] = []
        var activeHarness: InjectionHarness?

        let mustacheSnippet = SnippetModel(
            title: "Mustache Clip",
            triggerKeyword: ";mc",
            replacementText: "M={{clipboard}}",
            delimiterModeOverride: .immediate
        )
        let percentSnippet = SnippetModel(
            title: "Percent Clip",
            triggerKeyword: ";pc",
            replacementText: "P=%clipboard",
            delimiterModeOverride: .immediate
        )

        let driver = try makeEventTapDriver(
            snippets: [mustacheSnippet, percentSnippet],
            clipboardReader: {
                guard let harness = activeHarness else { return nil }
                readBoardBusyStates.append(harness.broker.publicationGateRemaining() > 0)
                // What the engine reads in the app: the broker's answer, which is the user's
                // saved clipboard while the restore after a lease is still queued.
                return GuardedClipboardReader.readString(from: harness.broker)
            }
        )
        activeHarness = driver.harness
        defer {
            driver.engine.heldCoordinator.cancelAll(reason: .bufferReset)
            driver.harness.pipeline.cancelCurrentInjection()
        }

        // Mustache {{clipboard}} while board frees inside BoardHoldOff budget
        driver.harness.leaveAnUnreadPayload(in: self, text: "OWN_PAYLOAD_1")
        leaveABoardThatFreesDuringTheHoldOff(driver.harness)
        XCTAssertGreaterThan(driver.harness.broker.publicationGateRemaining(), 0)
        typeTrigger(";mc", into: driver.engine, harness: driver.harness)
        XCTAssertEqual(driver.harness.scriptedLeaseReadingsLeft, 0, "the hold-off must have waited on a busy board")
        XCTAssertEqual(driver.harness.page.value(of: driver.harness.field), "M=the user's own clipboard")

        // Percent %clipboard while board frees inside BoardHoldOff budget
        driver.harness.leaveAnUnreadPayload(in: self, text: "OWN_PAYLOAD_2")
        leaveABoardThatFreesDuringTheHoldOff(driver.harness)
        XCTAssertGreaterThan(driver.harness.broker.publicationGateRemaining(), 0)
        typeTrigger(";pc", into: driver.engine, harness: driver.harness)
        XCTAssertEqual(driver.harness.scriptedLeaseReadingsLeft, 0, "the hold-off must have waited on a busy board")
        XCTAssertEqual(driver.harness.page.value(of: driver.harness.field), "P=the user's own clipboard")

        XCTAssertEqual(
            readBoardBusyStates,
            [false, false],
            "EventTapEngine must never read the clipboard while PasteboardBroker still holds the board"
        )
    }

    func testEventTapEngineWaivedBoardHoldOffExpandsEmptyClipboardWithoutReadingOwnPayload() throws {
        var clipboardReads = 0
        let snippet = SnippetModel(
            title: "Mustache Clip",
            triggerKeyword: ";wc",
            replacementText: "W=[{{clipboard}}]",
            delimiterModeOverride: .immediate
        )

        let driver = try makeEventTapDriver(
            snippets: [snippet],
            clipboardReader: {
                clipboardReads += 1
                return "OWN_PAYLOAD_SHOULD_NOT_LEAK"
            }
        )
        defer {
            driver.engine.heldCoordinator.cancelAll(reason: .bufferReset)
            driver.harness.pipeline.cancelCurrentInjection()
        }

        driver.harness.leaveAnUnreadPayload(in: self, text: "OWN_PAYLOAD_SHOULD_NOT_LEAK")
        XCTAssertGreaterThan(driver.harness.broker.publicationGateRemaining(), BoardHoldOff.budget + 0.1)

        typeTrigger(";wc", into: driver.engine, harness: driver.harness)

        XCTAssertEqual(clipboardReads, 0, "Waived BoardHoldOff must never invoke clipboardString")
        XCTAssertEqual(driver.harness.page.value(of: driver.harness.field), "W=[]")
    }

    func testEventTapEngineDeferredClipboardRespectsAbandonDelimiterPolicyOverride() throws {
        let snippet = SnippetModel(
            title: "Keep Delimiter Clip",
            triggerKeyword: ";kd",
            replacementText: "K={{clipboard}}",
            delimiterModeOverride: .keepDelimiter
        )

        let driver = try makeEventTapDriver(
            snippets: [snippet],
            expansionPolicyOverride: ExpansionPolicy(delimiterMode: .abandonDelimiter),
            clipboardReader: { "clip-value" }
        )
        defer {
            driver.engine.heldCoordinator.cancelAll(reason: .bufferReset)
            driver.harness.pipeline.cancelCurrentInjection()
        }

        typeTrigger(";kd ", into: driver.engine, harness: driver.harness)

        XCTAssertEqual(driver.harness.page.value(of: driver.harness.field), "K=clip-value")
    }

    func testEventTapEngineDeferredClipboardRespectsKeepDelimiterPolicyOverride() throws {
        let snippet = SnippetModel(
            title: "Abandon Delimiter Clip",
            triggerKeyword: ";ad",
            replacementText: "A={{clipboard}}",
            delimiterModeOverride: .abandonDelimiter
        )

        let driver = try makeEventTapDriver(
            snippets: [snippet],
            expansionPolicyOverride: ExpansionPolicy(delimiterMode: .keepDelimiter),
            clipboardReader: { "clip-value" }
        )
        defer {
            driver.engine.heldCoordinator.cancelAll(reason: .bufferReset)
            driver.harness.pipeline.cancelCurrentInjection()
        }

        typeTrigger(";ad ", into: driver.engine, harness: driver.harness)

        XCTAssertEqual(driver.harness.page.value(of: driver.harness.field), "A=clip-value ")
    }

    // MARK: - Source contracts

    func testTemplateRenderersContainZeroDirectPasteboardReads() throws {
        let dynamicEngine = SourceContractTests.strippingComments(
            try SourceTree.text("Sources/ExpanderEngine/Engine/DynamicTemplateEngine.swift")
        )
        let macroRenderer = SourceContractTests.strippingComments(
            try SourceTree.text("Sources/ExpanderEngine/Macros/MacroRenderer.swift")
        )
        XCTAssertFalse(
            dynamicEngine.contains("NSPasteboard.general"),
            "DynamicTemplateEngine must never read NSPasteboard.general directly"
        )
        XCTAssertFalse(
            macroRenderer.contains("NSPasteboard.general"),
            "MacroRenderer must never read NSPasteboard.general directly"
        )
    }
}
