import AppKit
import XCTest
@testable import ExpanderEngine
@testable import DevTypeAppCore

/// UI & monitor coverage for advisory `.backupFailed` warnings (`.savedWithoutBackup`)
/// and localization of new backup / orphan cleanup strings.
final class LibraryHealthBackupWarningTests: XCTestCase {

    private struct ShownAlert {
        let title: String
        let message: String
        let buttons: [String]
    }

    private var root: URL!
    private var support: URL!
    private var file: URL!
    private var defaultsSuite: String!
    private var defaults: UserDefaults!
    private let loc = LocalizationManager.shared

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("devtype-backup-warning-ui-\(UUID().uuidString)", isDirectory: true)
        support = root.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        file = support.appendingPathComponent("snippets.json")
        defaultsSuite = "devtype.backup.warning.ui.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
    }

    override func tearDownWithError() throws {
        DevTypeAlert.presenterOverride = nil
        defaults.removePersistentDomain(forName: defaultsSuite)
        if let walker = FileManager.default.enumerator(atPath: root.path) {
            for case let relative as String in walker {
                try? FilePermissions.setPOSIX(root.appendingPathComponent(relative), 0o700)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }

    private func makeStore() -> SnippetStore {
        SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: support,
            watcherFactory: { _ in nil }
        )
    }

    private func groups(_ trigger: String) -> [SnippetGroup] {
        [SnippetGroup(name: "G", snippets: [
            SnippetModel(title: trigger, triggerKeyword: trigger, replacementText: "body-\(trigger)")
        ])]
    }

    func testSavedWithoutBackupSurfacesNonBlockingAdvisoryConditionAndClearsOnDismiss() throws {
        let store = makeStore()
        XCTAssertTrue(store.saveGroups(groups(":a")).didSave)

        let backups = support.appendingPathComponent("Backups", isDirectory: true)
        try? FileManager.default.removeItem(at: backups)
        try Data("not a directory".utf8).write(to: backups)

        let monitor = LibraryHealthMonitor(store: store)
        monitor.start()

        let warned = expectation(description: "monitor publishes advisory .backupFailed")
        let token = monitor.addObserver { condition in
            if case .backupFailed = condition {
                warned.fulfill()
            }
        }
        defer { monitor.removeObserver(token) }

        let outcome = store.saveGroups(groups(":b"))
        guard case .savedWithoutBackup = outcome else {
            return XCTFail("Expected .savedWithoutBackup, got \(outcome)")
        }

        wait(for: [warned], timeout: 2)
        guard case .backupFailed(let reason) = monitor.condition else {
            return XCTFail("Expected .backupFailed condition, got \(String(describing: monitor.condition))")
        }
        XCTAssertFalse(reason.isEmpty)
        XCTAssertFalse(monitor.condition?.isBlocking ?? true)
        XCTAssertEqual(monitor.condition?.bannerText(), loc.s("library.backup.banner"))

        monitor.dismiss()
        XCTAssertNil(monitor.condition)
        XCTAssertNil(store.lastBackupWarning)
    }

    func testPresenterDisplaysBackupFailedAlertWithRevealBackupsButton() {
        let store = makeStore()
        var shown: [ShownAlert] = []
        DevTypeAlert.presenterOverride = { title, message, _, buttons, _, handler in
            shown.append(ShownAlert(title: title, message: message, buttons: buttons))
            handler?(0)
        }

        LibraryHealthPresenter.present(.backupFailed(reason: "disk full"), window: nil, store: store)

        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown[0].title, loc.s("library.backup.title"))
        XCTAssertEqual(shown[0].message, loc.s("library.backup.body", "disk full"))
        XCTAssertEqual(shown[0].buttons, [
            loc.s("common.ok"),
            loc.s("library.backup.retry"),
            loc.s("prefs.snippets.restore.reveal")
        ])
    }

    func testNewBackupAndOrphanStringsResolveInEveryLanguage() {
        let keys = [
            "prefs.snippets.restore.kind.pre-reset",
            "prefs.snippets.restore.kind.pre-replace-import",
            "prefs.snippets.restore.kind.pre-bulk-delete",
            "prefs.snippets.restore.kind.pre-migration",
            "prefs.advanced.orphans.protectedOnly",
            "prefs.advanced.orphans.resultWithProtected",
            "prefs.advanced.orphans.skippedUnreadable",
            "library.backup.banner",
            "library.backup.title",
            "library.backup.body",
            "library.backup.retry",
            "library.conflict.merge",
            "library.diff.conflict.title",
            "library.diff.conflict.subtitle",
            "library.diff.restore.title",
            "library.diff.restore.subtitle",
            "library.diff.restore.selected",
            "library.diff.restore.selected.count",
            "library.diff.restore.full",
            "library.diff.restore.scope.accessibility",
            "library.diff.restore.scope.selected",
            "library.diff.restore.scope.full",
            "library.diff.restore.selectAll",
            "library.diff.restore.clearSelection",
            "library.diff.restore.hiddenSelection.other",
            "library.diff.restore.full.confirm.title",
            "library.diff.restore.full.confirm.message",
            "library.diff.restore.full.confirm.action",
            "library.diff.summary",
            "library.diff.empty",
            "library.diff.filter.all",
            "library.diff.filter.added",
            "library.diff.filter.modified",
            "library.diff.filter.removed",
            "alert.import.backupWarning",
            "activity.library.backupFailed.title",
            "activity.library.backupFailed.details"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                let value = table[key]
                XCTAssertNotNil(value, "\(key) is missing from \(language.rawValue)")
                XCTAssertFalse(value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
                               "\(key) is blank in \(language.rawValue)")
            }
        }
    }
}
