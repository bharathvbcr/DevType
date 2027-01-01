import AppKit
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

final class InjectionPolicyRoutingTests: XCTestCase {

    private struct NoLayout: KeyboardLayoutProviding {
        func currentSourceID() -> String? { nil }
        func keyCode(for character: Character) -> CGKeyCode? { nil }
    }

    private func makeTempStore() throws -> (dir: URL, store: AppInjectionPolicyStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePolicyRouting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, AppInjectionPolicyStore(fileURL: dir.appendingPathComponent("policies.json")))
    }

    // MARK: - InjectionPlanner policy evaluation

    func testExplicitUnicodeOverridesShellLikeButNotRichPasteWhileKeepingControlScalarGate() {
        let terminal = "com.googlecode.iterm2"
        XCTAssertEqual(
            InjectionPlanner.insertAfterErase(
                bundleID: terminal,
                text: "echo hi\necho bye",
                shellLike: true,
                policy: .unicode
            ),
            .unicode
        )
        XCTAssertEqual(
            InjectionPlanner.insertAfterErase(
                bundleID: "com.example.RemoteDesktop",
                text: "rich body",
                shellLike: false,
                isRichPaste: true,
                policy: .unicode
            ),
            .clipboard,
            "rich content exists only on the pasteboard; typing it would drop formatting and images"
        )
        // Unsafe control scalars still fall back to clipboard even under explicit unicode.
        XCTAssertEqual(
            InjectionPlanner.insertAfterErase(
                bundleID: terminal,
                text: "danger\u{0008}",
                shellLike: true,
                policy: .unicode
            ),
            .clipboard
        )
        XCTAssertEqual(
            InjectionPlanner.insertAfterErase(
                bundleID: terminal,
                text: "",
                shellLike: true,
                policy: .unicode
            ),
            .nothing
        )
    }

    func testExplicitClipboardOverridesSwallowsSyntheticPasteApps() {
        let cursor = "com.todesktop.230313mzl4w4u92"
        XCTAssertEqual(
            InjectionPlanner.insertAfterErase(
                bundleID: cursor,
                text: "hello",
                policy: .clipboard
            ),
            .clipboard
        )
    }

    func testAutoModePreservesExistingRichShellAndCursorDefaults() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cursor = "com.todesktop.230313mzl4w4u92"
        XCTAssertEqual(
            InjectionPlanner.insertAfterErase(bundleID: cursor, text: "hello", policy: store.resolvedPolicy(for: cursor).backend),
            .unicode
        )
        XCTAssertEqual(
            InjectionPlanner.insertAfterErase(
                bundleID: cursor,
                text: "formatted",
                isRichPaste: true,
                policy: store.resolvedPolicy(for: cursor).backend
            ),
            .clipboard
        )
        XCTAssertEqual(
            InjectionPlanner.insertAfterErase(
                bundleID: cursor,
                text: "ls\n",
                shellLike: true,
                policy: store.resolvedPolicy(for: cursor).backend
            ),
            .clipboard
        )

        store.setPolicy(AppInjectionPolicy(backend: .unicode), for: "com.utmapp.UTM")
        XCTAssertEqual(
            InjectionPlanner.insertAfterErase(
                bundleID: "com.utmapp.UTM",
                text: "plain",
                policy: store.resolvedPolicy(for: "com.utmapp.UTM").backend
            ),
            .unicode
        )
        XCTAssertEqual(
            InjectionPlanner.insertAfterErase(
                bundleID: "com.utmapp.UTM",
                text: "formatted",
                isRichPaste: true,
                policy: store.resolvedPolicy(for: "com.utmapp.UTM").backend
            ),
            .clipboard,
            "a Unicode rule never types a rich snippet"
        )
    }

    func testPerAppAutoRuleIsAuthoritativeOverAForcedGlobalBackend() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        store.setGlobalPolicy(AppInjectionPolicy(backend: .unicode))
        store.setPolicy(AppInjectionPolicy(backend: .auto), for: "com.example.Editor")

        XCTAssertEqual(store.resolvedPolicy(for: "com.example.Editor").backend, .auto,
                       "an app rule set to Auto uses the built-in heuristics for that app")
        XCTAssertEqual(store.resolvedPolicy(for: "com.example.Other").backend, .unicode)
    }

    // MARK: - HIDKeyPoster custom multi-modifier paste chord

    func testCustomControlShiftVPasteChordPostsExactOrderFlagsAndMagicTag() {
        var events: [CGEvent] = []
        let hid = HIDKeyPoster(
            commandEventIO: .init(canPost: { true }, post: { events.append($0) }, pause: {}),
            layout: KeyboardLayoutState(provider: NoLayout())
        )
        let shortcut = PasteShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: [.control, .shift])

        let done = expectation(description: "custom chord posted")
        var postedResult = false
        hid.postPasteChordAsync(shortcut: shortcut) { posted in
            postedResult = posted
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        XCTAssertTrue(postedResult)
        XCTAssertEqual(
            events.map { Int($0.getIntegerValueField(.keyboardEventKeycode)) },
            [kVK_Control, kVK_Shift, kVK_ANSI_V, kVK_ANSI_V, kVK_Shift, kVK_Control]
        )
        XCTAssertEqual(
            events.map { $0.flags.intersection([.maskControl, .maskAlternate, .maskShift, .maskCommand]) },
            [
                [.maskControl],
                [.maskControl, .maskShift],
                [.maskControl, .maskShift],
                [.maskControl, .maskShift],
                [.maskControl],
                []
            ]
        )
        for event in events {
            XCTAssertEqual(
                event.getIntegerValueField(.eventSourceUserData),
                SyntheticEventMarker.magicUserData,
                "Every posted chord event must be tagged so EventTapEngine ignores it"
            )
        }
    }

    func testModifierLessPasteShortcutFailsClosedWithoutPosting() {
        var events: [CGEvent] = []
        let hid = HIDKeyPoster(
            commandEventIO: .init(canPost: { true }, post: { events.append($0) }, pause: {}),
            layout: KeyboardLayoutState(provider: NoLayout())
        )
        let invalid = PasteShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: [])
        let done = expectation(description: "invalid chord rejected")
        var postedResult = true
        hid.postPasteChordAsync(shortcut: invalid) { posted in
            postedResult = posted
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        XCTAssertFalse(postedResult)
        XCTAssertTrue(events.isEmpty)
    }

    func testCancellationMidMultiModifierChordReleasesPressedModifiersInReverseOrder() {
        // Case 1: cancelled between modifier 0 down and modifier 1 down.
        var step = 0
        var log: [String] = []
        var results: [Bool] = []
        HIDKeyPoster.performKeyChord(
            modifierCount: 2,
            shouldContinue: {
                step += 1
                return step <= 1
            },
            canPost: { true },
            postModifierDown: { index in
                log.append("down:\(index)")
                return true
            },
            postKey: {
                log.append("key")
                return true
            },
            releaseModifier: { index in
                log.append("up:\(index)")
            },
            schedule: { _ in XCTFail("Should not schedule when cancelled mid-modifier press") },
            completion: { results.append($0) }
        )
        XCTAssertEqual(log, ["down:0", "up:0"])
        XCTAssertEqual(results, [false])

        // Case 2: cancelled in the modifier gap after both modifiers went down.
        var allow = true
        var scheduled: [() -> Void] = []
        log.removeAll()
        results.removeAll()
        HIDKeyPoster.performKeyChord(
            modifierCount: 2,
            shouldContinue: { allow },
            canPost: { true },
            postModifierDown: { index in
                log.append("down:\(index)")
                return true
            },
            postKey: {
                log.append("key")
                return true
            },
            releaseModifier: { index in
                log.append("up:\(index)")
            },
            schedule: { scheduled.append($0) },
            completion: { results.append($0) }
        )
        XCTAssertEqual(log, ["down:0", "down:1"])
        allow = false
        scheduled.removeFirst()()
        XCTAssertEqual(log, ["down:0", "down:1", "up:1", "up:0"])
        XCTAssertEqual(results, [false])
        XCTAssertTrue(scheduled.isEmpty)
    }

    // MARK: - PasteboardBroker shortcut routing

    func testPasteboardBrokerRoutesTextAndImagePastesThroughResolvedShortcut() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let customBundle = "com.utmapp.UTM"
        let defaultBundle = "com.apple.TextEdit"
        let ctrlShiftV = PasteShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: [.control, .shift])
        store.setPolicy(AppInjectionPolicy(backend: .clipboard, pasteShortcut: ctrlShiftV), for: customBundle)

        var postedEvents: [CGEvent] = []
        let hid = HIDKeyPoster(
            commandEventIO: .init(canPost: { true }, post: { postedEvents.append($0) }, pause: {}),
            layout: KeyboardLayoutState(provider: NoLayout())
        )
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let field = AXUIElementCreateApplication(7_101)
        var brokerEnv = PasteboardBroker.Environment()
        brokerEnv.pasteboard = { board }
        brokerEnv.canPostEvents = { true }
        brokerEnv.secureInputActive = { false }
        brokerEnv.frontmostPID = { 7_101 }
        brokerEnv.targetCurrent = { _, _, _ in true }

        let broker = PasteboardBroker(
            hid: hid,
            verifier: DeliveryVerifier.shared,
            timing: InjectTimingStore(),
            policyStore: store,
            environment: brokerEnv
        )

        // 1. Text paste into configured app uses Control+Shift+V.
        let textCustomDone = expectation(description: "text custom paste")
        broker.pasteViaClipboard(
            text: "hello",
            expectedText: nil,
            baseline: nil,
            focus: .resolved(field),
            bundleID: customBundle,
            completeBeforeRestore: true
        ) { _ in textCustomDone.fulfill() }
        wait(for: [textCustomDone], timeout: 5)

        XCTAssertEqual(
            postedEvents.map { Int($0.getIntegerValueField(.keyboardEventKeycode)) },
            [kVK_Control, kVK_Shift, kVK_ANSI_V, kVK_ANSI_V, kVK_Shift, kVK_Control]
        )

        // 2. Text paste into unconfigured app still uses Command+V.
        postedEvents.removeAll()
        let textDefaultDone = expectation(description: "text default paste")
        broker.pasteViaClipboard(
            text: "hello",
            expectedText: nil,
            baseline: nil,
            focus: .resolved(field),
            bundleID: defaultBundle,
            completeBeforeRestore: true
        ) { _ in textDefaultDone.fulfill() }
        wait(for: [textDefaultDone], timeout: 5)

        XCTAssertEqual(
            postedEvents.map { Int($0.getIntegerValueField(.keyboardEventKeycode)) },
            [kVK_Command, kVK_ANSI_V, kVK_ANSI_V, kVK_Command]
        )

        // 3. Image paste into configured app also uses Control+Shift+V.
        postedEvents.removeAll()
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        let image = NSImage(size: NSSize(width: 4, height: 4))
        image.addRepresentation(rep)

        let imageCustomDone = expectation(description: "image custom paste")
        broker.pasteImageViaClipboard(
            image: image,
            imagePath: nil,
            bundleID: customBundle,
            focus: .resolved(field)
        ) { _ in imageCustomDone.fulfill() }
        wait(for: [imageCustomDone], timeout: 5)

        XCTAssertEqual(
            postedEvents.map { Int($0.getIntegerValueField(.keyboardEventKeycode)) },
            [kVK_Control, kVK_Shift, kVK_ANSI_V, kVK_ANSI_V, kVK_Shift, kVK_Control]
        )
    }

    // MARK: - Plain-text override routing

    func testCompilePlainTextWithOffsetMapPreservesLiteralRangesAndProjectsCursor() {
        let source = "**Bold** *literal* and tail"
        let literalRange = (source as NSString).range(of: "*literal*")
        let rawCursor = (source as NSString).range(of: "and tail").location

        let full = MarkdownRichTextCompiler.compile(source, literalRanges: [literalRange])
        let plain = MarkdownRichTextCompiler.compilePlainTextWithOffsetMap(
            source,
            literalRanges: [literalRange]
        )

        XCTAssertEqual(plain.plainText, full.plainText)
        XCTAssertEqual(plain.plainText, "Bold *literal* and tail")
        XCTAssertEqual(plain.offsetMap, full.offsetMap)
        XCTAssertEqual(plain.projectCursorOffset(rawCursor), full.projectCursorOffset(rawCursor))
        XCTAssertEqual(plain.projectCursorOffset(rawCursor), ("Bold *literal* " as NSString).length)
    }

    func testForcePlainTextRoutesMarkdownThroughUnicodeWithProjectedCursor() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let harness = try InjectionHarness(policyStore: store)
        harness.landUnicodeKeys = true
        harness.seedUserClipboard("keep-me")
        let bundleID = try XCTUnwrap(harness.frontmostBundleID)
        store.setPolicy(
            AppInjectionPolicy(backend: .unicode, forcePlainText: true),
            for: bundleID
        )

        let trigger = ";md"
        harness.seed("say: " + trigger)
        let snippet = SnippetModel(
            title: "Markdown Cursor",
            triggerKeyword: trigger,
            replacementText: "**Hello** {{cursor}}World",
            isPlainText: false,
            contentFormat: .markdown
        )

        var outcome: PermissionCoordinator.InjectOutcome?
        var finished = false
        harness.pipeline.inject(
            snippet: snippet,
            triggerLength: (trigger as NSString).length,
            swallowed: .notSwallowed,
            erasePlan: ErasePlan(text: trigger),
            targetFocus: .resolved(harness.field),
            completion: { outcome = $0; finished = true }
        )
        harness.pump(in: self, timeout: 10, "plain-text markdown unicode expansion") { finished }

        XCTAssertNotNil(outcome)
        XCTAssertEqual(harness.chords, 0, "forcePlainText + .unicode must not paste via clipboard")
        XCTAssertEqual(harness.page.value(of: harness.field), "say: Hello World")
        XCTAssertEqual(
            harness.log.filter { $0 == .key(kVK_LeftArrow) }.count,
            5,
            "projected cursor after 'Hello ' must move left past 'World' (5 chars)"
        )
        XCTAssertEqual(harness.board.string(forType: .string), "keep-me")
        XCTAssertNil(harness.board.data(forType: .rtf))
        XCTAssertNil(harness.board.data(forType: .html))
    }

    func testMarkdownWithoutForcePlainTextStillPastesRichViaClipboardEvenWithUnicodeBackend() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let harness = try InjectionHarness(policyStore: store)
        harness.landUnicodeKeys = true
        harness.seedUserClipboard("keep-me")
        let bundleID = try XCTUnwrap(harness.frontmostBundleID)
        store.setPolicy(
            AppInjectionPolicy(backend: .unicode, forcePlainText: false),
            for: bundleID
        )

        let trigger = ";md"
        harness.seed("say: " + trigger)
        let snippet = SnippetModel(
            title: "Rich Markdown",
            triggerKeyword: trigger,
            replacementText: "**Hello** World",
            isPlainText: false,
            contentFormat: .markdown
        )

        var finished = false
        harness.pipeline.inject(
            snippet: snippet,
            triggerLength: (trigger as NSString).length,
            swallowed: .notSwallowed,
            erasePlan: ErasePlan(text: trigger),
            targetFocus: .resolved(harness.field),
            completion: { _ in finished = true }
        )
        harness.pump(in: self, timeout: 10, "rich markdown clipboard expansion") { finished }

        XCTAssertEqual(harness.chords, 1, "rich Markdown without forcePlainText must still paste via clipboard")
        XCTAssertEqual(harness.page.value(of: harness.field), "say: Hello World")
    }

    func testSecureClipboardPasteRespectsForcePlainTextOverride() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let harness = try InjectionHarness(policyStore: store)
        let bundleID = try XCTUnwrap(harness.frontmostBundleID)
        let snippet = SnippetModel(
            title: "Secure Markdown",
            triggerKeyword: "",
            replacementText: "**Hello** World",
            isPlainText: false,
            contentFormat: .markdown
        )

        // With forcePlainText enabled, secure clipboard paste omits RTF and HTML payloads.
        store.setPolicy(AppInjectionPolicy(backend: .auto, forcePlainText: true), for: bundleID)
        harness.seedUserClipboard()
        var plainDone = false
        harness.pipeline.injectSecureClipboardPasteOnMain(
            snippet: snippet,
            clipboardOverride: nil,
            swallowed: .notSwallowed,
            preResolvedText: nil,
            trailingKeys: [],
            snippetLookup: nil,
            focus: .resolved(harness.field),
            replacesSelection: false,
            shouldContinue: { true },
            operationIsCurrent: { true },
            completion: { _ in plainDone = true }
        )
        harness.pump(in: self, timeout: 10, "secure paste with forcePlainText") { plainDone }

        XCTAssertEqual(harness.board.string(forType: .string), "Hello World")
        XCTAssertNil(harness.board.data(forType: .rtf))
        XCTAssertNil(harness.board.data(forType: .html))

        // With forcePlainText disabled, secure clipboard paste keeps RTF and HTML payloads.
        store.setPolicy(AppInjectionPolicy(backend: .auto, forcePlainText: false), for: bundleID)
        harness.seedUserClipboard()
        var richDone = false
        harness.pipeline.injectSecureClipboardPasteOnMain(
            snippet: snippet,
            clipboardOverride: nil,
            swallowed: .notSwallowed,
            preResolvedText: nil,
            trailingKeys: [],
            snippetLookup: nil,
            focus: .resolved(harness.field),
            replacesSelection: false,
            shouldContinue: { true },
            operationIsCurrent: { true },
            completion: { _ in richDone = true }
        )
        harness.pump(in: self, timeout: 10, "secure paste without forcePlainText") { richDone }

        XCTAssertEqual(harness.board.string(forType: .string), "Hello World")
        XCTAssertNotNil(harness.board.data(forType: .rtf))
        XCTAssertNotNil(harness.board.data(forType: .html))
    }

    // MARK: - Unified deliveryRoute planning and secure paste parity

    func testUnifiedDeliveryRouteMatchesStandardWhenNotUnderSecureInputAndForcesClipboardUnderSecureInput() {
        let cursor = "com.todesktop.230313mzl4w4u92"
        let vscode = "com.microsoft.VSCode"
        let notes = "com.apple.Notes"
        let terminal = "com.googlecode.iterm2"

        let matrix: [(bundleID: String?, text: String, shellLike: Bool, isRichPaste: Bool, policy: InjectionBackendMode, expected: InjectionPlanner.AfterEraseInsert)] = [
            (cursor, "hello", false, false, .auto, .unicode),
            (vscode, "fn()", false, false, .auto, .unicode),
            (notes, "hello", false, false, .auto, .clipboard),
            (notes, "hello", false, false, .unicode, .unicode),
            (cursor, "hello", false, false, .clipboard, .clipboard),
            (terminal, "ls\n", true, false, .auto, .clipboard),
            (terminal, "ls\n", true, false, .unicode, .unicode),
            (cursor, "rich", false, true, .auto, .clipboard),
            (notes, "rich", false, true, .unicode, .clipboard),
            (cursor, "a\u{0008}", false, false, .auto, .clipboard),
            (notes, "a\u{0008}", false, false, .unicode, .clipboard)
        ]

        for entry in matrix {
            let standard = InjectionPlanner.insertAfterErase(
                bundleID: entry.bundleID,
                text: entry.text,
                shellLike: entry.shellLike,
                isRichPaste: entry.isRichPaste,
                policy: entry.policy
            )
            let unified = InjectionPlanner.deliveryRoute(
                bundleID: entry.bundleID,
                text: entry.text,
                shellLike: entry.shellLike,
                isRichPaste: entry.isRichPaste,
                underSecureInput: false,
                policy: entry.policy
            )
            XCTAssertEqual(standard, entry.expected)
            XCTAssertEqual(unified.backend, standard)
            XCTAssertTrue(unified.allowsCursorPlacement)

            let underSI = InjectionPlanner.deliveryRoute(
                bundleID: entry.bundleID,
                text: entry.text,
                shellLike: entry.shellLike,
                isRichPaste: entry.isRichPaste,
                underSecureInput: true,
                policy: entry.policy
            )
            XCTAssertEqual(
                underSI,
                InjectionPlanner.DeliveryRoute(backend: .clipboard, allowsCursorPlacement: false),
                "Secure Input must force clipboard paste and disable cursor placement"
            )
        }

        XCTAssertEqual(
            InjectionPlanner.deliveryRoute(bundleID: cursor, text: "", underSecureInput: false, policy: .unicode),
            InjectionPlanner.DeliveryRoute(backend: .nothing, allowsCursorPlacement: false)
        )
        XCTAssertEqual(
            InjectionPlanner.deliveryRoute(bundleID: cursor, text: "", underSecureInput: true, policy: .unicode),
            InjectionPlanner.DeliveryRoute(backend: .nothing, allowsCursorPlacement: false)
        )
    }

    func testSecureClipboardPasteHonorsSwallowsSyntheticPasteAndPreResolvedCursorOffset() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let harness = try InjectionHarness(policyStore: store)
        harness.frontmostBundleID = "com.todesktop.230313mzl4w4u92"
        harness.landUnicodeKeys = true
        harness.seed("")
        harness.seedUserClipboard("keep-user-clipboard")

        let snippet = SnippetModel(title: "IDE Wrapper", triggerKeyword: "", replacementText: "<div>{{cursor}}</div>")
        var outcome: PermissionCoordinator.InjectOutcome?
        var finished = false
        harness.pipeline.inject(
            snippet: snippet,
            triggerLength: 0,
            swallowed: .notSwallowed,
            erasePlan: .empty,
            preResolvedText: "<div></div>",
            preResolvedCursorOffset: 5,
            secureClipboardPaste: true,
            targetFocus: .resolved(harness.field),
            completion: {
                outcome = $0
                finished = true
            }
        )
        harness.pump(in: self, timeout: 10, "secure paste in Cursor uses unicode and cursor offset") { finished }

        XCTAssertEqual(outcome, .postedUnverified)
        XCTAssertEqual(harness.chords, 0, "Cursor swallows synthetic Cmd+V and must take the Unicode path")
        XCTAssertEqual(harness.page.value(of: harness.field), "<div></div>")
        XCTAssertEqual(
            harness.log.filter { $0 == .key(kVK_LeftArrow) }.count,
            6,
            "preResolvedCursorOffset (5) must move left past '</div>' (6 chars)"
        )
        XCTAssertEqual(harness.board.string(forType: .string), "keep-user-clipboard")
    }

    func testSecureClipboardPasteHonorsPerAppUnicodePolicyAndCursorOffset() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let harness = try InjectionHarness(policyStore: store)
        let bundleID = try XCTUnwrap(harness.frontmostBundleID)
        store.setPolicy(AppInjectionPolicy(backend: .unicode), for: bundleID)
        harness.landUnicodeKeys = true
        harness.seed("")
        harness.seedUserClipboard("keep-user-clipboard")

        let snippet = SnippetModel(title: "Unicode Policy", triggerKeyword: "", replacementText: "hello {{cursor}}world")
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
        harness.pump(in: self, timeout: 10, "secure paste honors per-app .unicode policy") { finished }

        XCTAssertEqual(outcome, .postedUnverified)
        XCTAssertEqual(harness.chords, 0, "explicit .unicode policy must bypass clipboard paste")
        XCTAssertEqual(harness.page.value(of: harness.field), "hello world")
        XCTAssertEqual(
            harness.log.filter { $0 == .key(kVK_LeftArrow) }.count,
            5,
            "preResolvedCursorOffset (6) must move left past 'world' (5 chars)"
        )
        XCTAssertEqual(harness.board.string(forType: .string), "keep-user-clipboard")
    }

    func testSecureClipboardPasteForcesClipboardAndSkipsCursorUnderSecureInput() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let harness = try InjectionHarness(secureInput: true, policyStore: store)
        harness.frontmostBundleID = "com.todesktop.230313mzl4w4u92"
        store.setPolicy(AppInjectionPolicy(backend: .unicode), for: "com.todesktop.230313mzl4w4u92")
        harness.landUnicodeKeys = true
        harness.seed("")
        harness.seedUserClipboard("keep-user-clipboard")

        let snippet = SnippetModel(title: "Secret", triggerKeyword: "", replacementText: "s3cr3t")
        var finished = false
        harness.pipeline.injectSecureClipboardPasteOnMain(
            snippet: snippet,
            clipboardOverride: nil,
            swallowed: .notSwallowed,
            preResolvedText: "s3cr3t",
            preResolvedCursorOffset: 2,
            trailingKeys: [],
            snippetLookup: nil,
            focus: .resolved(harness.field),
            replacesSelection: false,
            shouldContinue: { true },
            operationIsCurrent: { true },
            completion: { _ in finished = true }
        )
        harness.pump(in: self, timeout: 10, "secure paste under Secure Input forces clipboard") { finished }

        XCTAssertEqual(harness.chords, 1, "Secure Input must force clipboard paste even in Cursor with .unicode policy")
        XCTAssertEqual(
            harness.log.filter { $0 == .key(kVK_LeftArrow) }.count,
            0,
            "Secure Input must not post synthetic cursor arrow keys"
        )
        XCTAssertEqual(harness.page.value(of: harness.field), "s3cr3t")
    }

    /// A secure clipboard paste the field cannot read back (`.unavailable`, not Secure Input) is
    /// unverified: the caret move and the trailing `%key:`s obey the app's post-paste action mode,
    /// exactly as they do after an unverified paste on the ordinary path. `.disabled` (the default)
    /// presses nothing, `.cursorOnly` places the caret only, `.cursorAndTrailingKeys` does both.
    func testUnverifiedSecureClipboardPasteHonorsPostPasteActionMode() throws {
        let cases: [(mode: PostPasteActionMode, arrows: Int, tabs: Int)] = [
            (.disabled, 0, 0),
            (.cursorOnly, 5, 0),
            (.cursorAndTrailingKeys, 5, 1)
        ]
        for entry in cases {
            let (dir, store) = try makeTempStore()
            defer { try? FileManager.default.removeItem(at: dir) }

            let harness = try InjectionHarness(policyStore: store)
            let bundleID = try XCTUnwrap(harness.frontmostBundleID)
            store.setPolicy(AppInjectionPolicy(backend: .clipboard, postPasteActions: entry.mode), for: bundleID)
            harness.seed("")
            harness.page.unreadable.insert(harness.page.key(harness.field))

            let snippet = SnippetModel(title: "Unverified", triggerKeyword: "", replacementText: "hello {{cursor}}world")
            var outcome: PermissionCoordinator.InjectOutcome?
            var finished = false
            harness.pipeline.injectSecureClipboardPasteOnMain(
                snippet: snippet,
                clipboardOverride: nil,
                swallowed: .notSwallowed,
                preResolvedText: "hello world",
                preResolvedCursorOffset: 6,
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
            harness.pump(in: self, timeout: 10, "unverified secure paste (\(entry.mode))") { finished }

            XCTAssertEqual(outcome, .postedUnverified, "mode \(entry.mode)")
            XCTAssertEqual(harness.chords, 1, "mode \(entry.mode): the paste itself is still posted")
            XCTAssertEqual(
                harness.log.filter { $0 == .key(kVK_LeftArrow) }.count,
                entry.arrows,
                "mode \(entry.mode): caret placement after an unverified paste"
            )
            XCTAssertEqual(
                harness.log.filter { $0 == .key(kVK_Tab) }.count,
                entry.tabs,
                "mode \(entry.mode): trailing keys after an unverified paste"
            )
        }
    }

    func testSecureClipboardPasteRoutesVSCodeVariantsViaUnicode() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let vscodeBundles = [
            "com.microsoft.VSCode",
            "com.visualstudio.code.oss"
        ]

        for bundleID in vscodeBundles {
            let harness = try InjectionHarness(policyStore: store)
            harness.frontmostBundleID = bundleID
            harness.landUnicodeKeys = true
            harness.seed("")
            harness.seedUserClipboard("keep-me")

            let snippet = SnippetModel(
                title: "IDE Insert",
                triggerKeyword: "",
                replacementText: "hello IDE"
            )
            var outcome: PermissionCoordinator.InjectOutcome?
            var finished = false
            harness.pipeline.injectSecureClipboardPasteOnMain(
                snippet: snippet,
                clipboardOverride: nil,
                swallowed: .notSwallowed,
                preResolvedText: "hello IDE",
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
            harness.pump(in: self, timeout: 10, "secure unicode paste for \(bundleID)") { finished }

            XCTAssertEqual(outcome, .postedUnverified, "bundle \(bundleID)")
            XCTAssertEqual(harness.chords, 0, "bundle \(bundleID) must use Unicode instead of ⌘V")
            XCTAssertEqual(harness.page.value(of: harness.field), "hello IDE", "bundle \(bundleID)")
            XCTAssertEqual(harness.board.string(forType: .string), "keep-me", "bundle \(bundleID)")
        }
    }

    func testSecureClipboardPasteFallsBackToClipboardWhenUnicodePostingFails() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let harness = try InjectionHarness(policyStore: store)
        harness.frontmostBundleID = "com.todesktop.230313mzl4w4u92"
        harness.landUnicodeKeys = true
        harness.failTheNextPost = true
        harness.seed("")
        harness.seedUserClipboard("keep-me")

        let snippet = SnippetModel(
            title: "Fallback Insert",
            triggerKeyword: "",
            replacementText: "fallback text"
        )
        var outcome: PermissionCoordinator.InjectOutcome?
        var finished = false
        harness.pipeline.injectSecureClipboardPasteOnMain(
            snippet: snippet,
            clipboardOverride: nil,
            swallowed: .notSwallowed,
            preResolvedText: "fallback text",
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
        harness.pump(in: self, timeout: 10, "secure unicode failure fallback") { finished }

        XCTAssertEqual(outcome, .postedUnverified)
        XCTAssertEqual(harness.chords, 1, "when Unicode posting fails, secure delivery must fall back to clipboard")
        XCTAssertEqual(harness.page.value(of: harness.field), "fallback text")
    }

    func testSecureClipboardPasteKeepsClipboardForRichContentInCursor() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let richHarness = try InjectionHarness(policyStore: store)
        richHarness.frontmostBundleID = "com.todesktop.230313mzl4w4u92"
        richHarness.landUnicodeKeys = true
        richHarness.seed("")
        richHarness.seedUserClipboard("keep-me")

        let richSnippet = SnippetModel(
            title: "Rich Markdown",
            triggerKeyword: "",
            replacementText: "**Hello** World",
            isPlainText: false,
            contentFormat: .markdown
        )
        var richDone = false
        richHarness.pipeline.injectSecureClipboardPasteOnMain(
            snippet: richSnippet,
            clipboardOverride: nil,
            swallowed: .notSwallowed,
            preResolvedText: nil,
            trailingKeys: [],
            snippetLookup: nil,
            focus: .resolved(richHarness.field),
            replacesSelection: false,
            shouldContinue: { true },
            operationIsCurrent: { true },
            completion: { _ in richDone = true }
        )
        richHarness.pump(in: self, timeout: 10, "rich markdown secure clipboard paste") { richDone }

        XCTAssertEqual(richHarness.chords, 1, "non-empty richRepresentations must stay on clipboard paste")
        XCTAssertNotNil(richHarness.board.data(forType: .rtf))
        XCTAssertNotNil(richHarness.board.data(forType: .html))
    }

    func testSecureClipboardPasteDeliveredPlacesCursorBeforeTrailingKeys() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let snippet = SnippetModel(
            title: "Cursor Snippet",
            triggerKeyword: "",
            replacementText: "Hello {{cursor}}World"
        )
        let replaceHarness = try InjectionHarness(policyStore: store)
        replaceHarness.frontmostBundleID = "com.apple.TextEdit"
        replaceHarness.seed("old", caret: 0, selection: 3)
        replaceHarness.seedUserClipboard("keep-me")

        var replaceOutcome: PermissionCoordinator.InjectOutcome?
        var replaceDone = false
        replaceHarness.pipeline.injectSecureClipboardPasteOnMain(
            snippet: snippet,
            clipboardOverride: nil,
            swallowed: .notSwallowed,
            preResolvedText: "Hello World",
            preResolvedCursorOffset: 6,
            trailingKeys: ["tab"],
            snippetLookup: nil,
            focus: .resolved(replaceHarness.field),
            replacesSelection: true,
            shouldContinue: { true },
            operationIsCurrent: { true },
            completion: {
                replaceOutcome = $0
                replaceDone = true
            }
        )
        replaceHarness.pump(in: self, timeout: 10, "secure clipboard delivered cursor placement") { replaceDone }

        XCTAssertEqual(replaceOutcome, .succeeded)
        XCTAssertEqual(replaceHarness.chords, 1)
        XCTAssertEqual(replaceHarness.page.value(of: replaceHarness.field), "Hello World")
        XCTAssertEqual(
            replaceHarness.log.filter { $0 == .key(kVK_LeftArrow) }.count,
            5,
            "Delivered clipboard secure delivery must move caret left past 'World'"
        )
        let replaceLastArrow = try XCTUnwrap(replaceHarness.log.lastIndex(of: .key(kVK_LeftArrow)))
        let replaceTab = try XCTUnwrap(replaceHarness.log.firstIndex(of: .key(kVK_Tab)))
        XCTAssertLessThan(replaceLastArrow, replaceTab, "cursor positioning must run before trailing keys")
    }

    // MARK: - Zero-erase image snippet routing

    func testZeroEraseImageSnippetRoutesThroughStandardImageInjectWhenSecureInputIsOff() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        for secureClipboardPaste in [false, true] {
            let harness = try InjectionHarness(secureInput: false, policyStore: store)
            let storedName = try harness.imageStore.save(data: TestPNG.makePNGData(), preferredExtension: "png")
            let snippet = SnippetModel(
                title: "Search Image",
                triggerKeyword: "",
                replacementText: "",
                imagePath: storedName
            )
            harness.seed("")
            harness.seedUserClipboard("keep-me")

            var outcome: PermissionCoordinator.InjectOutcome?
            var finished = false
            harness.pipeline.inject(
                snippet: snippet,
                triggerLength: 0,
                swallowed: .notSwallowed,
                erasePlan: .empty,
                secureClipboardPaste: secureClipboardPaste,
                targetFocus: .resolved(harness.field),
                completion: {
                    outcome = $0
                    finished = true
                }
            )
            harness.pump(
                in: self,
                timeout: 10,
                "zero-erase image inject (secureClipboardPaste=\(secureClipboardPaste))"
            ) { finished }

            XCTAssertEqual(
                outcome,
                .postedUnverified,
                "secureClipboardPaste=\(secureClipboardPaste): image snippet must paste via performImageInject"
            )
            XCTAssertEqual(harness.backspaces, 0, "zero-erase image inject must not post backspaces")
            XCTAssertEqual(harness.chords, 1, "zero-erase image inject must post one paste chord")
        }
    }

    func testZeroEraseImageSnippetRefusesWhenSecureInputIsActive() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Standard search path (secureClipboardPaste: false) refuses at the entry gate with Secure Input.
        let standardHarness = try InjectionHarness(secureInput: true, policyStore: store)
        let standardImage = try standardHarness.imageStore.save(data: TestPNG.makePNGData(), preferredExtension: "png")
        let standardSnippet = SnippetModel(
            title: "Secure Input Image",
            triggerKeyword: "",
            replacementText: "",
            imagePath: standardImage
        )
        standardHarness.seed("")

        var standardOutcome: PermissionCoordinator.InjectOutcome?
        var standardFinished = false
        standardHarness.pipeline.inject(
            snippet: standardSnippet,
            triggerLength: 0,
            swallowed: .notSwallowed,
            erasePlan: .empty,
            secureClipboardPaste: false,
            targetFocus: .resolved(standardHarness.field),
            completion: {
                standardOutcome = $0
                standardFinished = true
            }
        )
        standardHarness.pump(in: self, timeout: 10, "zero-erase image under Secure Input") { standardFinished }

        XCTAssertEqual(standardOutcome, .refused("Secure Input is active — expansion blocked"))
        XCTAssertEqual(standardHarness.backspaces, 0)
        XCTAssertEqual(standardHarness.chords, 0)

        // 2. Explicit secure-clipboard call under Secure Input still refuses cleanly in injectSecureClipboardPasteOnMain.
        let explicitHarness = try InjectionHarness(secureInput: true, policyStore: store)
        let explicitImage = try explicitHarness.imageStore.save(data: TestPNG.makePNGData(), preferredExtension: "png")
        let explicitSnippet = SnippetModel(
            title: "Explicit Secure Image",
            triggerKeyword: "",
            replacementText: "",
            imagePath: explicitImage
        )
        explicitHarness.seed("")

        var explicitOutcome: PermissionCoordinator.InjectOutcome?
        var explicitFinished = false
        explicitHarness.pipeline.inject(
            snippet: explicitSnippet,
            triggerLength: 0,
            swallowed: .notSwallowed,
            erasePlan: .empty,
            secureClipboardPaste: true,
            targetFocus: .resolved(explicitHarness.field),
            completion: {
                explicitOutcome = $0
                explicitFinished = true
            }
        )
        explicitHarness.pump(in: self, timeout: 10, "explicit secure-clipboard image under Secure Input") {
            explicitFinished
        }

        XCTAssertEqual(explicitOutcome, .refused("Secure clipboard insertion does not support images"))
        XCTAssertEqual(explicitHarness.backspaces, 0)
        XCTAssertEqual(explicitHarness.chords, 0)
    }

    func testZeroEraseImageSnippetRefusesInTerminalAndForcePlainTextHosts() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Terminal / shell-like host refuses image paste.
        let terminalHarness = try InjectionHarness(secureInput: false, policyStore: store)
        terminalHarness.shellLike = true
        let terminalImage = try terminalHarness.imageStore.save(data: TestPNG.makePNGData(), preferredExtension: "png")
        let terminalSnippet = SnippetModel(
            title: "Terminal Image",
            triggerKeyword: "",
            replacementText: "",
            imagePath: terminalImage
        )
        terminalHarness.seed("")

        var terminalOutcome: PermissionCoordinator.InjectOutcome?
        var terminalFinished = false
        terminalHarness.pipeline.inject(
            snippet: terminalSnippet,
            triggerLength: 0,
            swallowed: .notSwallowed,
            erasePlan: .empty,
            secureClipboardPaste: false,
            targetFocus: .resolved(terminalHarness.field),
            completion: {
                terminalOutcome = $0
                terminalFinished = true
            }
        )
        terminalHarness.pump(in: self, timeout: 10, "zero-erase image in terminal host") { terminalFinished }

        XCTAssertEqual(terminalOutcome, .refused("Image paste unavailable"))
        XCTAssertEqual(terminalHarness.backspaces, 0)
        XCTAssertEqual(terminalHarness.chords, 0)

        // 2. Host with forcePlainText enabled refuses image paste.
        let plainHarness = try InjectionHarness(secureInput: false, policyStore: store)
        let bundleID = try XCTUnwrap(plainHarness.frontmostBundleID)
        store.setPolicy(AppInjectionPolicy(backend: .auto, forcePlainText: true), for: bundleID)
        let plainImage = try plainHarness.imageStore.save(data: TestPNG.makePNGData(), preferredExtension: "png")
        let plainSnippet = SnippetModel(
            title: "Plain-Text Host Image",
            triggerKeyword: "",
            replacementText: "",
            imagePath: plainImage
        )
        plainHarness.seed("")

        var plainOutcome: PermissionCoordinator.InjectOutcome?
        var plainFinished = false
        plainHarness.pipeline.inject(
            snippet: plainSnippet,
            triggerLength: 0,
            swallowed: .notSwallowed,
            erasePlan: .empty,
            secureClipboardPaste: false,
            targetFocus: .resolved(plainHarness.field),
            completion: {
                plainOutcome = $0
                plainFinished = true
            }
        )
        plainHarness.pump(in: self, timeout: 10, "zero-erase image in forcePlainText host") { plainFinished }

        XCTAssertEqual(plainOutcome, .refused("Image paste unavailable"))
        XCTAssertEqual(plainHarness.backspaces, 0)
        XCTAssertEqual(plainHarness.chords, 0)
    }
}
