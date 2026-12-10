import AppKit
import ExpanderEngine
import UniformTypeIdentifiers
import XCTest
@testable import DevTypeAppCore

@MainActor
final class PreferencesAppPickerTests: XCTestCase {

    private func makeTempMuteStore() throws -> (directory: URL, store: AppMuteStore) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("prefs-mute-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = AppMuteStore(fileURL: directory.appendingPathComponent("muted-apps.json"))
        return (directory, store)
    }

    // MARK: - General Preferences

    func testGeneralPreferencesMutedAppsAddAndRemoveFlow() throws {
        _ = NSApplication.shared
        let (directory, store) = try makeTempMuteStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let vc = GeneralPreferencesViewController()
        vc.muteStore = store
        var warnings: [(String, String)] = []
        vc.warnPresenter = { title, message, _ in warnings.append((title, message)) }
        _ = vc.view
        vc.reload()

        XCTAssertEqual(vc.numberOfRows(in: vc.mutedTable), 0)

        vc.mutedAppField.stringValue = "  com.apple.Terminal  "
        vc.muteTypedApp()

        XCTAssertEqual(vc.mutedAppField.stringValue, "")
        XCTAssertEqual(store.allMuted(), ["com.apple.Terminal"])
        XCTAssertEqual(vc.numberOfRows(in: vc.mutedTable), 1)
        XCTAssertTrue(warnings.isEmpty)

        vc.mutedTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        vc.unmuteSelected()

        XCTAssertTrue(store.allMuted().isEmpty)
        XCTAssertEqual(vc.numberOfRows(in: vc.mutedTable), 0)
    }

    func testGeneralPreferencesRejectsSelfBundleIDAndWarns() throws {
        _ = NSApplication.shared
        guard let ownBundleID = Bundle.main.bundleIdentifier, !ownBundleID.isEmpty else {
            throw XCTSkip("Test host has no Bundle.main.bundleIdentifier")
        }
        let (directory, store) = try makeTempMuteStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let vc = GeneralPreferencesViewController()
        vc.muteStore = store
        var warnings: [(String, String)] = []
        vc.warnPresenter = { title, message, _ in warnings.append((title, message)) }
        _ = vc.view
        vc.reload()

        vc.mutedAppField.stringValue = ownBundleID.uppercased()
        vc.muteTypedApp()

        XCTAssertTrue(store.allMuted().isEmpty)
        XCTAssertEqual(vc.mutedAppField.stringValue, ownBundleID.uppercased())
        XCTAssertEqual(warnings.count, 1)
        XCTAssertEqual(warnings[0].0, LocalizationManager.shared.s("prefs.general.mutedApps.selfExcluded.title"))
        XCTAssertEqual(warnings[0].1, LocalizationManager.shared.s("prefs.general.mutedApps.selfExcluded.message"))

        // Mixed selection from picker: external app is muted, self is rejected with a warning.
        warnings.removeAll()
        let allAccepted = vc.applyMutedApps([ownBundleID, "com.apple.Terminal"])
        XCTAssertFalse(allAccepted)
        XCTAssertEqual(store.allMuted(), ["com.apple.Terminal"])
        XCTAssertEqual(warnings.count, 1)
    }

    func testGeneralPreferencesOpenPanelConfiguration() {
        _ = NSApplication.shared
        let vc = GeneralPreferencesViewController()
        let panel = vc.makeApplicationOpenPanel()

        XCTAssertEqual(panel.allowedContentTypes, [.application])
        XCTAssertTrue(panel.allowsMultipleSelection)
        XCTAssertFalse(panel.canChooseDirectories)
        XCTAssertEqual(panel.directoryURL, URL(fileURLWithPath: "/Applications"))
    }

    // MARK: - AI Preferences

