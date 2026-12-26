import AppKit
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

/// Opt-in offscreen screenshot collector for DevType's live AppKit views.
///
/// Skipped during normal `swift test` runs; invoke via `Scripts/capture-screenshots.sh`
/// (`DEVTYPE_CAPTURE_SCREENSHOTS=1 DEVTYPE_SCREENSHOT_DIR=/path/to/out`).
/// Optional env vars:
/// - `DEVTYPE_SCREENSHOT_APPEARANCE=dark|light` (defaults to `dark`)
/// - `DEVTYPE_SCREENSHOT_FILTER=vault,shell,palette` (comma-separated filename substring filter)
/// Uses isolated temporary stores and `InMemorySecretBackingStore` so user data and Keychain
/// are never touched.
final class ScreenshotCaptureTests: XCTestCase {
    private static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["DEVTYPE_CAPTURE_SCREENSHOTS"] == "1"
    }

    private static var targetAppearance: NSAppearance? {
        let mode = ProcessInfo.processInfo.environment["DEVTYPE_SCREENSHOT_APPEARANCE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if mode == "light" {
            return NSAppearance(named: .aqua)
        }
        return NSAppearance(named: .darkAqua)
    }

    private static var filterTokens: [String] {
        let raw = ProcessInfo.processInfo.environment["DEVTYPE_SCREENSHOT_FILTER"] ?? ""
        return raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    private static func shouldCapture(_ filename: String) -> Bool {
        let tokens = filterTokens
        guard !tokens.isEmpty else { return true }
        let lower = filename.lowercased()
        return tokens.contains { lower.contains($0) }
    }

    private func outputDirectory() throws -> URL {
        let raw = ProcessInfo.processInfo.environment["DEVTYPE_SCREENSHOT_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let url: URL
        if let raw, !raw.isEmpty {
            url = URL(fileURLWithPath: raw, isDirectory: true)
        } else {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("DevTypeScreenshots", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeIsolatedFixture() throws -> (
        dir: URL,
        suite: String,
        defaults: UserDefaults,
        store: SnippetStore,
        secretStore: SecretStore,
        groups: [SnippetGroup],
        devGroupID: UUID,
        dynamicSnippet: SnippetModel,
        shellSnippet: SnippetModel,
        fillInSnippet: SnippetModel
    ) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeScreenshotFixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "DevType.ScreenshotCapture.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))

        let dynamicSnippet = SnippetModel(
            title: "GitHub Repo URL",
            triggerKeyword: ":gh{org:word}/{repo:word}",
            replacementText: "https://github.com/{{org}}/{{repo}}",
            isParameterizedTrigger: true
        )
        let shellSnippet = SnippetModel(
            title: "Git Short SHA",
            triggerKeyword: ";sha",
            replacementText: "Build {{shell:git rev-parse --short HEAD}} ({{date:yyyy-MM-dd}})"
        )
        let prSnippet = SnippetModel(
            title: "PR Review Checklist",
            triggerKeyword: ";pr",
            replacementText: "## Verification\n- [ ] Unit tests pass\n- [ ] Zero unmeasured claims"
        )
        let fillInSnippet = SnippetModel(
            title: "Bug Triage Note",
            triggerKeyword: ";bug",
            replacementText: "**Component:** {{fillin:Component}}\n**Severity:** {{choice:Severity|P0 - Critical|P1 - High|P2 - Normal}}\n**Repro:** {{fillin:Steps to reproduce}}"
        )
        let mathSnippet = SnippetModel(
            title: "Invoice Total",
            triggerKeyword: ";inv",
            replacementText: "Invoice #{{date:yyyyMMdd}} — Subtotal: ${{calc:48*125}}"
        )
        let sigSnippet = SnippetModel(
            title: "Email Sign-Off",
            triggerKeyword: ";sig",
            replacementText: "Best,\nBharath — https://github.com/bharathvbcr/DevType"
        )

        let devGroup = SnippetGroup(
            name: "Engineering",
            symbol: "chevron.left.forwardslash.chevron.right",
            snippets: [dynamicSnippet, shellSnippet, prSnippet, fillInSnippet]
        )
        let generalGroup = SnippetGroup(
            name: "Daily",
            symbol: "bolt.fill",
            snippets: [mathSnippet, sigSnippet]
        )

        let secret1 = SecretModel(title: "Production API Token", tags: ["prod", "api"])
        let secret2 = SecretModel(title: "Staging Database URL", tags: ["staging", "postgres"])
        let secret3 = SecretModel(title: "CI Signing Passphrase", tags: ["release", "macos"])

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        try secretStore.store("dt_live_demo_token_0001", for: secret1.id).get()
        try secretStore.store("postgres://staging.local/app", for: secret2.id).get()
        try secretStore.store("demo-release-passphrase", for: secret3.id).get()

        let doc = SnippetDocument(
            groups: [devGroup, generalGroup],
            secrets: [secret1, secret2, secret3]
        )
        let file = dir.appendingPathComponent("snippets.json")
        try JSONEncoder().encode(doc).write(to: file)

        let store = SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: dir,
            secretStore: secretStore
        )
        return (
            dir,
            suite,
            defaults,
            store,
            secretStore,
            [devGroup, generalGroup],
            devGroup.id,
            dynamicSnippet,
            shellSnippet,
            fillInSnippet
        )
    }

    private func pumpRunLoop(_ seconds: TimeInterval = 0.25) {
        runMainLoop(for: seconds)
    }

    /// Captures an NSView inside an offscreen window at 2x Retina scale.
    private func capture(
        view: NSView,
        size: NSSize,
        to fileURL: URL,
        afterPresent: (() -> Void)? = nil
    ) throws {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.appearance = Self.targetAppearance
        window.isReleasedWhenClosed = false
        window.minSize = size
        window.maxSize = size
        window.contentView = view
        window.setContentSize(size)
        window.orderFront(nil)
        pumpRunLoop(0.25)

        if let afterPresent {
            afterPresent()
            pumpRunLoop(0.25)
        }

        try saveBitmap(of: view, to: fileURL)
        window.close()
    }

    /// Captures the contentView of an existing NSWindow at a clamped 2x Retina size.
    private func capture(window: NSWindow, clampedSize: NSSize? = nil, to fileURL: URL) throws {
        window.appearance = Self.targetAppearance
        var sizeLock: WindowContentSizeLock?
        if let size = clampedSize {
            sizeLock = window.dtLockContentSize(size)
            window.minSize = size
            window.maxSize = size
            window.setContentSize(size)
            window.layoutIfNeeded()
        }
        defer { _ = sizeLock }
        pumpRunLoop(0.25)
        let contentView = try XCTUnwrap(window.contentView)
        if let size = clampedSize {
            contentView.setFrameSize(size)
            contentView.layoutSubtreeIfNeeded()
        }
        try saveBitmap(of: contentView, to: fileURL)
    }

    private func saveBitmap(of view: NSView, to fileURL: URL) throws {
        view.appearance = Self.targetAppearance
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        pumpRunLoop(0.1)

        let bounds = view.bounds
        guard bounds.width > 1, bounds.height > 1 else {
            XCTFail("View has empty bounds for \(fileURL.lastPathComponent)")
            return
        }

        let scale: CGFloat = 2.0
        let pixelW = Int(ceil(bounds.width * scale))
        let pixelH = Int(ceil(bounds.height * scale))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            XCTFail("Failed to allocate NSBitmapImageRep for \(fileURL.lastPathComponent)")
            return
        }
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)

        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: fileURL, options: .atomic)
    }

    func testCaptureAppScreenshots() throws {
        try XCTSkipUnless(
            Self.isEnabled,
            "Set DEVTYPE_CAPTURE_SCREENSHOTS=1 (or run Scripts/capture-screenshots.sh) to capture UI screenshots."
        )
        _ = NSApplication.shared
        NSApp.appearance = Self.targetAppearance

        let outDir = try outputDirectory()
        let fixture = try makeIsolatedFixture()
        defer {
            InlineSearchPanel.close()
            SnippetManagerViewController.libraryOverride = nil
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
            try? FileManager.default.removeItem(at: fixture.dir)
        }

        // 1. All Preferences tabs clamped to crisp 1040x680 (2080x1360 Retina)
        let tabs: [(PreferencesTab, String)] = [
            (.home, "preferences-home.png"),
            (.general, "preferences-general.png"),
            (.permissions, "preferences-permissions.png"),
            (.snippets, "preferences-snippets.png"),
            (.stats, "preferences-stats.png"),
            (.hotkeys, "preferences-hotkeys.png"),
            (.voice, "preferences-voice.png"),
            (.ai, "preferences-ai.png"),
            (.advanced, "preferences-advanced.png"),
            (.accessibility, "preferences-accessibility.png")
        ].filter { Self.shouldCapture($0.1) }
        if !tabs.isEmpty {
            let prefsController = PreferencesWindowController()
            let prefsSize = NSSize(width: 1_040, height: 680)
            for (tab, filename) in tabs {
                prefsController.show(tab: tab, hotkeyManager: nil)
                if let win = prefsController.window {
                    try capture(
                        window: win,
                        clampedSize: prefsSize,
                        to: outDir.appendingPathComponent(filename)
                    )
                }
            }
            prefsController.window?.close()
        }

        // 2. Snippet Library with row 0 selected so the live Inspector renders on the right
        if Self.shouldCapture("snippet-library.png") {
            SnippetManagerViewController.libraryOverride = fixture.store
            let managerVC = SnippetManagerViewController()
            try capture(
                view: managerVC.view,
                size: NSSize(width: 1_080, height: 680),
                to: outDir.appendingPathComponent("snippet-library.png"),
                afterPresent: {
                    if managerVC.tableView.numberOfRows > 0 {
                        managerVC.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                    }
                }
            )
            SnippetManagerViewController.libraryOverride = nil
        }

        // 3. Snippet Editor — Dynamic Parameterized Trigger (:gh{org:word}/{repo:word})
        if Self.shouldCapture("snippet-editor-dynamic.png") {
            let dynamicEditorVC = SnippetEditorController(
                existing: fixture.dynamicSnippet,
                groups: fixture.groups,
                currentGroupID: fixture.devGroupID,
                loc: .shared,
                persist: { _, _ in
                    SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
                },
                onDismiss: {}
            )
            try capture(
                view: dynamicEditorVC.view,
                size: NSSize(width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight),
                to: outDir.appendingPathComponent("snippet-editor-dynamic.png")
            )
        }

        // 4. Snippet Editor — Shell Macro with Inline Script Trust Review Card
        if Self.shouldCapture("snippet-editor-shell.png") {
            let shellEditorVC = SnippetEditorController(
                existing: fixture.shellSnippet,
                groups: fixture.groups,
                currentGroupID: fixture.devGroupID,
                loc: .shared,
                persist: { _, _ in
                    SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
                },
                onDismiss: {}
            )
            try capture(
                view: shellEditorVC.view,
                size: NSSize(width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight),
                to: outDir.appendingPathComponent("snippet-editor-shell.png")
            )
        }

        // 5. Snippet Editor — Interactive Fill-In Form ({{fillin:...}} + {{choice:...}})
        if Self.shouldCapture("snippet-editor-fillin.png") {
            let fillInEditorVC = SnippetEditorController(
                existing: fixture.fillInSnippet,
                groups: fixture.groups,
                currentGroupID: fixture.devGroupID,
                loc: .shared,
                persist: { _, _ in
                    SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
                },
                onDismiss: {}
            )
            try capture(
                view: fillInEditorVC.view,
                size: NSSize(width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight),
                to: outDir.appendingPathComponent("snippet-editor-fillin.png")
            )
        }

        // 6. Trigger-Free Secrets Vault (isolated InMemorySecretBackingStore)
        if Self.shouldCapture("secrets-vault.png") {
            let secretVC = SecretManagerViewController(
                store: fixture.store,
                secretStore: fixture.secretStore,
                defaults: fixture.defaults,
                onCopy: { _ in },
                onRepair: {}
            )
            try capture(
                view: secretVC.view,
                size: NSSize(width: 760, height: 540),
                to: outDir.appendingPathComponent("secrets-vault.png")
            )
        }

        // 7. Command Palette — Filtered to clean demo snippets + expanded Live Preview Pane
        if Self.shouldCapture("command-palette.png") {
            let paletteVC = InlineSearchController(
                store: fixture.store,
                loc: .shared,
                mode: .insert,
                onPick: { _ in },
                onCancel: {}
            )
            try capture(
                view: paletteVC.view,
                size: NSSize(width: InlineSearchPanel.expandedPanelWidth, height: InlineSearchPanel.panelHeight),
                to: outDir.appendingPathComponent("command-palette.png"),
                afterPresent: {
                    paletteVC.viewDidAppear()
                    paletteVC.searchField.stringValue = ";"
                    paletteVC.controlTextDidChange(
                        Notification(name: NSControl.textDidChangeNotification, object: paletteVC.searchField)
                    )
                    paletteVC.setPreviewVisible(true, announce: false)
                }
            )
        }

        // 8. Command Palette — Secrets-Only Copy Mode (trigger-free secret search)
        if Self.shouldCapture("command-palette-secrets.png") {
            let secretsPaletteVC = InlineSearchController(
                store: fixture.store,
                loc: .shared,
                mode: .copySecrets,
                onPick: { _ in },
                onCancel: {}
            )
            try capture(
                view: secretsPaletteVC.view,
                size: NSSize(width: InlineSearchPanel.collapsedPanelWidth, height: 380),
                to: outDir.appendingPathComponent("command-palette-secrets.png"),
                afterPresent: {
                    secretsPaletteVC.viewDidAppear()
                }
            )
        }
    }
}
