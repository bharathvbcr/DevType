import XCTest
@testable import ExpanderEngine

final class OnboardingChecklistStoreTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var center: NotificationCenter!
    private var store: OnboardingChecklistStore!

    override func setUp() {
        super.setUp()
        suiteName = "com.devtype.tests.checklist.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        center = NotificationCenter()
        store = OnboardingChecklistStore(defaults: defaults, notificationCenter: center)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        store = nil
        center = nil
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testInitialStateIsUndismissedWithZeroCompletedMilestones() {
        XCTAssertEqual(OnboardingChecklistStore.totalMilestoneCount, 5)
        XCTAssertTrue(store.shouldShowChecklist)
        XCTAssertFalse(store.isDismissed)
        XCTAssertFalse(store.isLiveExpansionCompleted)
        XCTAssertFalse(store.isLiveExpansionCompletedInSetup)
        XCTAssertFalse(store.isCustomSnippetCreated)
        XCTAssertFalse(store.isSearchPaletteOpened)
        XCTAssertFalse(store.isAITransformCompleted)
        XCTAssertFalse(store.isAITransformCompletedInSetup)
        XCTAssertFalse(store.isSecretVaultConfigured)
        XCTAssertFalse(store.isSecretVaultConfiguredInSetup)
        XCTAssertEqual(store.completedCount, 0)
    }

    func testMilestonesAndDismissalPersistAcrossStoreInstances() {
        var notifications = 0
        let token = center.addObserver(
            forName: OnboardingChecklistStore.didChangeNotification,
            object: store,
            queue: nil
        ) { _ in
            notifications += 1
        }
        defer { center.removeObserver(token) }

        store.markLiveExpansionCompleted(inSetup: true)
        store.markLiveExpansionCompleted(inSetup: true) // idempotent
        store.markCustomSnippetCreated()
        store.markSearchPaletteOpened()
        store.markAITransformCompleted(inSetup: true)
        store.markAITransformCompleted(inSetup: true) // idempotent
        store.markSecretVaultConfigured(inSetup: true)
        store.markSecretVaultConfigured(inSetup: true) // idempotent
        store.dismiss()

        XCTAssertEqual(notifications, 6)

        let reloaded = OnboardingChecklistStore(defaults: defaults, notificationCenter: center)
        XCTAssertTrue(reloaded.isLiveExpansionCompleted)
        XCTAssertTrue(reloaded.isLiveExpansionCompletedInSetup)
        XCTAssertTrue(reloaded.isCustomSnippetCreated)
        XCTAssertTrue(reloaded.isSearchPaletteOpened)
        XCTAssertTrue(reloaded.isAITransformCompleted)
        XCTAssertTrue(reloaded.isAITransformCompletedInSetup)
        XCTAssertTrue(reloaded.isSecretVaultConfigured)
        XCTAssertTrue(reloaded.isSecretVaultConfiguredInSetup)
        XCTAssertEqual(reloaded.completedCount, OnboardingChecklistStore.totalMilestoneCount)
        XCTAssertTrue(reloaded.isDismissed)
        XCTAssertFalse(reloaded.shouldShowChecklist)

        reloaded.reset()
        XCTAssertEqual(reloaded.completedCount, 0)
        XCTAssertFalse(reloaded.isAITransformCompleted)
        XCTAssertFalse(reloaded.isAITransformCompletedInSetup)
        XCTAssertFalse(reloaded.isSecretVaultConfigured)
        XCTAssertFalse(reloaded.isSecretVaultConfiguredInSetup)
        XCTAssertTrue(reloaded.shouldShowChecklist)
    }

    func testStarterTriggersSelectsPreferredSeededOrderAndFiltersDisabledAndSecrets() {
        let snippets = [
            SnippetModel(title: "Secret", triggerKeyword: ":sec", replacementText: "", isSecret: true),
            SnippetModel(title: "Disabled", triggerKeyword: ":hello", replacementText: "Off", enabled: false),
            SnippetModel(title: "Email", triggerKeyword: ":eml", replacementText: "user@devtype.app"),
            SnippetModel(title: "Function", triggerKeyword: ":func", replacementText: "func () {}"),
            SnippetModel(title: "Custom", triggerKeyword: ":custom", replacementText: "Custom text"),
            SnippetModel(title: "Date", triggerKeyword: ":tdate", replacementText: "{{date:yyyy-MM-dd}}"),
            SnippetModel(title: "Greeting", triggerKeyword: ":hello", replacementText: "Hello!"),
            SnippetModel(title: "Extra", triggerKeyword: ":extra", replacementText: "Extra text")
        ]

        let selected = StarterTriggers.select(from: snippets, limit: 4)
        XCTAssertEqual(selected.map(\.triggerKeyword), [":hello", ":tdate", ":eml", ":func"])
    }

    func testStarterTriggersFallsBackToUserSnippetsWhenDefaultsRemoved() {
        let snippets = [
            SnippetModel(title: "Address", triggerKeyword: ":addr", replacementText: "123 Main St"),
            SnippetModel(title: "Phone", triggerKeyword: ":tel", replacementText: "555-0100")
        ]

        let selected = StarterTriggers.select(from: snippets, limit: 4)
        XCTAssertEqual(selected.map(\.triggerKeyword), [":addr", ":tel"])
        XCTAssertEqual(StarterTriggers.firstTrigger(from: snippets), ":addr")
    }

    func testPreferredLabSnippetUsesLiveStoreTriggerInsteadOfTest() {
        let defaults = SnippetStore.shared.defaultSnippets()
        let picked = StarterTriggers.preferredLabSnippet(from: defaults, defaults: defaults)
        XCTAssertEqual(picked.triggerKeyword, ":hello")
        XCTAssertNotEqual(picked.triggerKeyword, ":test")
    }

    func testNoLocalizationTableReferencesBrokenSeedTriggers() {
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for (key, value) in table {
                XCTAssertFalse(
                    value.contains(";sig"),
                    "[\(language.rawValue)] key \"\(key)\" must not reference unseeded ;sig trigger"
                )
                XCTAssertFalse(
                    value.contains(":test"),
                    "[\(language.rawValue)] key \"\(key)\" must not claim :test is a seeded live trigger"
                )
            }
        }
    }
}
