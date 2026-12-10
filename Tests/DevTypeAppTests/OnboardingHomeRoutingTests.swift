import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class OnboardingHomeRoutingTests: XCTestCase {
    private var previousLanguage: AppLanguage?
    private var tempDirs: [URL] = []

    override func setUp() {
        super.setUp()
        previousLanguage = LocalizationManager.shared.language
    }

    override func tearDown() {
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        }
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeFreshStore() throws -> SnippetStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-routing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return SnippetStore(fileURL: dir.appendingPathComponent("snippets.json"))
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func findTextField(in view: NSView, identifier: String) throws -> NSTextField {
        try XCTUnwrap(
            descendants(of: view)
                .compactMap { $0 as? NSTextField }
                .first { $0.identifier?.rawValue == identifier }
        )
    }

    func testFreshSeededStoreDisplaysHelloAndTdateInTryTypingHintAcrossAllLocales() throws {
        _ = NSApplication.shared
        let store = try makeFreshStore()

        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            let controller = HomeViewController(store: store, engine: EventTapEngine(), resumeTap: {})
            controller.refresh()

            let hint = try findTextField(in: controller.view, identifier: "home.try.hint")
            XCTAssertTrue(
                hint.stringValue.contains(":hello"),
                "\(language.rawValue) fresh-store hint must reference :hello, got: \(hint.stringValue)"
            )
            XCTAssertTrue(
                hint.stringValue.contains(":tdate"),
                "\(language.rawValue) fresh-store hint must reference :tdate, got: \(hint.stringValue)"
            )
            XCTAssertFalse(hint.stringValue.contains(";sig"))
            XCTAssertFalse(hint.stringValue.contains(":test"))
        }
    }

    func testHomeRefreshUpdatesTryTypingHintForCustomAndEmptyLibraries() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let store = try makeFreshStore()
        let controller = HomeViewController(store: store, engine: EventTapEngine(), resumeTap: {})
        _ = controller.view

        // Replace starter snippets with a single custom trigger.
        _ = store.saveGroups([
            SnippetGroup(
                name: "Custom",
                snippets: [
                    SnippetModel(
                        title: "Custom Greeting",
                        triggerKeyword: ":custom",
                        replacementText: "Hello from custom snippet"
                    )
                ]
            )
        ])
        controller.refresh()

        let hint = try findTextField(in: controller.view, identifier: "home.try.hint")
        XCTAssertTrue(hint.stringValue.contains(":custom"))
        XCTAssertFalse(hint.stringValue.contains(":hello"))
        XCTAssertFalse(hint.stringValue.contains(":tdate"))

        // Two custom triggers: both should appear.
        _ = store.saveGroups([
            SnippetGroup(
                name: "Custom",
                snippets: [
                    SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "A"),
                    SnippetModel(title: "Beta", triggerKeyword: ":beta", replacementText: "B")
                ]
            )
        ])
        controller.refresh()
        XCTAssertTrue(hint.stringValue.contains(":alpha"))
        XCTAssertTrue(hint.stringValue.contains(":beta"))

        // Disabled snippets and secret snippets should not be advertised; empty-state hint directs to New Snippet.
        _ = store.saveGroups([
            SnippetGroup(
                name: "Disabled Group",
                enabled: false,
                snippets: [
                    SnippetModel(title: "Hidden", triggerKeyword: ":hidden", replacementText: "Nope")
                ]
            ),
            SnippetGroup(
                name: "Active Group",
                enabled: true,
                snippets: [
                    SnippetModel(title: "Off", triggerKeyword: ":off", replacementText: "Off", enabled: false),
                    SnippetModel(title: "Secret", triggerKeyword: ":sec", replacementText: "", isSecret: true)
                ]
            )
        ])
        controller.refresh()
        XCTAssertEqual(hint.stringValue, LocalizationManager.shared.s("home.try.hint.empty"))
    }

    func testFocusScratchpadMakesScratchFieldFirstResponder() throws {
        _ = NSApplication.shared
        let store = try makeFreshStore()
        let controller = HomeViewController(store: store, engine: EventTapEngine(), resumeTap: {})
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 720, height: 620))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let scratchField = try findTextField(in: controller.view, identifier: "home.try.field")
        controller.focusScratchpad()

        let isFocused = (window.firstResponder === scratchField)
            || (window.firstResponder === scratchField.currentEditor())
        XCTAssertTrue(isFocused, "focusScratchpad() must place keyboard focus inside scratchField")
    }

    func testPreferencesWindowControllerFocusHomeScratchpadFocusesHomeField() throws {
        _ = NSApplication.shared
        let prefs = PreferencesWindowController()
        prefs.show(tab: .home, hotkeyManager: nil)
        defer { prefs.close() }

        prefs.focusHomeScratchpad()
        let window = try XCTUnwrap(prefs.window)
        let contentView = try XCTUnwrap(window.contentView)
        let scratchField = try findTextField(in: contentView, identifier: "home.try.field")

        let isFocused = (window.firstResponder === scratchField)
            || (window.firstResponder === scratchField.currentEditor())
        XCTAssertTrue(isFocused, "PreferencesWindowController.focusHomeScratchpad() must focus Home's scratchField")
    }

    func testOnboardingCompletionRoutesToHomeAfterEndSetupActivation() throws {
        let windowsText = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Windows.swift")
        let openOnboardingBody = try SourceTree.functionBody("func openOnboarding()", in: windowsText)
        let openHomeBody = try SourceTree.functionBody("func openHomeAfterOnboarding()", in: windowsText)

        XCTAssertTrue(
            openOnboardingBody.contains("if ProcessIdentity.isOnboardingCompleted()"),
            "Only completed onboarding (not Skip or red close button) may latch Home presentation"
        )
        let endSetupIndex = try XCTUnwrap(
            openOnboardingBody.range(of: "PermissionRequester.shared.endSetupActivation()")?.lowerBound
        )
        let dispatchHomeIndex = try XCTUnwrap(
            openOnboardingBody.range(of: "self?.openHomeAfterOnboarding()")?.lowerBound
        )
        XCTAssertLessThan(
            endSetupIndex,
            dispatchHomeIndex,
            "Home presentation must be dispatched after endSetupActivation() runs in willCloseNotification"
        )
        XCTAssertTrue(
            openHomeBody.contains("PreferencesWindowController.shared.show(tab: .home, hotkeyManager: hotkeyManager)"),
            "Completed onboarding must open Preferences on PreferencesTab.home"
        )
        XCTAssertTrue(
            openHomeBody.contains("PreferencesWindowController.shared.focusHomeScratchpad()"),
            "Completed onboarding must focus Home's Try Typing scratchpad"
        )
    }

    func testNoLocalizationBundleReferencesStaleSigOrTestLiveTrigger() {
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for (key, value) in table {
                XCTAssertFalse(
                    value.contains(";sig"),
                    "\(language.rawValue) \(key) must not reference unseeded ;sig trigger"
                )
                XCTAssertFalse(
                    value.contains(":test"),
                    "\(language.rawValue) \(key) must not claim :test is a seeded live trigger"
                )
            }
            let pending = table["onboarding.done.body.pending"] ?? ""
            XCTAssertTrue(
                pending.contains(":hello"),
                "\(language.rawValue) onboarding.done.body.pending must cite :hello"
            )
            XCTAssertNotNil(table["home.try.hint"])
            XCTAssertNotNil(table["home.try.hint.single"])
            XCTAssertNotNil(table["home.try.hint.empty"])
        }
    }
}
