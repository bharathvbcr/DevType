import AppKit
@testable import DevTypeAppCore
@testable import ExpanderEngine
import XCTest

@MainActor
final class MountHealthAndRecoveryTests: XCTestCase {
    private struct ShownAlert {
        let title: String
        let message: String
        let buttons: [String]
    }

    private var root: URL!
    private var primarySupport: URL!
    private var primaryFile: URL!
    private var defaultsSuite: String!
    private var defaults: UserDefaults!
    private let loc = LocalizationManager.shared

    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-mount-health-\(UUID().uuidString)", isDirectory: true)
        primarySupport = root.appendingPathComponent("PrimarySupport", isDirectory: true)
        try FileManager.default.createDirectory(at: primarySupport, withIntermediateDirectories: true)
        primaryFile = primarySupport.appendingPathComponent("snippets.json")
        defaultsSuite = "devtype.mount.health.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
        LibraryDiffReviewSheet.dismiss()
        BackupRestoreChooserSheet.dismiss()
    }

    override func tearDownWithError() throws {
        LibraryDiffReviewSheet.dismiss()
        BackupRestoreChooserSheet.dismiss()
        DevTypeAlert.presenterOverride = nil
        defaults.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func makePrimaryAndCoordinator() -> (primary: SnippetStore, coordinator: LibraryMountCoordinator) {
        let primary = SnippetStore(
            location: .init(fileURL: primaryFile, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: primarySupport,
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore()),
            secretPurgeEnabled: false
        )
        let registry = MountedLibraryRegistry(fileURL: root.appendingPathComponent("mounted.json"))
        let coordinator = LibraryMountCoordinator(
            registry: registry,
            supportRoot: root.appendingPathComponent("MountSupport", isDirectory: true),
            watcherFactory: { _ in nil }
        )
        primary.attachMountCoordinator(coordinator)
        return (primary, coordinator)
    }

    private func writeJSON(at url: URL, groups: [SnippetGroup]) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONEncoder().encode(SnippetDocument(groups: groups))
        try data.write(to: url, options: .atomic)
    }

    private func createConflictedMount(
        coordinator: LibraryMountCoordinator,
        folderName: String,
        displayName: String,
        accessMode: MountedLibraryAccessMode = .readWrite
    ) throws -> MountedLibraryRecord {
        let jsonURL = root.appendingPathComponent("\(folderName)/team.json")
        let snippetID = UUID()
        let groupID = UUID()
        let local = SnippetGroup(
            id: groupID,
            name: displayName,
            snippets: [SnippetModel(id: snippetID, title: ";t", triggerKeyword: ";t", replacementText: "Local")]
        )
        let remote = SnippetGroup(
            id: groupID,
            name: displayName,
            snippets: [SnippetModel(id: snippetID, title: ";t", triggerKeyword: ";t", replacementText: "Remote")]
        )
        try writeJSON(at: jsonURL, groups: [local])
        let record = try coordinator.mount(url: jsonURL, displayName: displayName, accessMode: accessMode)
        let conflictURL = jsonURL.deletingLastPathComponent()
            .appendingPathComponent("team (MacBook's conflicted copy 2026-12-29).json")
        try writeJSON(at: conflictURL, groups: [remote])
        coordinator.reloadMount(id: record.id)
        return record
    }

    private func collectButtons(in view: NSView) -> [NSButton] {
        var result: [NSButton] = []
        if let button = view as? NSButton {
            result.append(button)
        }
        for subview in view.subviews {
            result.append(contentsOf: collectButtons(in: subview))
        }
        return result
    }

    // MARK: - Monitor & Banner Priority Tests

    func testMonitorPublishesMountedConflictsAndStepsThroughMultipleMounts() throws {
        let (primary, coordinator) = makePrimaryAndCoordinator()
        XCTAssertTrue(primary.saveGroups([SnippetGroup(name: "Personal", snippets: [])]).didSave)

        let monitor = LibraryHealthMonitor(store: primary, mountCoordinator: coordinator)
        monitor.start()
        XCTAssertNil(monitor.condition)

        let first = try createConflictedMount(
            coordinator: coordinator,
            folderName: "TeamA",
            displayName: "Team Alpha"
        )
        monitor.refresh()

        guard case .mountedConflicts(let singleList) = monitor.condition else {
            return XCTFail("Expected .mountedConflicts, got \(String(describing: monitor.condition))")
        }
        XCTAssertEqual(singleList.count, 1)
        XCTAssertEqual(singleList[0].mountID, first.id)
        XCTAssertEqual(singleList[0].displayName, "Team Alpha")
        XCTAssertEqual(singleList[0].versionCount, 1)
        XCTAssertEqual(
            monitor.condition?.bannerText(loc: loc),
            loc.s("library.mountConflict.banner.single", "Team Alpha", 1)
        )

        let second = try createConflictedMount(
            coordinator: coordinator,
            folderName: "TeamB",
            displayName: "Team Beta"
        )
        monitor.refresh()

        guard case .mountedConflicts(let multiList) = monitor.condition else {
            return XCTFail("Expected .mountedConflicts for two mounts")
        }
        XCTAssertEqual(multiList.map(\.mountID), [first.id, second.id])
        XCTAssertEqual(
            monitor.condition?.bannerText(loc: loc),
            loc.s("library.mountConflict.banner.multiple", "Team Alpha", 1)
        )

        // Resolving the first mount steps the monitor to the second mount.
        XCTAssertTrue(coordinator.resolveConflicts(forMountID: first.id, keeping: .local).didAdopt)
        monitor.refresh()
        guard case .mountedConflicts(let remaining) = monitor.condition else {
            return XCTFail("Expected remaining mounted conflict for Team Beta")
        }
        XCTAssertEqual(remaining.map(\.mountID), [second.id])

        // Resolving the second mount clears the condition.
        XCTAssertTrue(coordinator.resolveConflicts(forMountID: second.id, keeping: .local).didAdopt)
        monitor.refresh()
        XCTAssertNil(monitor.condition)
    }

    func testPrimaryBlockingErrorTakesPrecedenceOverMountedConflictAndMountedBeatsAdvisory() throws {
        let (primary, coordinator) = makePrimaryAndCoordinator()
        XCTAssertTrue(primary.saveGroups([SnippetGroup(name: "Personal", snippets: [])]).didSave)

        // Trigger a primary non-blocking backup warning (.savedWithoutBackup).
        let primaryBackups = primarySupport.appendingPathComponent("Backups", isDirectory: true)
        try? FileManager.default.removeItem(at: primaryBackups)
        try Data("blocked".utf8).write(to: primaryBackups)
        let warnOutcome = primary.saveGroups([
            SnippetGroup(name: "Personal", snippets: [
                SnippetModel(title: ";p", triggerKeyword: ";p", replacementText: "P")
            ])
        ])
        guard case .savedWithoutBackup = warnOutcome else {
            return XCTFail("Expected .savedWithoutBackup, got \(warnOutcome)")
        }

        let monitor = LibraryHealthMonitor(store: primary, mountCoordinator: coordinator)
        monitor.start()
        guard case .backupFailed = monitor.condition else {
            return XCTFail("Expected advisory .backupFailed initially")
        }

        // Mounted conflict takes precedence over primary non-blocking backup advisory.
        let mount = try createConflictedMount(
            coordinator: coordinator,
            folderName: "SharedOps",
            displayName: "Ops Team"
        )
        monitor.refresh()
        guard case .mountedConflicts(let mounts) = monitor.condition else {
            return XCTFail("Expected .mountedConflicts to beat advisory .backupFailed")
        }
        XCTAssertEqual(mounts.first?.mountID, mount.id)

        // Primary blocking error (readBlocked) takes precedence over mounted conflict.
        try Data("{ invalid json".utf8).write(to: primaryFile)
        _ = primary.reloadLibraryFromDisk()
        monitor.refresh()
        guard case .readBlocked = monitor.condition else {
            return XCTFail("Expected primary .readBlocked to beat .mountedConflicts, got \(String(describing: monitor.condition))")
        }
    }

    func testBannerViewShowsMountDisplayNameAndResolveActionTitle() {
        let banner = LibraryHealthBannerView(frame: NSRect(x: 0, y: 0, width: 640, height: 40))
        let conflict = LibraryCondition.MountedConflict(
            mountID: UUID(),
            displayName: "Engineering Snippets",
            versionCount: 2,
            isReadOnly: false
        )
        banner.apply(.mountedConflicts([conflict]), onAction: {}, onDismiss: {})

        XCTAssertFalse(banner.isHidden)
        XCTAssertEqual(banner.actionButtonTitleForTesting, loc.s("library.banner.resolve"))
        XCTAssertTrue(banner.bannerAnnouncementText?.contains("Engineering Snippets") == true)
    }

    func testPresenterPromptsToSwitchReadOnlyMountBeforeResolving() throws {
        let (_, coordinator) = makePrimaryAndCoordinator()
        let record = try createConflictedMount(
            coordinator: coordinator,
            folderName: "ReadOnlyOps",
            displayName: "ReadOnly Ops",
            accessMode: .readOnly
        )

        var shown: [ShownAlert] = []
        DevTypeAlert.presenterOverride = { title, message, _, buttons, _, handler in
            shown.append(ShownAlert(title: title, message: message, buttons: buttons))
            // Cancel on prompt so accessMode stays read-only.
            handler?(1)
        }

        LibraryHealthPresenter.presentMountedConflicts(
            mountID: record.id,
            displayName: record.displayName,
            isReadOnly: true,
            window: nil,
            mountCoordinator: coordinator
        )

        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown[0].title, loc.s("mount.readOnly.resolvePrompt.title"))
        XCTAssertTrue(shown[0].message.contains("ReadOnly Ops"))
        XCTAssertEqual(shown[0].buttons, [
            loc.s("mount.readOnly.resolvePrompt.action"),
            loc.s("common.cancel")
        ])
        XCTAssertEqual(
            coordinator.mountStates().first(where: { $0.record.id == record.id })?.record.accessMode,
            .readOnly
        )
    }

    func testDiffReviewSheetIncludesTargetDisplayNameInTitles() {
        let diff = LibraryDiff.compute(from: [], to: [])
        let conflictSheet = LibraryDiffReviewSheet(
            mode: .conflictResolution(versions: [], mergeResult: nil),
            diff: diff,
            targetDisplayName: "Platform Team",
            onAction: { _ in }
        )
        XCTAssertEqual(conflictSheet.sheetTitle, loc.s("library.diff.conflict.title.mount", "Platform Team"))

        let backup = SnippetStore.LibraryBackup(
            url: root.appendingPathComponent("backup.json"),
            createdAt: Date(),
            kind: .save,
            snippetCount: 1
        )
        let restoreSheet = LibraryDiffReviewSheet(
            mode: .backupRestore(backup: backup),
            diff: diff,
            targetDisplayName: "Platform Team",
            onAction: { _ in }
        )
        XCTAssertEqual(restoreSheet.sheetTitle, loc.s("library.diff.restore.title.mount", "Platform Team"))
    }

    func testPreferencesMountedRowShowsResolveConflictsAndRestoreBackupButtons() throws {
        let (primary, coordinator) = makePrimaryAndCoordinator()
        XCTAssertTrue(primary.saveGroups([SnippetGroup(name: "Personal", snippets: [])]).didSave)
        _ = try createConflictedMount(
            coordinator: coordinator,
            folderName: "TeamPrefs",
            displayName: "Team Prefs"
        )

        let vc = SnippetsPreferencesViewController(store: primary, defaults: defaults)
        _ = vc.view

        let buttons = collectButtons(in: vc.mountedFoldersListStackForTesting)
        let titles = Set(buttons.map(\.title))
        XCTAssertTrue(titles.contains(loc.s("prefs.mounts.resolveConflicts")))
        XCTAssertTrue(titles.contains(loc.s("prefs.mounts.restoreBackup")))
        XCTAssertTrue(titles.contains(loc.s("prefs.mounts.retry")))
        XCTAssertTrue(titles.contains(loc.s("mount.action.unmount")))
    }

    func testMountHealthLocalizationKeysResolveInEveryLanguage() {
        let keys = [
            "library.banner.resolve",
            "library.mountConflict.banner.single",
            "library.mountConflict.banner.multiple",
            "library.mountConflict.title",
            "library.mountConflict.body",
            "library.diff.conflict.title.mount",
            "library.diff.restore.title.mount",
            "mount.action.openPreferences",
            "mount.readOnly.resolvePrompt.title",
            "mount.readOnly.resolvePrompt.message",
            "mount.readOnly.resolvePrompt.action",
            "mount.readOnly.restorePrompt.title",
            "mount.readOnly.restorePrompt.message",
            "mount.readOnly.restorePrompt.action",
            "prefs.mounts.resolveConflicts",
            "prefs.mounts.restoreBackup",
            "prefs.mounts.restore.title"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                let value = table[key]
                XCTAssertNotNil(value, "\(key) is missing from \(language.rawValue)")
                XCTAssertFalse(
                    value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
                    "\(key) is blank in \(language.rawValue)"
                )
            }
        }
    }
}
