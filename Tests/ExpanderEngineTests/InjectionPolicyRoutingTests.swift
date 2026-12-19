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

    func testSecureClipboardPasteRoutesSwallowsSyntheticPasteAppsAndUnicodePolicyViaUnicode() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let customUnicodeBundle = "com.example.UnicodeEditor"
        store.setPolicy(AppInjectionPolicy(backend: .unicode), for: customUnicodeBundle)

        let unicodeBundles = [
            "com.todesktop.230313mzl4w4u92",
            "com.microsoft.VSCode",
            "com.visualstudio.code.oss",
            customUnicodeBundle
        ]

        for bundleID in unicodeBundles {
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
                completion: { outcome = $0; finished = true }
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
            completion: { outcome = $0; finished = true }
        )
        harness.pump(in: self, timeout: 10, "secure unicode failure fallback") { finished }

        XCTAssertEqual(outcome, .postedUnverified)
        XCTAssertEqual(harness.chords, 1, "when Unicode posting fails, secure delivery must fall back to clipboard")
        XCTAssertEqual(harness.page.value(of: harness.field), "fallback text")
    }

    func testSecureClipboardPasteKeepsClipboardUnderSecureInputAndForRichContent() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Secure Input active: must keep clipboard paste and skip cursor arrows even in Cursor.
        let secureHarness = try InjectionHarness(secureInput: true, policyStore: store)
        secureHarness.frontmostBundleID = "com.todesktop.230313mzl4w4u92"
        secureHarness.landUnicodeKeys = true
        secureHarness.seed("")
        secureHarness.seedUserClipboard("keep-me")

        let secretSnippet = SnippetModel(
            title: "Secret",
            triggerKeyword: "",
            replacementText: "s3cr3t"
        )
        var secureDone = false
        secureHarness.pipeline.injectSecureClipboardPasteOnMain(
            snippet: secretSnippet,
            clipboardOverride: nil,
            swallowed: .notSwallowed,
            preResolvedText: "s3cr3t",
            preResolvedCursorOffset: 2,
            trailingKeys: [],
            snippetLookup: nil,
            focus: .resolved(secureHarness.field),
            replacesSelection: false,
            shouldContinue: { true },
            operationIsCurrent: { true },
            completion: { _ in secureDone = true }
        )
        secureHarness.pump(in: self, timeout: 10, "secure input clipboard paste") { secureDone }

        XCTAssertEqual(secureHarness.chords, 1, "Secure Input must keep clipboard paste active")
        XCTAssertEqual(secureHarness.page.value(of: secureHarness.field), "s3cr3t")
        XCTAssertTrue(
            secureHarness.log.filter { $0 == .key(kVK_LeftArrow) }.isEmpty,
            "Secure Input must not post cursor arrows"
        )

        // 2. Non-empty richRepresentations: must keep clipboard paste even in Cursor.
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

    func testSecureDeliveryHonorsPreResolvedCursorOffsetOnUnicodeAndClipboardPaths() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let snippet = SnippetModel(
            title: "Cursor Snippet",
            triggerKeyword: "",
            replacementText: "Hello {{cursor}}World"
        )

        // 1. Unicode secure-delivery path via inject() -> injectOnMain -> injectSecureClipboardPasteOnMain.
        let unicodeHarness = try InjectionHarness(policyStore: store)
        unicodeHarness.frontmostBundleID = "com.todesktop.230313mzl4w4u92"
        unicodeHarness.landUnicodeKeys = true
        unicodeHarness.seed("")
        unicodeHarness.seedUserClipboard("keep-me")

        var unicodeDone = false
        unicodeHarness.pipeline.inject(
            snippet: snippet,
            triggerLength: 0,
            swallowed: .notSwallowed,
            erasePlan: .empty,
            preResolvedText: "Hello World",
            preResolvedCursorOffset: 6,
            trailingKeys: ["tab"],
            secureClipboardPaste: true,
            targetFocus: .resolved(unicodeHarness.field),
            completion: { _ in unicodeDone = true }
        )
        unicodeHarness.pump(in: self, timeout: 10, "secure unicode cursor placement") { unicodeDone }

        XCTAssertEqual(unicodeHarness.chords, 0)
        XCTAssertEqual(unicodeHarness.page.value(of: unicodeHarness.field), "Hello World")
        XCTAssertEqual(
            unicodeHarness.log.filter { $0 == .key(kVK_LeftArrow) }.count,
            5,
            "Unicode secure delivery must move caret left past 'World'"
        )
        let unicodeLastArrow = try XCTUnwrap(unicodeHarness.log.lastIndex(of: .key(kVK_LeftArrow)))
        let unicodeTab = try XCTUnwrap(unicodeHarness.log.firstIndex(of: .key(kVK_Tab)))
        XCTAssertLessThan(unicodeLastArrow, unicodeTab, "cursor positioning must run before trailing keys")

        // 2. Clipboard secure-delivery path with replacesSelection == false (.unavailable completion).
        let clipboardHarness = try InjectionHarness(policyStore: store)
        clipboardHarness.frontmostBundleID = "com.apple.TextEdit"
        clipboardHarness.seed("")
        clipboardHarness.seedUserClipboard("keep-me")

        var clipboardDone = false
        clipboardHarness.pipeline.inject(
            snippet: snippet,
            triggerLength: 0,
            swallowed: .notSwallowed,
            erasePlan: .empty,
            preResolvedText: "Hello World",
            preResolvedCursorOffset: 6,
            secureClipboardPaste: true,
            targetFocus: .resolved(clipboardHarness.field),
            completion: { _ in clipboardDone = true }
        )
        clipboardHarness.pump(in: self, timeout: 10, "secure clipboard cursor placement") { clipboardDone }

        XCTAssertEqual(clipboardHarness.chords, 1)
        XCTAssertEqual(clipboardHarness.page.value(of: clipboardHarness.field), "Hello World")
        XCTAssertEqual(
            clipboardHarness.log.filter { $0 == .key(kVK_LeftArrow) }.count,
            5,
            "Clipboard secure delivery must move caret left past 'World'"
        )

        // 3. Clipboard secure-delivery path with replacesSelection == true (.delivered completion).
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
            completion: { replaceOutcome = $0; replaceDone = true }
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
}