    func testAIPreferencesAllowlistAddAndRemoveFlow() {
        _ = NSApplication.shared
        let original = AIPreferences.typedPathAllowlist
        defer { AIPreferences.typedPathAllowlist = original }
        AIPreferences.typedPathAllowlist = []

        let vc = AIPreferencesViewController()
        var warnings: [(String, String)] = []
        vc.warnPresenter = { title, message, _ in warnings.append((title, message)) }
        _ = vc.view
        if vc.aiAllowlistTable.dataSource == nil {
            vc.aiAllowlistTable.dataSource = vc
        }
        vc.reload()

        XCTAssertEqual(vc.numberOfRows(in: vc.aiAllowlistTable), 0)

        vc.aiAllowlistField.stringValue = "  com.apple.TextEdit  "
        vc.aiAllowlistAddTyped()

        XCTAssertEqual(vc.aiAllowlistField.stringValue, "")
        XCTAssertEqual(AIPreferences.typedPathAllowlist, ["com.apple.TextEdit"])
        XCTAssertEqual(vc.numberOfRows(in: vc.aiAllowlistTable), 1)
        XCTAssertTrue(warnings.isEmpty)

        vc.aiAllowlistTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        vc.aiAllowlistRemove()

        XCTAssertTrue(AIPreferences.typedPathAllowlist.isEmpty)
        XCTAssertEqual(vc.numberOfRows(in: vc.aiAllowlistTable), 0)
    }

    func testAIPreferencesRejectsSelfBundleIDAndWarns() throws {
        _ = NSApplication.shared
        guard let ownBundleID = Bundle.main.bundleIdentifier, !ownBundleID.isEmpty else {
            throw XCTSkip("Test host has no Bundle.main.bundleIdentifier")
        }
        let original = AIPreferences.typedPathAllowlist
        defer { AIPreferences.typedPathAllowlist = original }
        AIPreferences.typedPathAllowlist = []

        let vc = AIPreferencesViewController()
        var warnings: [(String, String)] = []
        vc.warnPresenter = { title, message, _ in warnings.append((title, message)) }
        _ = vc.view
        vc.reload()

        vc.aiAllowlistField.stringValue = ownBundleID.uppercased()
        vc.aiAllowlistAddTyped()

        XCTAssertTrue(AIPreferences.typedPathAllowlist.isEmpty)
        XCTAssertEqual(vc.aiAllowlistField.stringValue, ownBundleID.uppercased())
        XCTAssertEqual(warnings.count, 1)
        XCTAssertEqual(warnings[0].0, LocalizationManager.shared.s("prefs.ai.allowlist.selfExcluded.title"))
        XCTAssertEqual(warnings[0].1, LocalizationManager.shared.s("prefs.ai.allowlist.selfExcluded.message"))

        warnings.removeAll()
        let allAccepted = vc.applyAllowlistApps([ownBundleID, "com.apple.Notes"])
        XCTAssertFalse(allAccepted)
        XCTAssertEqual(AIPreferences.typedPathAllowlist, ["com.apple.Notes"])
        XCTAssertEqual(warnings.count, 1)
    }

    func testAIPreferencesOpenPanelConfiguration() {
        _ = NSApplication.shared
        let vc = AIPreferencesViewController()
        let panel = vc.makeApplicationOpenPanel()

        XCTAssertEqual(panel.allowedContentTypes, [.application])
        XCTAssertTrue(panel.allowsMultipleSelection)
        XCTAssertFalse(panel.canChooseDirectories)
        XCTAssertEqual(panel.directoryURL, URL(fileURLWithPath: "/Applications"))
    }

    // MARK: - Localization

    func testPreferencesAppPickerLocalizationKeysResolveInEveryLanguage() {
        let requiredKeys = [
            "prefs.apps.chooseApp",
            "prefs.general.mutedApps.bundleID",
            "prefs.general.mutedApps.selfExcluded.title",
            "prefs.general.mutedApps.selfExcluded.message",
            "prefs.ai.allowlist.selfExcluded.title",
            "prefs.ai.allowlist.selfExcluded.message"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in requiredKeys {
                XCTAssertFalse(
                    table[key]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
                    "\(language.rawValue) is missing \(key)"
                )
            }
        }
    }
}
