import Carbon.HIToolbox
import XCTest
@testable import ExpanderEngine

final class AppInjectionPolicyStoreTests: XCTestCase {

    private func makeTempStoreURL() throws -> (dir: URL, fileURL: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePolicyStore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("injection-policies.json"))
    }

    func testPoliciesPersistAcrossLaunches() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ctrlShiftV = PasteShortcut(
            keyCode: UInt32(kVK_ANSI_V),
            modifiers: [.control, .shift]
        )
        let shiftCmdV = PasteShortcut(
            keyCode: UInt32(kVK_ANSI_V),
            modifiers: [.shift, .command]
        )

        let first = AppInjectionPolicyStore(fileURL: url)
        first.setGlobalPolicy(AppInjectionPolicy(backend: .clipboard, pasteShortcut: ctrlShiftV))
        first.setPolicy(
            AppInjectionPolicy(backend: .unicode, pasteShortcut: nil),
            for: "com.utmapp.UTM"
        )
        first.setPolicy(
            AppInjectionPolicy(backend: .clipboard, pasteShortcut: shiftCmdV),
            for: "com.googlecode.iterm2"
        )

        let reloaded = AppInjectionPolicyStore(fileURL: url)
        XCTAssertEqual(reloaded.globalPolicy(), AppInjectionPolicy(backend: .clipboard, pasteShortcut: ctrlShiftV))
        XCTAssertEqual(
            reloaded.policy(for: "com.utmapp.UTM"),
            AppInjectionPolicy(backend: .unicode, pasteShortcut: nil)
        )
        XCTAssertEqual(
            reloaded.policy(for: "com.googlecode.iterm2"),
            AppInjectionPolicy(backend: .clipboard, pasteShortcut: shiftCmdV)
        )
        XCTAssertEqual(
            reloaded.resolvedPolicy(for: "com.utmapp.UTM"),
            ResolvedInjectionPolicy(backend: .unicode, pasteShortcut: ctrlShiftV)
        )
        XCTAssertEqual(
            reloaded.resolvedPolicy(for: "com.googlecode.iterm2"),
            ResolvedInjectionPolicy(backend: .clipboard, pasteShortcut: shiftCmdV)
        )
        XCTAssertEqual(
            reloaded.resolvedPolicy(for: "com.apple.TextEdit"),
            ResolvedInjectionPolicy(backend: .clipboard, pasteShortcut: ctrlShiftV)
        )
    }

    func testCanonicalizesChromiumAndSafariWebAppBundleIDs() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AppInjectionPolicyStore(fileURL: url)
        let chromePWA = "com.google.Chrome.app.mjoklplbddabcmpepnokjaffbmgbkkgg"
        let safariWebApp = "com.apple.Safari.WebApp.12345678-1234-1234-1234-1234567890AB"
        let shiftCmdV = PasteShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: [.shift, .command])

        store.setPolicy(AppInjectionPolicy(backend: .unicode, pasteShortcut: shiftCmdV), for: chromePWA)
        XCTAssertEqual(store.policy(for: "com.google.Chrome")?.backend, .unicode)
        XCTAssertEqual(store.resolvedPolicy(for: chromePWA).pasteShortcut, shiftCmdV)
        XCTAssertEqual(store.allAppPolicies().map(\.bundleID), ["com.google.Chrome"])

        store.setPolicy(AppInjectionPolicy(backend: .clipboard, pasteShortcut: nil), for: "com.apple.Safari")
        XCTAssertEqual(store.resolvedPolicy(for: safariWebApp).backend, .clipboard)
    }

    func testRejectsModifierLessPasteShortcuts() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertNil(PasteShortcut(keyCode: UInt32(kVK_ANSI_V), carbonModifiers: 0))
        let invalid = PasteShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: [])
        XCTAssertFalse(invalid.hasModifier)
        XCTAssertFalse(invalid.isValid)

        let policy = AppInjectionPolicy(backend: .clipboard, pasteShortcut: invalid)
        XCTAssertNil(policy.pasteShortcut)

        // Even if a hand-edited JSON file omits modifiers, loading strips the invalid shortcut.
        let rawJSON = """
        {
          "version": 1,
          "globalPolicy": {
            "backend": "clipboard",
            "pasteShortcut": { "keyCode": 9, "modifiers": { "rawValue": 0 } }
          },
          "appPolicies": {
            "com.example.App": {
              "backend": "auto",
              "pasteShortcut": { "keyCode": 9, "modifiers": { "rawValue": 0 } }
            }
          }
        }
        """
        try Data(rawJSON.utf8).write(to: url, options: .atomic)

        let store = AppInjectionPolicyStore(fileURL: url)
        XCTAssertNil(store.globalPolicy().pasteShortcut)
        XCTAssertNil(store.policy(for: "com.example.App")?.pasteShortcut)
    }

    func testCaseInsensitiveDeduplicationAndSelfExclusion() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AppInjectionPolicyStore(fileURL: url)
        store.selfBundleIdentifierProvider = { "com.devtype.DevType" }

        store.setPolicy(AppInjectionPolicy(backend: .unicode), for: "COM.DEVTYPE.DEVTYPE")
        XCTAssertTrue(store.allAppPolicies().isEmpty)

        store.setPolicy(AppInjectionPolicy(backend: .unicode), for: "com.example.Term")
        store.setPolicy(AppInjectionPolicy(backend: .clipboard), for: "COM.EXAMPLE.TERM")
        XCTAssertEqual(store.allAppPolicies().count, 1)
        XCTAssertEqual(store.policy(for: "com.example.term")?.backend, .clipboard)

        store.removePolicy(for: "com.example.term")
        XCTAssertTrue(store.allAppPolicies().isEmpty)
    }

    func testListenersFireOnMutations() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AppInjectionPolicyStore(fileURL: url)
        var notifications = 0
        store.addListener { notifications += 1 }

        store.setGlobalPolicy(AppInjectionPolicy(backend: .unicode))
        store.setPolicy(AppInjectionPolicy(backend: .clipboard), for: "com.example.App")
        store.removePolicy(for: "com.example.App")
        XCTAssertEqual(notifications, 3)
    }

    func testFreshInstallDefaultsPostPasteActionModeToCursorOnly() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AppInjectionPolicyStore(fileURL: url)
        XCTAssertEqual(AppInjectionPolicyStore.persistenceSchemaVersion, 2)
        XCTAssertEqual(store.resolvedPolicy(for: nil).postPasteActions, .cursorOnly)
        XCTAssertEqual(store.resolvedPolicy(for: "com.google.Chrome").postPasteActions, .cursorOnly)
        XCTAssertEqual(store.resolvedPolicy(for: "com.microsoft.VSCode").postPasteActions, .cursorOnly)
        XCTAssertEqual(store.resolvedPolicy(for: "com.apple.Terminal").postPasteActions, .cursorOnly)
    }

    func testMigratesV1SchemaToV2WithoutDataLoss() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let v1JSON = """
        {
          "version": 1,
          "globalPolicy": {
            "backend": "clipboard",
            "pasteShortcut": { "keyCode": 9, "modifiers": { "rawValue": 10 } }
          },
          "appPolicies": {
            "com.utmapp.UTM": {
              "backend": "unicode"
            },
            "com.googlecode.iterm2": {
              "backend": "clipboard",
              "pasteShortcut": { "keyCode": 9, "modifiers": { "rawValue": 9 } }
            }
          }
        }
        """
        try Data(v1JSON.utf8).write(to: url, options: .atomic)

        let store = AppInjectionPolicyStore(fileURL: url)
        let ctrlShiftV = PasteShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: [.control, .shift])
        let shiftCmdV = PasteShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: [.shift, .command])

        XCTAssertEqual(store.globalPolicy().backend, .clipboard)
        XCTAssertEqual(store.globalPolicy().pasteShortcut, ctrlShiftV)
        XCTAssertEqual(store.resolvedPolicy(for: nil).postPasteActions, .cursorOnly)
        XCTAssertEqual(store.resolvedPolicy(for: "com.utmapp.UTM").backend, .unicode)
        XCTAssertEqual(store.resolvedPolicy(for: "com.utmapp.UTM").pasteShortcut, ctrlShiftV)
        XCTAssertEqual(store.resolvedPolicy(for: "com.utmapp.UTM").postPasteActions, .cursorOnly)
        XCTAssertEqual(store.resolvedPolicy(for: "com.googlecode.iterm2").pasteShortcut, shiftCmdV)
        XCTAssertEqual(store.resolvedPolicy(for: "com.googlecode.iterm2").postPasteActions, .cursorOnly)

        // Writing a new rule upgrades the persisted file to schema v2 while preserving existing rules.
        store.setPolicy(
            AppInjectionPolicy(backend: .auto, postPasteActions: .cursorAndTrailingKeys),
            for: "com.microsoft.VSCode"
        )
        let writtenData = try Data(contentsOf: url)
        let jsonObject = try JSONSerialization.jsonObject(with: writtenData) as? [String: Any]
        XCTAssertEqual(jsonObject?["version"] as? Int, 2)

        let reloaded = AppInjectionPolicyStore(fileURL: url)
        XCTAssertEqual(reloaded.resolvedPolicy(for: "com.utmapp.UTM").backend, .unicode)
        XCTAssertEqual(reloaded.resolvedPolicy(for: "com.googlecode.iterm2").pasteShortcut, shiftCmdV)
        XCTAssertEqual(
            reloaded.resolvedPolicy(for: "com.microsoft.VSCode").postPasteActions,
            .cursorAndTrailingKeys
        )
    }

    func testPerAppPostPasteActionModeResolutionPrecedence() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AppInjectionPolicyStore(fileURL: url)
        store.setGlobalPolicy(AppInjectionPolicy(backend: .auto, postPasteActions: .disabled))
        store.setPolicy(
            AppInjectionPolicy(backend: .unicode, postPasteActions: nil),
            for: "com.utmapp.UTM"
        )
        store.setPolicy(
            AppInjectionPolicy(backend: .auto, postPasteActions: .cursorAndTrailingKeys),
            for: "com.apple.Terminal"
        )
        store.setPolicy(
            AppInjectionPolicy(backend: .auto, postPasteActions: .cursorOnly),
            for: "com.google.Chrome"
        )

        // Unconfigured app inherits global (.disabled).
        XCTAssertEqual(store.resolvedPolicy(for: "com.tinyspeck.slackmacgap").postPasteActions, .disabled)
        // Per-app rule with nil postPasteActions inherits global (.disabled).
        XCTAssertEqual(store.resolvedPolicy(for: "com.utmapp.UTM").postPasteActions, .disabled)
        // Explicit per-app overrides take precedence over global.
        XCTAssertEqual(store.resolvedPolicy(for: "com.apple.Terminal").postPasteActions, .cursorAndTrailingKeys)
        XCTAssertEqual(store.resolvedPolicy(for: "com.google.Chrome").postPasteActions, .cursorOnly)
        // Chromium PWA canonicalizes to Chrome's per-app rule.
        XCTAssertEqual(
            store.resolvedPolicy(for: "com.google.Chrome.app.abc123").postPasteActions,
            .cursorOnly
        )
    }
}
