import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AppListEditorTests: XCTestCase {

    // MARK: - AppListEntryPlan

    func testAppListEntryPlanNormalizesDeduplicatesAndExcludesSelf() {
        let plan = AppListEntryPlan(
            rawValues: [
                "  com.devtype.DevType ",
                "COM.DEVTYPE.DEVTYPE",
                "com.microsoft.VSCode",
                " COM.MICROSOFT.VSCODE ",
                "com.apple.Safari",
                "   "
            ],
            existing: ["com.apple.safari"],
            excludedSelfBundleID: "com.devtype.DevType"
        )

        XCTAssertEqual(plan.additions, ["com.microsoft.VSCode"])
        XCTAssertEqual(plan.rejectedSelfCount, 2)
        XCTAssertEqual(plan.duplicateCount, 2)
    }

    // MARK: - AppListEditorView

    private func makeEditor(
        tracker: LastExternalAppTracker,
        selfBundleID: String = "com.devtype.DevType"
    ) -> AppListEditorView {
        let loc = LocalizationManager()
        loc.language = .en
        return AppListEditorView(
            configuration: AppListEditorConfiguration(
                columnIdentifier: "test",
                tableAccessibilityLabel: "Test Apps",
                emptyMessage: "No apps",
                bundleIDPlaceholder: "com.example.App",
                quickActionSymbol: "speaker.slash",
                quickActionTitleFormat: { loc.s("prefs.general.muteRecent", $0) },
                noRecentAppTitle: loc.s("applist.noRecentApp"),
                chooseAppTitle: loc.s("appscope.chooseApp"),
                addTitle: loc.s("common.add"),
                removeTitle: loc.s("common.remove"),
                duplicateMessage: loc.s("appscope.bundleID.duplicate"),
                selfExcludedMessage: loc.s("applist.error.selfExcluded"),
                excludedSelfBundleID: { selfBundleID }
            ),
            tracker: tracker,
            announcement: { _ in },
            feedbackSound: {}
        )
    }

    func testColdLaunchDisablesQuickActionButtonAndUpdatesWhenExternalAppActivates() {
        _ = NSApplication.shared
        let tracker = LastExternalAppTracker(
            notificationCenter: NotificationCenter(),
            ownProcessIdentifier: { 4_242 },
            ownBundleIdentifier: { "com.devtype.DevType" }
        )
        let editor = makeEditor(tracker: tracker)

        XCTAssertFalse(editor.quickActionButton.isEnabled)
        XCTAssertEqual(editor.quickActionButton.title, "No Recent App")

        tracker.recordActivation(
            bundleIdentifier: "com.microsoft.VSCode",
            localizedName: "Visual Studio Code",
            processIdentifier: 1_001
        )

        XCTAssertTrue(editor.quickActionButton.isEnabled)
        XCTAssertEqual(editor.quickActionButton.title, "Mute Visual Studio Code")
    }

    func testQuickActionAddsTrackedExternalAppAndSelfOrDuplicateShowsInlineFeedback() {
        _ = NSApplication.shared
        let tracker = LastExternalAppTracker(
            notificationCenter: NotificationCenter(),
            ownProcessIdentifier: { 4_242 },
            ownBundleIdentifier: { "com.devtype.DevType" }
        )
        tracker.recordActivation(
            bundleIdentifier: "com.microsoft.VSCode",
            localizedName: "Visual Studio Code",
            processIdentifier: 1_001
        )

        var announcements: [String] = []
        var stored: [String] = []
        let loc = LocalizationManager()
        loc.language = .en
        let editor = AppListEditorView(
            configuration: AppListEditorConfiguration(
                columnIdentifier: "test",
                tableAccessibilityLabel: "Test Apps",
                emptyMessage: "No apps",
                bundleIDPlaceholder: "com.example.App",
                quickActionSymbol: "speaker.slash",
                quickActionTitleFormat: { loc.s("prefs.general.muteRecent", $0) },
                noRecentAppTitle: loc.s("applist.noRecentApp"),
                chooseAppTitle: loc.s("appscope.chooseApp"),
                addTitle: loc.s("common.add"),
                removeTitle: loc.s("common.remove"),
                duplicateMessage: loc.s("appscope.bundleID.duplicate"),
                selfExcludedMessage: loc.s("applist.error.selfExcluded"),
                excludedSelfBundleID: { "com.devtype.DevType" }
            ),
            tracker: tracker,
            announcement: { announcements.append($0) },
            feedbackSound: {}
        )
        editor.onAdd = { ids in
            stored.append(contentsOf: ids)
            editor.setItems(stored)
        }
        editor.onRemove = { ids in
            let removeSet = Set(ids.map { $0.lowercased() })
            stored.removeAll { removeSet.contains($0.lowercased()) }
            editor.setItems(stored)
        }

        // One-click quick action adds VS Code.
        _ = editor.quickActionButton.sendAction(
            editor.quickActionButton.action,
            to: editor.quickActionButton.target
        )
        XCTAssertEqual(stored, ["com.microsoft.VSCode"])
        XCTAssertNil(editor.validationFeedback)

        // Clicking again reports duplicate without mutating stored list.
        _ = editor.quickActionButton.sendAction(
            editor.quickActionButton.action,
            to: editor.quickActionButton.target
        )
        XCTAssertEqual(stored, ["com.microsoft.VSCode"])
        XCTAssertEqual(editor.validationFeedback, loc.s("appscope.bundleID.duplicate"))
        XCTAssertEqual(announcements.last, loc.s("appscope.bundleID.duplicate"))

        // Attempting to add DevType's own bundle ID shows self-exclusion feedback.
        editor.addEntries(["COM.DEVTYPE.DEVTYPE"])
        XCTAssertEqual(stored, ["com.microsoft.VSCode"])
        XCTAssertEqual(editor.validationFeedback, loc.s("applist.error.selfExcluded"))
        XCTAssertEqual(announcements.last, loc.s("applist.error.selfExcluded"))

        // Removing selected row clears feedback and updates list.
        editor.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertTrue(editor.removeButton.isEnabled)
        _ = editor.removeButton.sendAction(
            editor.removeButton.action,
            to: editor.removeButton.target
        )
        XCTAssertTrue(stored.isEmpty)
        XCTAssertNil(editor.validationFeedback)
        XCTAssertFalse(editor.removeButton.isEnabled)
    }

    func testDeleteAndForwardDeleteKeysRemoveSelectedAppsWithoutHandlingModifiedChords() throws {
        _ = NSApplication.shared
        let tracker = LastExternalAppTracker(
            notificationCenter: NotificationCenter(),
            ownProcessIdentifier: { 4_242 },
            ownBundleIdentifier: { "com.devtype.DevType" }
        )
        let editor = makeEditor(tracker: tracker)
        var stored = ["com.apple.Safari", "com.microsoft.VSCode", "com.apple.Terminal"]
        editor.setItems(stored)
        editor.onRemove = { ids in
            let removeSet = Set(ids.map { $0.lowercased() })
            stored.removeAll { removeSet.contains($0.lowercased()) }
            editor.setItems(stored)
        }

        let deleteEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "\u{7F}",
                charactersIgnoringModifiers: "\u{7F}",
                isARepeat: false,
                keyCode: UInt16(kVK_Delete)
            )
        )
        let forwardDeleteEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "\u{F728}",
                charactersIgnoringModifiers: "\u{F728}",
                isARepeat: false,
                keyCode: UInt16(kVK_ForwardDelete)
            )
        )
        let commandDeleteEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "\u{7F}",
                charactersIgnoringModifiers: "\u{7F}",
                isARepeat: false,
                keyCode: UInt16(kVK_Delete)
            )
        )

        // Empty selection is ignored cleanly.
        editor.tableView.keyDown(with: deleteEvent)
        XCTAssertEqual(stored, ["com.apple.Safari", "com.microsoft.VSCode", "com.apple.Terminal"])

        // Modified Delete chord does not remove selected row.
        editor.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.tableView.keyDown(with: commandDeleteEvent)
        XCTAssertEqual(stored, ["com.apple.Safari", "com.microsoft.VSCode", "com.apple.Terminal"])

        // Plain Delete removes selected row.
        editor.tableView.keyDown(with: deleteEvent)
        XCTAssertEqual(stored, ["com.microsoft.VSCode", "com.apple.Terminal"])

        // Forward Delete removes selected row.
        editor.tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        editor.tableView.keyDown(with: forwardDeleteEvent)
        XCTAssertEqual(stored, ["com.microsoft.VSCode"])
    }

    // MARK: - Preferences integration & localization

    func testPreferencesPanesRefreshOnSelectAndPreserveMutedAppsDraftAcrossRebuild() {
        _ = NSApplication.shared
        let general = GeneralPreferencesViewController()
        let ai = AIPreferencesViewController()
        XCTAssertTrue(general.refreshesOnSelect)
        XCTAssertTrue(ai.refreshesOnSelect)

        let state = PreferencesLocalizationState(
            selectedTab: .general,
            macroArgument: "draft macro",
            mutedAppsBundleID: "com.example.MutedDraft",
            aiAllowlistBundleID: "com.example.AllowDraft",
            voiceDictionarySpoken: "",
            voiceDictionaryReplacement: "",
            voiceTriggerPhrase: "",
            geminiAPIKey: "",
            // An empty endpoint is replaced by the Voice pane's default on load, so restore
            // a real draft value to check round-tripping rather than defaulting.
            localLLMEndpoint: "http://127.0.0.1:1234/v1/chat/completions",
            localLLMModel: "",
            scrollOrigins: Dictionary(
                uniqueKeysWithValues: PreferencesTab.visibleCases.map { ($0, NSPoint.zero) }
            )
        )
        let controller = PreferencesViewController(hotkeyManager: nil, restorationState: state)
        _ = controller.view

        XCTAssertEqual(controller.localizationState(), state)
    }

    func testAppListLocalizationKeysResolveInAllLanguages() {
        let keys = [
            "prefs.general.mutedApps.bundleID",
            "prefs.general.muteRecent",
            "prefs.ai.allowlist.allowRecent",
            "applist.noRecentApp",
            "applist.error.selfExcluded",
            "applist.browseApplications"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "\(language.rawValue) is missing \(key)")
                XCTAssertFalse(
                    table[key]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
                    "\(language.rawValue) has empty value for \(key)"
                )
            }
        }
    }

    func testRunningAppsMenuFiltersRegularAppsExcludesSelfAndSortsByName() {
        _ = NSApplication.shared
        let descriptors: [RunningAppsMenu.RawApplicationDescriptor] = [
            ("com.devtype.DevType", "DevType", .regular, nil),
            ("COM.DEVTYPE.DEVTYPE", "DevType Helper", .regular, nil),
            ("com.apple.Safari", "Safari", .regular, nil),
            ("com.apple.Terminal", "Terminal", .regular, nil),
            ("com.microsoft.VSCode", "Visual Studio Code", .regular, nil),
            ("com.microsoft.vscode", "Visual Studio Code", .regular, nil),
            ("com.example.Agent", "Background Agent", .accessory, nil),
            ("com.example.Daemon", "Background Daemon", .prohibited, nil),
            (nil, "No Bundle ID", .regular, nil),
            ("com.apple.dt.Xcode", "Xcode", .regular, nil)
        ]

        let candidates = RunningAppsMenu.candidates(
            from: descriptors,
            excludingSelfBundleID: "com.devtype.DevType"
        )
        XCTAssertEqual(
            candidates.map(\.bundleIdentifier),
            ["com.apple.Safari", "com.apple.Terminal", "com.microsoft.VSCode", "com.apple.dt.Xcode"]
        )

        var selected: [String] = []
        var browseCount = 0
        let (menu, proxy) = RunningAppsMenu.makeMenu(
            candidates: candidates,
            browseTitle: "Browse Applications…",
            onSelectApp: { selected.append($0) },
            onBrowse: { browseCount += 1 }
        )
        withExtendedLifetime(proxy) {
            // 4 apps + separator + Browse Applications…
            XCTAssertEqual(menu.items.count, 6)
            XCTAssertEqual(menu.items.first?.title, "Safari")
            XCTAssertTrue(menu.items[4].isSeparatorItem)
            XCTAssertEqual(menu.items.last?.title, "Browse Applications…")

            let firstItem = menu.items[0]
            if let action = firstItem.action {
                _ = (firstItem.target as AnyObject?)?.perform(action, with: firstItem)
            }
            let browseItem = menu.items[5]
            if let action = browseItem.action {
                _ = (browseItem.target as AnyObject?)?.perform(action, with: browseItem)
            }
        }
        XCTAssertEqual(selected, ["com.apple.Safari"])
        XCTAssertEqual(browseCount, 1)
    }

    func testAppIdentityRowViewRendersInstalledAppAndFallsBackForUninstalledBundleID() {
        _ = NSApplication.shared
        let installedIcon = NSImage(size: NSSize(width: 32, height: 32))
        let genericIcon = NSImage(size: NSSize(width: 32, height: 32))
        let resolver = AppIdentityResolver(
            urlForBundleID: { id in
                id == "com.apple.Safari" ? URL(fileURLWithPath: "/Applications/Safari.app") : nil
            },
            displayNameForURL: { _ in "Safari" },
            iconForFile: { _ in installedIcon },
            genericAppIcon: { genericIcon }
        )

        let row = AppIdentityRowView()
        row.configure(bundleID: "com.apple.Safari", resolver: resolver)
        XCTAssertEqual(row.primaryTextForTesting, "Safari")
        XCTAssertEqual(row.secondaryTextForTesting, "com.apple.Safari")
        XCTAssertEqual(row.iconImageForTesting?.size, NSSize(width: 16, height: 16))
        XCTAssertEqual(row.accessibilityLabel(), "Safari (com.apple.Safari)")

        row.configure(bundleID: "com.uninstalled.LegacyApp", resolver: resolver)
        XCTAssertEqual(row.primaryTextForTesting, "com.uninstalled.LegacyApp")
        XCTAssertEqual(row.secondaryTextForTesting, "")
        XCTAssertEqual(row.iconImageForTesting?.size, NSSize(width: 16, height: 16))
        XCTAssertEqual(row.accessibilityLabel(), "com.uninstalled.LegacyApp")
    }
}
