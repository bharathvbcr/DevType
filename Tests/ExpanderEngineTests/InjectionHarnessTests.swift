import Carbon.HIToolbox
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

/// The shared harness drives the real pipeline end to end, so the behavioural suites built on it
/// are only as good as this baseline: a typed expansion that nothing interferes with erases the
/// trigger with real backspaces, pastes through the broker, and leaves exactly the replacement.
final class InjectionHarnessTests: XCTestCase {

    private func makeTempPolicyStore() throws -> (URL, AppInjectionPolicyStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("InjectionHarnessTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, AppInjectionPolicyStore(fileURL: dir.appendingPathComponent("injection-policies.json")))
    }

    private func runMultiSegment(
        _ harness: InjectionHarness,
        trigger: String,
        segments: [ExpansionSegment]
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

    func testATypedExpansionErasesTheTriggerAndPastesTheResult() throws {
        let harness = try InjectionHarness()
        harness.seedUserClipboard()
        let run = harness.typeExpansion(in: self)

        XCTAssertEqual(run.text, "say: Sincerely, Slim")
        XCTAssertEqual(harness.backspaces, 4, "one delete key per grapheme of the trigger")
        XCTAssertEqual(harness.chords, 1, "\(harness.log)")
        XCTAssertEqual(harness.page.value(of: harness.field), "say: Sincerely, Slim")
        XCTAssertNotNil(run.outcome)
    }

    /// VS Code and Cursor route `.auto` text segments to `.unicode`. Under default
    /// `AppInjectionPolicyStore` settings (global `postPasteActions` defaulting to `.disabled`),
    /// multi-segment snippets with inline `%key:` macros must complete every segment.
    func testAutoUnicodeMultiSegmentCompletesInVSCodeUnderDefaultPolicyStore() throws {
        let (dir, store) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let harness = try InjectionHarness(policyStore: store)
        harness.frontmostBundleID = "com.microsoft.VSCode"
        harness.landUnicodeKeys = true

        let field2Key = harness.page.key(harness.elsewhere)
        harness.page.values[field2Key] = ""
        harness.page.selections[field2Key] = NSRange(location: 0, length: 0)
        harness.page.roles[field2Key] = "AXTextArea"
        harness.onPostedKey = { h, code in
            if code == kVK_Tab { h.page.focused = h.elsewhere }
        }

        let outcome = runMultiSegment(
            harness,
            trigger: ";vsc",
            segments: [.text("first"), .key("tab"), .text("second")]
        )

        XCTAssertEqual(outcome, .postedUnverified)
        XCTAssertEqual(harness.page.value(of: harness.field), "first")
        XCTAssertEqual(harness.page.value(of: harness.elsewhere), "second")
        XCTAssertEqual(harness.chords, 0, "VS Code under .auto should use Unicode typing rather than clipboard")
        XCTAssertTrue(harness.log.contains(.key(kVK_Tab)))
    }

    /// Moving focus between an integrated terminal pane and an editor pane must recompute
    /// `shellLike` from `liveFocus` before each text segment so terminal segments use clipboard
    /// paste and editor segments use the editor backend (`.unicode` in VS Code).
    func testMultiSegmentRecomputesShellLikeAcrossTerminalAndEditorFocusSwitches() throws {
        let (dir, store) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let harness = try InjectionHarness(policyStore: store)
        harness.frontmostBundleID = "com.microsoft.VSCode"
        harness.landUnicodeKeys = true
        harness.seedUserClipboard("keep-user-clipboard")

        let field1Key = harness.page.key(harness.field)
        let field2Key = harness.page.key(harness.elsewhere)
        harness.page.values[field2Key] = ""
        harness.page.selections[field2Key] = NSRange(location: 0, length: 0)
        harness.page.roles[field2Key] = "AXTextArea"

        // Field 1 is an integrated terminal (shell-like); field 2 is a code editor pane (non-shell).
        harness.shellLikeContext = { [weak harness] focus in
            guard let harness, let element = focus.element else { return false }
            return harness.page.key(element) == field1Key
        }
        harness.onPostedKey = { h, code in
            if code == kVK_Tab { h.page.focused = h.elsewhere }
        }

        let outcome = runMultiSegment(
            harness,
            trigger: ";term",
            segments: [.text("npm test"), .key("tab"), .text("editorText")]
        )

        XCTAssertEqual(outcome, .postedUnverified)
        XCTAssertEqual(harness.page.value(of: harness.field), "npm test")
        XCTAssertEqual(harness.page.value(of: harness.elsewhere), "editorText")
        XCTAssertEqual(harness.chords, 1, "only the shell-like terminal segment should paste via clipboard")
        XCTAssertTrue(harness.log.contains(.key(0)), "editor segment should route to Unicode after focus leaves terminal")
    }

    /// Reverse transition: starting in a non-shell editor pane (`.unicode`) and moving into an
    /// integrated terminal pane (`shellLike == true`) must switch segment 2 to clipboard paste.
    func testMultiSegmentRecomputesShellLikeFromEditorToTerminal() throws {
        let (dir, store) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let harness = try InjectionHarness(policyStore: store)
        harness.frontmostBundleID = "com.microsoft.VSCode"
        harness.landUnicodeKeys = true
        harness.seedUserClipboard("keep-user-clipboard")

        let field2Key = harness.page.key(harness.elsewhere)
        harness.page.values[field2Key] = ""
        harness.page.selections[field2Key] = NSRange(location: 0, length: 0)
        harness.page.roles[field2Key] = "AXTextArea"

        harness.shellLikeContext = { [weak harness] focus in
            guard let harness, let element = focus.element else { return false }
            return harness.page.key(element) == field2Key
        }
        harness.onPostedKey = { h, code in
            if code == kVK_Tab { h.page.focused = h.elsewhere }
        }

        let outcome = runMultiSegment(
            harness,
            trigger: ";edit",
            segments: [.text("code"), .key("tab"), .text("ls -la")]
        )

        XCTAssertEqual(outcome, .postedUnverified)
        XCTAssertEqual(harness.page.value(of: harness.field), "code")
        XCTAssertEqual(harness.page.value(of: harness.elsewhere), "ls -la")
        XCTAssertEqual(harness.chords, 1, "terminal segment after Tab must switch to clipboard paste")
    }

    /// Two sequential unverified clipboard segments in one `ClipboardSession` must pace the second
    /// `.supersedesOwnPayload` publication behind the first segment's residency hold and restore
    /// the user's clipboard once after the latest residency deadline expires.
    func testSequentialUnverifiedClipboardSegmentsPacePublicationsAndRestoreOnceAfterLatestResidency() throws {
        let (dir, store) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let harness = try InjectionHarness(policyStore: store)
        let bundleID = "com.electron.pacing-test.\(UUID().uuidString)"
        harness.frontmostBundleID = bundleID
        store.setPolicy(AppInjectionPolicy(backend: .clipboard), for: bundleID)
        let userClipboard = "user-original-clipboard"
        harness.seedUserClipboard(userClipboard)

        let field1Key = harness.page.key(harness.field)
        let field2Key = harness.page.key(harness.elsewhere)
        harness.page.values[field2Key] = ""
        harness.page.selections[field2Key] = NSRange(location: 0, length: 0)
        harness.page.roles[field2Key] = "AXTextArea"
        // Make both fields AX-unreadable so both clipboard segments end `.unavailable` (unverified).
        harness.page.unreadable.insert(field1Key)
        harness.page.unreadable.insert(field2Key)
        harness.onPostedKey = { h, code in
            if code == kVK_Tab { h.page.focused = h.elsewhere }
        }

        let outcome = runMultiSegment(
            harness,
            trigger: ";clip2",
            segments: [.text("SEG-ONE"), .key("tab"), .text("SEG-TWO")]
        )

        XCTAssertEqual(outcome, .postedUnverified)
        XCTAssertEqual(harness.chords, 2)
        XCTAssertEqual(harness.page.value(of: harness.field), "SEG-ONE")
        XCTAssertEqual(harness.page.value(of: harness.elsewhere), "SEG-TWO")

        let firstChordTime = try XCTUnwrap(harness.time(of: .chordDone, last: false))
        let secondChordTime = try XCTUnwrap(harness.time(of: .chordDone, last: true))
        XCTAssertGreaterThanOrEqual(
            secondChordTime - firstChordTime,
            InjectTiming.unverifiedPayloadResidencyFloor - 0.05,
            "second clipboard segment must wait for the first unverified segment's residency hold"
        )
        XCTAssertEqual(harness.board.string(forType: .string), userClipboard,
                       "user clipboard must be restored once endClipboardSession completes")
    }
}
