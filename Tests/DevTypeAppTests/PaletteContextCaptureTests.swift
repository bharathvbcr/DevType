import AppKit
import XCTest
@testable import ExpanderEngine
@testable import DevTypeAppCore

/// Mapping the captured selection onto the palette's ranking context.
///
/// The read happens once, before the panel takes key — a live re-read would resolve to our own
/// search field. Everything downstream depends on this one reduction being conservative.
final class PaletteContextCaptureTests: XCTestCase {

    private func result(_ text: String) -> SelectionReader.Outcome {
        .selection(SelectionReader.Result(text: text, bundleID: "com.example.app", isWeakAX: false))
    }

    func testRealSelectedTextPromotesTransforms() {
        XCTAssertEqual(
            InlineSearchPanel.context(for: result("rewrite this paragraph")),
            .selection
        )
    }

    /// Whitespace is not a selection worth transforming.
    func testWhitespaceOnlySelectionIsNotASelection() {
        XCTAssertEqual(InlineSearchPanel.context(for: result("   \n\t ")), .none)
        XCTAssertEqual(InlineSearchPanel.context(for: result("")), .none)
    }

    /// Every failure means we do not *know* text is selected. Guessing would put a screenful
    /// of transforms the user cannot run above the rows they can.
    func testEveryReadFailureFallsBackToTheIdleList() {
        let failures: [SelectionReader.Failure] = [
            .accessibilityUntrusted,
            .secureInputActive,
            .concealedSelection,
            .appMuted("com.example.app"),
            .noFocusedElement,
            .selectionAttributeUnsupported,
            .noSourceSelection,
            .emptySelection,
            .selectionTooLarge(999_999)
        ]
        for failure in failures {
            XCTAssertEqual(
                InlineSearchPanel.context(for: .failure(failure)), .none,
                "\(failure.diagnosticLabel) must not be treated as a live selection."
            )
        }
    }

