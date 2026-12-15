import AppKit
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import ExpanderEngine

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
}
