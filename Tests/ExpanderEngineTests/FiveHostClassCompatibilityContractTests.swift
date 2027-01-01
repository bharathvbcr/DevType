import Foundation
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

/// Deterministic five-host-class compatibility contract suite for hosted CI (`macos-15` and
/// `xcode-27`). Exercises AppKit, Safari WebKit, Chromium, Terminal, and IDE / Electron profiles
/// through `InjectionHarness` and `SelectionReader.evaluate` without requiring WindowServer or
/// Accessibility grants.
final class FiveHostClassCompatibilityContractTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeTempPolicyStore() throws -> (URL, AppInjectionPolicyStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FiveHostClassContract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, AppInjectionPolicyStore(fileURL: dir.appendingPathComponent("injection-policies.json")))
    }

    private func evaluateSelection(
        frontmostBundleID: String,
        focusAvailable: Bool = true,
        candidates: [SelectionReader.Candidate] = []
    ) -> SelectionReader.Outcome {
        SelectionReader.evaluate(
            axTrusted: true,
            secureInputActive: false,
            secureFieldFocused: false,
            frontmostBundleID: frontmostBundleID,
            frontmostIsOwnProcess: false,
            focusAvailable: focusAvailable,
            candidates: candidates,
            cached: nil,
            now: now,
            isMuted: { _ in false },
            isWeakAX: { SelectionReader.isWeakAXApp(bundleID: $0) }
        )
    }

    // MARK: - 1. AppKit (NSTextView / NSTextField)

    func testAppKitProfileErasesTriggerPastesAndKeepsStrongAXSelection() throws {
        let (dir, store) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let harness = try InjectionHarness(policyStore: store)
        harness.frontmostBundleID = "com.apple.TextEdit"
        harness.seedUserClipboard("appkit-user-clipboard")

        let run = harness.typeExpansion(
            in: self,
            trigger: ";appkit",
            lead: "Note: ",
            result: "Expanded in AppKit"
        )

        XCTAssertEqual(run.text, "Note: Expanded in AppKit")
        XCTAssertEqual(harness.backspaces, 7)
        XCTAssertEqual(harness.chords, 1)

        XCTAssertFalse(SelectionReader.isWeakAXApp(bundleID: "com.apple.TextEdit"))
        let selectionOutcome = evaluateSelection(
            frontmostBundleID: "com.apple.TextEdit",
            candidates: [
                SelectionReader.Candidate(
                    text: "Expanded in AppKit",
                    isOwnProcess: false,
                    bundleID: "com.apple.TextEdit",
                    via: .selectedText
                )
            ]
        )
        let selection = try XCTUnwrap(selectionOutcome.result)
        XCTAssertEqual(selection.text, "Expanded in AppKit")
        XCTAssertFalse(selection.isWeakAX)
    }

    // MARK: - 2. Safari WebKit

    func testSafariWebKitProfileDeliversExpansionAndFlagsWeakAXSelection() throws {
        let (dir, store) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let harness = try InjectionHarness(policyStore: store)
        harness.frontmostBundleID = "com.apple.Safari"
        harness.page.attributes[harness.page.key(harness.field)] = ControlIdentity.Attributes(
            domIdentifier: "dth-plain"
        )
        harness.seedUserClipboard("safari-user-clipboard")

        let run = harness.typeExpansion(
            in: self,
            trigger: ";saf",
            lead: "",
            result: "Expanded in Safari WebKit"
        )

        XCTAssertEqual(run.text, "Expanded in Safari WebKit")
        XCTAssertEqual(harness.backspaces, 4)
        XCTAssertEqual(harness.chords, 1)

        XCTAssertTrue(SelectionReader.isWeakAXApp(bundleID: "com.apple.Safari"))
        let selectionOutcome = evaluateSelection(
            frontmostBundleID: "com.apple.Safari",
            candidates: [
                SelectionReader.Candidate(
                    text: "Expanded in Safari WebKit",
                    isOwnProcess: false,
                    bundleID: "com.apple.Safari",
                    via: .textMarker
                )
            ]
        )
        let selection = try XCTUnwrap(selectionOutcome.result)
        XCTAssertEqual(selection.text, "Expanded in Safari WebKit")
        XCTAssertTrue(selection.isWeakAX)
    }

    // MARK: - 3. Chromium (Chrome / weak-AX false-success)

    func testChromiumProfileDeliversExpansionAndHandlesWeakAXFalseSuccess() throws {
        let (dir, store) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let harness = try InjectionHarness(policyStore: store)
        harness.frontmostBundleID = "com.google.Chrome"
        harness.seedUserClipboard("chrome-user-clipboard")

        let run = harness.typeExpansion(
            in: self,
            trigger: ";chr",
            lead: "Search: ",
            result: "Expanded in Chromium"
        )

        XCTAssertEqual(run.text, "Search: Expanded in Chromium")
        XCTAssertEqual(harness.backspaces, 4)
        XCTAssertEqual(harness.chords, 1)

        // Chrome, Slack, and Electron are seeded as weak-AX false-success hosts.
        for weakHost in ["com.google.Chrome", "com.tinyspeck.slackmacgap", "com.microsoft.VSCode"] {
            XCTAssertTrue(
                SelectionReader.isWeakAXApp(bundleID: weakHost),
                "\(weakHost) must be classified as weak-AX false-success"
            )
            let outcome = evaluateSelection(
                frontmostBundleID: weakHost,
                candidates: [
                    SelectionReader.Candidate(
                        text: "selected text",
                        isOwnProcess: false,
                        bundleID: weakHost,
                        via: .textMarker
                    )
                ]
            )
            let result = try XCTUnwrap(outcome.result)
            XCTAssertTrue(result.isWeakAX, "\(weakHost) selection must be tagged isWeakAX")
        }
    }

    // MARK: - 4. Terminal (Terminal.app shell-like & unsupported selection attributes)

    func testTerminalProfileUsesClipboardPasteAndReportsUnsupportedSelectionAttributes() throws {
        let (dir, store) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let harness = try InjectionHarness(policyStore: store)
        harness.frontmostBundleID = "com.apple.Terminal"
        harness.shellLike = true
        harness.landUnicodeKeys = true
        harness.seedUserClipboard("terminal-user-clipboard")

        let run = harness.typeExpansion(
            in: self,
            trigger: ";trm",
            lead: "$ ",
            result: "git status --short"
        )

        XCTAssertEqual(run.text, "$ git status --short")
        XCTAssertEqual(harness.backspaces, 4)
        XCTAssertEqual(harness.chords, 1, "Terminal shell-like context must deliver via clipboard paste")
        XCTAssertTrue(HostCompatibilityRegistry.isTerminalBundleID("com.apple.Terminal"))

        // Terminals expose a focused element without selection attributes.
        let selectionOutcome = evaluateSelection(
            frontmostBundleID: "com.apple.Terminal",
            focusAvailable: true,
            candidates: [
                SelectionReader.Candidate(
                    text: nil,
                    isOwnProcess: false,
                    bundleID: "com.apple.Terminal",
                    via: .unknown,
                    supportsSelectionAttributes: false
                )
            ]
        )
        XCTAssertEqual(selectionOutcome.failure, .selectionAttributeUnsupported)
    }

    // MARK: - 5. IDE / Electron (VS Code unicode routing & missing focused element)

    func testElectronIDEProfileRoutesEditorViaUnicodeAndReportsMissingFocusedElement() throws {
        let (dir, store) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let harness = try InjectionHarness(policyStore: store)
        harness.frontmostBundleID = "com.microsoft.VSCode"
        harness.landUnicodeKeys = true
        harness.seedUserClipboard("vscode-user-clipboard")

        let run = harness.typeExpansion(
            in: self,
            trigger: ";ide",
            lead: "let x = ",
            result: "\"ok\""
        )

        XCTAssertEqual(run.text, "let x = \"ok\"")
        XCTAssertEqual(harness.backspaces, 4)
        XCTAssertEqual(
            harness.chords,
            0,
            "VS Code editor pane under default .auto policy should type via Unicode rather than clipboard"
        )
        XCTAssertTrue(harness.log.contains(.key(0)), "expected Unicode key posting in VS Code editor")
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.microsoft.VSCode"), .electron)

        // Electron/web views frequently fail to publish a focused AX element until AXManualAccessibility wakes.
        let missingFocusOutcome = evaluateSelection(
            frontmostBundleID: "com.microsoft.VSCode",
            focusAvailable: false,
            candidates: []
        )
        XCTAssertEqual(missingFocusOutcome.failure, .noFocusedElement)
    }
}