    func testResolvedAIDisabledReasonAppliesBlockAIAndPreservesLocaleReason() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePaletteAIDisabled-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent("app-rules.json"))
        ruleStore.setAIEgressPolicy(.blockAI, for: "com.example.blocked")
        let loc = LocalizationManager.shared
        let expectedBlockMessage = loc.s("ai.error.egressBlocked.appPolicyBlocked")

        XCTAssertEqual(
            InlineSearchController.resolvedAIDisabledReason(
                localeDisabledReason: nil,
                sourceAppBundleID: "com.example.blocked",
                sourcePageHost: nil,
                appRuleStore: ruleStore,
                loc: loc
            ),
            expectedBlockMessage
        )
        XCTAssertEqual(
            InlineSearchController.resolvedAIDisabledReason(
                localeDisabledReason: "Unsupported locale",
                sourceAppBundleID: "com.example.blocked",
                sourcePageHost: nil,
                appRuleStore: ruleStore,
                loc: loc
            ),
            "Unsupported locale",
            "An existing locale disable reason must not be overwritten by Block AI."
        )
        XCTAssertNil(
            InlineSearchController.resolvedAIDisabledReason(
                localeDisabledReason: nil,
                sourceAppBundleID: "com.example.allowed",
                sourcePageHost: nil,
                appRuleStore: ruleStore,
                loc: loc
            )
        )
    }

    /// A Block AI rule for one window leaves the palette's AI on in the app's other windows.
    func testBlockAIWindowRuleDisablesThePaletteOnlyInThatWindow() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePaletteAIWindowRule-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent("app-rules.json"))
        XCTAssertTrue(ruleStore.upsertContextRule(AppContextRule(
            bundleID: "com.apple.Notes",
            windowTitlePattern: "Journal",
            rule: AppRule(aiEgressPolicy: .blockAI)
        )))
        let loc = LocalizationManager.shared
        let blocked = loc.s("ai.error.egressBlocked.appPolicyBlocked")

        func reason(windowTitle: String?) -> String? {
            InlineSearchController.resolvedAIDisabledReason(
                localeDisabledReason: nil,
                sourceAppBundleID: "com.apple.Notes",
                sourcePageHost: nil,
                windowTitle: windowTitle,
                appRuleStore: ruleStore,
                loc: loc
            )
        }
        XCTAssertNil(reason(windowTitle: "Groceries"))
        XCTAssertEqual(reason(windowTitle: "Journal"), blocked)
        XCTAssertEqual(reason(windowTitle: nil), blocked, "An unread title still fails closed.")
    }

    @MainActor
    func testBlockAIAppDisablesModelBackedAIRowsAndSkipsRoutingAndLappi() throws {
        _ = NSApplication.shared
        let savedAI = AIPreferences.isEnabled
        let savedRouting = AIPreferences.isSemanticRoutingEnabled
        AIPreferences.isEnabled = true
        AIPreferences.isSemanticRoutingEnabled = true
        defer {
            AIPreferences.isEnabled = savedAI
            AIPreferences.isSemanticRoutingEnabled = savedRouting
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePaletteBlockAI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let snippetFile = dir.appendingPathComponent("library.json")
        let snippet = SnippetModel(title: "Signature", triggerKeyword: ";sig", replacementText: "Best regards")
        try JSONEncoder().encode(
            SnippetDocument(groups: [SnippetGroup(name: "General", snippets: [snippet])])
        ).write(to: snippetFile)
        let snippetStore = SnippetStore(fileURL: snippetFile)

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent("app-rules.json"))
        ruleStore.setAIEgressPolicy(.blockAI, for: "com.example.blocked")

        let lappiStoreDir = dir.appendingPathComponent("Lappi/heldout/caller-records", isDirectory: true)
        let writer = LappiRecordWriter(root: lappiStoreDir)
        let box = PaletteRoutingProbeBox()
        let lappi = LappiPaletteRouting(environment: .init(
            client: {
                box.markLappiClientAccessed()
                return nil
            },
            writer: writer,
            askEnabled: { true },
            collectionAllowed: { true },
            isSecureContext: { false },
            isAppPolicyBlocked: { true }
        ))

        let controller = InlineSearchController(
            store: snippetStore,
            loc: .shared,
            mode: .insert,
            context: .selection,
            sourceAppBundleID: "com.example.blocked",
            isSourceFocusSecure: false,
            appRuleStore: ruleStore,
            lappi: lappi,
            routingEngineProvider: { _ in
                { _ in
                    box.markEngineCalled()
                    return "2026-09-22"
                }
            },
            onPick: { _ in },
            onCancel: {}
        )
        controller.routingDebounceNanosecondsForTesting = 0
        controller.loadView()
        controller.viewDidAppear()

        let expectedBlockMessage = LocalizationManager.shared.s("ai.error.egressBlocked.appPolicyBlocked")
        if AILocaleSupport.disabledReason(loc: .shared) == nil {
            XCTAssertEqual(controller.aiDisabledReasonForTesting, expectedBlockMessage)
            let runtime = PaletteRuntimeContext(
                context: .selection,
                aiDisabledReason: controller.aiDisabledReasonForTesting
            )
            XCTAssertEqual(
                CommandPaletteCatalog.availability(for: .ai(.proofread), runtime: runtime, loc: .shared),
                .disabled(reason: expectedBlockMessage)
            )
            XCTAssertEqual(
                CommandPaletteCatalog.availability(
                    for: .aiCustom(instructions: "shorten"),
                    runtime: runtime,
                    loc: .shared
                ),
                .disabled(reason: expectedBlockMessage)
            )
            XCTAssertEqual(
                CommandPaletteCatalog.availability(for: .date(.iso), runtime: runtime, loc: .shared),
                .available
            )
            XCTAssertEqual(
                CommandPaletteCatalog.availability(for: .textOp(.upper), runtime: runtime, loc: .shared),
                .available
            )
        }

        controller.searchField.stringValue = "date three weeks out"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertNil(controller.routingTaskForTesting, "Block AI app must short-circuit scheduleRouting.")
        controller.cancel()
        lappi.waitUntilIdle()

        XCTAssertFalse(box.engineCalled)
        XCTAssertFalse(box.lappiClientAccessed)
        XCTAssertEqual(writer.stats, LappiRecordWriter.Stats())
    }

    @MainActor
    func testPreOpenSecureFocusSkipsRoutingAndLappiEvenWhenAppIsAllowed() throws {
        _ = NSApplication.shared
        let savedAI = AIPreferences.isEnabled
        let savedRouting = AIPreferences.isSemanticRoutingEnabled
        AIPreferences.isEnabled = true
        AIPreferences.isSemanticRoutingEnabled = true
        defer {
            AIPreferences.isEnabled = savedAI
            AIPreferences.isSemanticRoutingEnabled = savedRouting
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePaletteSecureFocus-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let snippetFile = dir.appendingPathComponent("library.json")
        try JSONEncoder().encode(SnippetDocument(groups: [SnippetGroup(name: "General")])).write(to: snippetFile)
        let snippetStore = SnippetStore(fileURL: snippetFile)
        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent("app-rules.json"))

        let lappiStoreDir = dir.appendingPathComponent("Lappi/heldout/caller-records", isDirectory: true)
        let writer = LappiRecordWriter(root: lappiStoreDir)
        let box = PaletteRoutingProbeBox()
        let lappi = LappiPaletteRouting(environment: .init(
            client: {
                box.markLappiClientAccessed()
                return nil
            },
            writer: writer,
            askEnabled: { true },
            collectionAllowed: { true },
            isSecureContext: { false },
            wasSourceFocusSecure: true
        ))

        let controller = InlineSearchController(
            store: snippetStore,
            loc: .shared,
            mode: .insert,
            context: .none,
            sourceAppBundleID: "com.example.allowed",
            isSourceFocusSecure: true,
            appRuleStore: ruleStore,
            lappi: lappi,
            routingEngineProvider: { _ in
                { _ in
                    box.markEngineCalled()
                    return "2026-09-22"
                }
            },
            onPick: { _ in },
            onCancel: {}
        )
        controller.routingDebounceNanosecondsForTesting = 0
        controller.loadView()
        controller.viewDidAppear()

        controller.searchField.stringValue = "date three weeks out"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertNil(controller.routingTaskForTesting, "Secure source focus must short-circuit scheduleRouting.")
        controller.cancel()
        lappi.waitUntilIdle()

        XCTAssertFalse(box.engineCalled)
        XCTAssertFalse(box.lappiClientAccessed)
        XCTAssertEqual(writer.stats, LappiRecordWriter.Stats())
    }

    @MainActor
    func testAllowedNonSecureAppStillRunsRoutingAndLappi() async throws {
        _ = NSApplication.shared
        let savedAI = AIPreferences.isEnabled
        let savedRouting = AIPreferences.isSemanticRoutingEnabled
        AIPreferences.isEnabled = true
        AIPreferences.isSemanticRoutingEnabled = true
        defer {
            AIPreferences.isEnabled = savedAI
            AIPreferences.isSemanticRoutingEnabled = savedRouting
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePaletteAllowedRouting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let snippetFile = dir.appendingPathComponent("library.json")
        try JSONEncoder().encode(SnippetDocument(groups: [SnippetGroup(name: "General")])).write(to: snippetFile)
        let snippetStore = SnippetStore(fileURL: snippetFile)
        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent("app-rules.json"))

        let lappiStoreDir = dir.appendingPathComponent("Lappi/heldout/caller-records", isDirectory: true)
        let writer = LappiRecordWriter(root: lappiStoreDir)
        let box = PaletteRoutingProbeBox()
        let lappi = LappiPaletteRouting(environment: .init(
            client: {
                box.markLappiClientAccessed()
                return nil
            },
            writer: writer,
            askEnabled: { true },
            collectionAllowed: { true },
            isSecureContext: { false }
        ))

        let controller = InlineSearchController(
            store: snippetStore,
            loc: .shared,
            mode: .insert,
            context: .none,
            sourceAppBundleID: "com.example.notes",
            isSourceFocusSecure: false,
            appRuleStore: ruleStore,
            lappi: lappi,
            routingEngineProvider: { onToolCalled in
                { _ in
                    onToolCalled("resolveDate")
                    box.markEngineCalled()
                    return "2026-09-22"
                }
            },
            onPick: { _ in },
            onCancel: {}
        )
        controller.routingDebounceNanosecondsForTesting = 0
        controller.loadView()
        controller.viewDidAppear()

        controller.searchField.stringValue = "date three weeks out"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        let task = try XCTUnwrap(controller.routingTaskForTesting)
        await task.value
        controller.cancel()
        lappi.waitUntilIdle()

        XCTAssertTrue(box.engineCalled)
        XCTAssertTrue(box.lappiClientAccessed)
        XCTAssertEqual(writer.stats.written, 2, "Expected decision and cancel outcome records.")
    }
}

private final class PaletteRoutingProbeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var didCallEngine = false
    private var didAccessLappiClient = false

    func markEngineCalled() {
        lock.lock()
        didCallEngine = true
        lock.unlock()
    }

    func markLappiClientAccessed() {
        lock.lock()
        didAccessLappiClient = true
        lock.unlock()
    }

    var engineCalled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didCallEngine
    }

    var lappiClientAccessed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didAccessLappiClient
    }
}
