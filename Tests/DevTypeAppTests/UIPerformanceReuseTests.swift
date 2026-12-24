import AppKit
import ExpanderEngine
import QuartzCore
import XCTest
import SourceTreeTestSupport
@testable import DevTypeAppCore

/// Counting seams for the UI-side performance work: Preferences open cost, conflict-scan reuse,
/// per-language formatter caching, Activity row reuse, and the small one-call-site fixes.
@MainActor
final class UIPerformanceReuseTests: XCTestCase {

    /// `LocalizationManager.language` persists to the shared defaults key, so a test that
    /// switches language must put the stored value back or it leaks into every later test.
    private var savedLanguage: String?

    override func setUp() {
        super.setUp()
        savedLanguage = UserDefaults.standard.string(forKey: LocalizationManager.deviceKey)
    }

    override func tearDown() {
        if let savedLanguage {
            UserDefaults.standard.set(savedLanguage, forKey: LocalizationManager.deviceKey)
        } else {
            UserDefaults.standard.removeObject(forKey: LocalizationManager.deviceKey)
        }
        super.tearDown()
    }

    private func source(_ path: String) throws -> String {
        try SourceTree.text(path)
    }

    // MARK: - Preferences open

    private func freshPreferences() -> PreferencesWindowController {
        _ = NSApplication.shared
        return PreferencesWindowController()
    }

    private func viewController(of controller: PreferencesWindowController) throws -> PreferencesViewController {
        try XCTUnwrap(controller.window?.contentViewController as? PreferencesViewController)
    }

    func testOpeningPreferencesFirstTimeReloadsAllExactlyOnce() throws {
        let controller = freshPreferences()
        controller.show(tab: .ai, hotkeyManager: nil)
        defer { controller.window?.close() }
        let prefs = try viewController(of: controller)

        XCTAssertEqual(prefs.reloadAllCount, 1, "viewDidLoad, viewWillAppear and show() each reloaded")
        // The tab selected on open is populated by being built, then left alone by the pass.
        // Before macOS 26 the AI tab is hidden and `select(.ai)` presents General instead.
        let presented: PreferencesTab = PreferencesTab.visibleCases.contains(.ai) ? .ai : .general
        XCTAssertEqual(prefs.paneReloadCounts[presented], 1, "first \(presented) presentation reloaded twice")
        if presented != .ai {
            XCTAssertNil(prefs.paneReloadCounts[.ai], "a hidden AI tab must not be built or read")
        }
    }

    func testFirstAdvancedPresentationDoesNotReloadTwice() throws {
        let controller = freshPreferences()
        controller.show(tab: .advanced, hotkeyManager: nil)
        defer { controller.window?.close() }
        let prefs = try viewController(of: controller)

        XCTAssertEqual(prefs.paneReloadCounts[.advanced], 1)
    }

    func testReopeningVisiblePreferencesStillReloadsOnce() throws {
        let controller = freshPreferences()
        controller.show(tab: .general, hotkeyManager: nil)
        defer { controller.window?.close() }
        let prefs = try viewController(of: controller)
        let before = prefs.reloadAllCount

        controller.show(tab: nil, hotkeyManager: nil)
        XCTAssertEqual(prefs.reloadAllCount, before + 1, "reopening must still refresh current state")

        controller.window?.close()
        controller.show(tab: nil, hotkeyManager: nil)
        XCTAssertEqual(prefs.reloadAllCount, before + 2)
    }

    func testRapidOpenCloseKeepsOneReloadPerOpen() throws {
        let controller = freshPreferences()
        controller.show(tab: .general, hotkeyManager: nil)
        defer { controller.window?.close() }
        let prefs = try viewController(of: controller)
        let before = prefs.reloadAllCount
        for _ in 0..<5 {
            controller.window?.close()
            controller.show(tab: nil, hotkeyManager: nil)
        }
        XCTAssertEqual(prefs.reloadAllCount, before + 5)
    }

    func testReselectingAnAlreadyBuiltLiveTabStillRefreshesIt() throws {
        let controller = freshPreferences()
        controller.show(tab: .advanced, hotkeyManager: nil)
        defer { controller.window?.close() }
        let prefs = try viewController(of: controller)
        prefs.select(.general)
        let before = prefs.paneReloadCounts[.advanced] ?? 0
        prefs.select(.advanced)
        XCTAssertEqual(prefs.paneReloadCounts[.advanced], before + 1, "diagnostics tabs must stay live on select")
    }

    func testHomeChildContainmentAndTabReselectionReload() throws {
        let controller = freshPreferences()
        controller.show(tab: .home, hotkeyManager: nil)
        defer { controller.window?.close() }
        let prefs = try viewController(of: controller)

        XCTAssertEqual(prefs.reloadAllCount, 1)
        XCTAssertEqual(prefs.paneReloadCounts[.home], 1)
        XCTAssertTrue(
            prefs.children.contains { $0 is HomeViewController },
            "HomeViewController must be contained in PreferencesViewController.children once built"
        )

        prefs.select(.general)
        let before = prefs.paneReloadCounts[.home] ?? 0
        prefs.select(.home)
        XCTAssertEqual(prefs.paneReloadCounts[.home], before + 1, "returning to Home must reload it once")
    }

    func testLiveDiagnosticsPaneBuiltAfterTheOpenPassReloadsWhenReselected() throws {
        let controller = freshPreferences()
        controller.show(tab: .general, hotkeyManager: nil)
        defer { controller.window?.close() }
        let prefs = try viewController(of: controller)

        // Advanced is first built after the open's full pass, so it sits in the
        // just-populated set until the next `reloadAll()`. Leaving and returning
        // must still reload a refresh-on-select pane.
        prefs.select(.advanced)
        prefs.select(.general)
        let before = prefs.paneReloadCounts[.advanced] ?? 0
        prefs.select(.advanced)
        XCTAssertEqual(
            prefs.paneReloadCounts[.advanced], before + 1,
            "returning to a live pane built after the open pass must reload it"
        )
    }

    // MARK: - Conflict scan cache

    private func makeStore(_ triggers: [String]) throws -> (SnippetStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("library.json")
        var group = SnippetGroup(name: "G")
        group.snippets = triggers.map {
            SnippetModel(title: $0, triggerKeyword: $0, replacementText: "body \($0)")
        }
        try JSONEncoder().encode(SnippetDocument(groups: [group])).write(to: file)
        return (SnippetStore(fileURL: file), directory)
    }

    func testTriggerConflictsAreComputedOncePerLibraryRevision() throws {
        let (store, directory) = try makeStore([":a", ":a"])
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = TriggerConflictsCache()

        let first = cache.conflicts(in: store, detectionEnabled: true)
        let second = cache.conflicts(in: store, detectionEnabled: true)
        let third = cache.conflicts(in: store, detectionEnabled: true)
        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first, third)
        XCTAssertEqual(cache.computeCount, 1)
    }

    func testTriggerConflictsRecomputeWhenTheLibraryChanges() throws {
        let (store, directory) = try makeStore([":a", ":a"])
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = TriggerConflictsCache()
        XCTAssertFalse(cache.conflicts(in: store, detectionEnabled: true).isEmpty)

        var groups = store.loadGroups()
        groups[0].snippets = [groups[0].snippets[0]]
        XCTAssertEqual(store.saveGroups(groups), .saved)

        XCTAssertTrue(cache.conflicts(in: store, detectionEnabled: true).isEmpty, "stale conflicts served after save")
        XCTAssertEqual(cache.computeCount, 2)
    }

    func testDisabledDetectionNeverScans() throws {
        let (store, directory) = try makeStore([":a", ":a"])
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = TriggerConflictsCache()
        XCTAssertTrue(cache.conflicts(in: store, detectionEnabled: false).isEmpty)
        XCTAssertEqual(cache.computeCount, 0)
        XCTAssertFalse(cache.conflicts(in: store, detectionEnabled: true).isEmpty)
    }

    // MARK: - Formatter cache

    func testStatsFormattersAreBuiltOncePerLanguage() {
        _ = NSApplication.shared
        let cache = LocalizedFormatterCache.shared
        cache.removeAll()
        let localization = LocalizationManager()
        localization.language = .ko
        let formatter = StatsLocalizedFormatter(localization: localization)
        let before = cache.buildCount

        for value in 0..<50 { _ = formatter.number(value) }
        XCTAssertEqual(cache.buildCount - before, 1)
    }

    func testFormatterCacheFollowsLanguageSwitch() {
        _ = NSApplication.shared
        LocalizedFormatterCache.shared.removeAll()
        let localization = LocalizationManager()
        let formatter = StatsLocalizedFormatter(localization: localization)

        localization.language = .en
        let english = formatter.number(1_234_567)
        localization.language = .ja
        let japanese = formatter.relativeDate(Date(timeIntervalSince1970: 0), relativeTo: Date(timeIntervalSince1970: 3_600))
        localization.language = .en
        XCTAssertEqual(formatter.number(1_234_567), english)

        let expected = RelativeDateTimeFormatter()
        expected.locale = Locale(identifier: "ja")
        expected.unitsStyle = .abbreviated
        XCTAssertEqual(
            japanese,
            expected.localizedString(for: Date(timeIntervalSince1970: 0), relativeTo: Date(timeIntervalSince1970: 3_600))
        )
    }

    func testActivityTimestampsShareOneFormatterAndStillFollowLanguage() {
        _ = NSApplication.shared
        LocalizedFormatterCache.shared.removeAll()
        let localization = LocalizationManager()
        let before = LocalizedFormatterCache.shared.buildCount
        let event = ActivityHistoryStore.ActivityEvent(
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            category: .general,
            title: "t",
            details: "d"
        )

        localization.language = .en
        let en = ActivityEventRowPresentation(event: event, localization: localization).timestampText
        _ = ActivityEventRowPresentation(event: event, localization: localization)
        _ = ActivityEventRowPresentation(event: event, localization: localization)
        XCTAssertEqual(LocalizedFormatterCache.shared.buildCount - before, 1)

        localization.language = .ko
        let ko = ActivityEventRowPresentation(event: event, localization: localization).timestampText
        XCTAssertNotEqual(en, ko, "language switch must not serve the previous language's formatter")
        XCTAssertEqual(LocalizedFormatterCache.shared.buildCount - before, 2)
    }

    // MARK: - Activity rows

    func testActivityTableDequeuesRowsByCategoryIdentifier() throws {
        let text = try source("Sources/DevTypeAppCore/ActivityCenterViewController.swift")
        XCTAssertTrue(text.contains("tableView.makeView(withIdentifier: identifier, owner: self)"))
        let row = ActivityEventRowView(
            event: ActivityHistoryStore.ActivityEvent(category: .expansion, title: "T", details: "D"),
            localization: .shared,
            onAction: { _ in }
        )
        XCTAssertEqual(row.identifier, ActivityEventRowView.reuseIdentifier(for: .expansion))
        XCTAssertNotEqual(
            ActivityEventRowView.reuseIdentifier(for: .expansion),
            ActivityEventRowView.reuseIdentifier(for: .voice),
            "the card tint is fixed per row, so categories must not share a reuse queue"
        )
    }

    func testConfiguringARowReplacesEveryFieldAndTheActionButton() throws {
        _ = NSApplication.shared
        let withAction = ActivityHistoryStore.ActivityEvent(
            category: .general, title: "First", details: "one", action: .openLab
        )
        let plain = ActivityHistoryStore.ActivityEvent(category: .general, title: "Second", details: "two")
        let row = ActivityEventRowView(event: withAction, localization: .shared, onAction: { _ in })
        var received: [String] = []

        row.configure(event: plain, localization: .shared, onAction: { received.append($0.title) })
        let labels = descendants(of: row).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(labels.contains("Second"))
        XCTAssertFalse(labels.contains("First"))
        let button = try XCTUnwrap(descendants(of: row).compactMap { $0 as? CapsuleButton }.first)
        XCTAssertTrue(button.isHidden, "a reused row kept the previous event's action button")

        row.configure(event: withAction, localization: .shared, onAction: { received.append($0.title) })
        XCTAssertFalse(button.isHidden)
        button.performClick(nil)
        XCTAssertEqual(received, ["First"], "the button must report the row's current event")
    }

    func testActivityViewWillAppearReloadsTheTableOnce() throws {
        let text = try source("Sources/DevTypeAppCore/ActivityCenterViewController.swift")
        let range = try XCTUnwrap(text.range(of: "override func viewWillAppear()"))
        let body = String(text[range.lowerBound...].prefix(260))
        XCTAssertFalse(body.contains("refreshLocalization()"), "viewWillAppear reloaded twice")
        XCTAssertTrue(body.contains("applyLocalizedChrome()"))
    }

    // MARK: - One-call-site fixes

    func testHomeLoadsGroupsOncePerEditorPresentation() throws {
        let text = try source("Sources/DevTypeAppCore/HomeViewController.swift")
        let count = text.components(separatedBy: "store.loadGroups()").count - 1
        XCTAssertEqual(count, 2, "newSnippetTapped and templatesTapped each read the library once")
        XCTAssertFalse(text.contains("currentGroupID: self.store.loadGroups()"))
        XCTAssertFalse(text.contains("currentGroupID: store.loadGroups()"))
    }

    func testNestedSnippetResolverIsCachedByLibraryRevision() throws {
        let text = try source("Sources/DevTypeAppCore/AppDelegate.swift")
        XCTAssertFalse(text.contains("NestedSnippetResolver(snippets: SnippetStore.shared.loadSnippets())"))
        XCTAssertFalse(text.contains("NestedSnippetResolver(\n            snippets: SnippetStore.shared.loadSnippets()"))
        XCTAssertTrue(text.contains("cached.revision == revision"))
    }

    func testSecretsWindowRestoresItsFrame() throws {
        let text = try source("Sources/DevTypeAppCore/AppDelegate+Secrets.swift")
        let start = try XCTUnwrap(text.range(of: "func openSecretManager(highlightSetup: Bool) {"))
        let end = try XCTUnwrap(text.range(of: "\n    }\n", range: start.upperBound..<text.endIndex))
        let body = String(text[start.lowerBound..<end.upperBound])
        XCTAssertTrue(body.contains("dtRestoreFrame(named: \"DevTypeSecretsWindow\")"))
        XCTAssertFalse(body.contains("window.center()"))
    }

    func testSidebarOutlineRowsAreDequeued() throws {
        let text = try SnippetManagerSource.read()
        let range = try XCTUnwrap(text.range(of: "func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any)"))
        let body = String(text[range.lowerBound...].prefix(500))
        XCTAssertTrue(body.contains("RoundedSelectionRowView.dequeue(from: outlineView, owner: self)"))
        XCTAssertTrue(body.contains("selectionRadius = 7"))
        XCTAssertTrue(body.contains("top: 1, left: 6, bottom: 1, right: 6"))
        XCTAssertFalse(body.contains("RoundedSelectionRowView()"))
    }

    func testSnippetPreviewStopsAtTheFirstNewline() throws {
        XCTAssertEqual(SnippetOneLinePreview.text("hello\nworld"), "hello ↵")
        XCTAssertEqual(SnippetOneLinePreview.text("\nhello"), "")
        XCTAssertEqual(
            SnippetOneLinePreview.text("ab\n" + String(repeating: "c", count: 2_000_000)),
            "ab ↵"
        )
        let long = String(repeating: "a", count: 500)
        XCTAssertEqual(SnippetOneLinePreview.text(long).count, 160)
        let text = try SnippetManagerSource.read()
        XCTAssertTrue(text.contains("SnippetOneLinePreview.text(snippet.replacementText)"))
        XCTAssertFalse(text.contains("replacementText.replacingOccurrences(of: \"\\n\", with: \" ↵ \")"))
    }

    func testLibraryListenerAppliesTheMatcherSnapshotOffMain() throws {
        let text = try source("Sources/DevTypeAppCore/AppDelegate.swift")
        let range = try XCTUnwrap(text.range(of: "func bindSnippetStore()"))
        let body = String(text[range.lowerBound...].prefix(800))
        XCTAssertTrue(body.contains("applySnippetSnapshot(snippets)"))
        XCTAssertFalse(body.contains("EventTapEngine.shared.snippets = snippets"))
    }

    func testOneLibraryToggleReloadsTheOutlineOnce() throws {
        _ = NSApplication.shared
        let (store, directory) = try makeStore([":toggle"])
        defer { try? FileManager.default.removeItem(at: directory) }
        SnippetManagerViewController.libraryOverride = store
        var controller: SnippetManagerViewController? = SnippetManagerViewController()
        defer {
            controller = nil
            SnippetManagerViewController.libraryOverride = nil
        }
        _ = controller?.view
        drainMainQueue()
        XCTAssertEqual(controller?.appliedReloadCount, 1, "appearing applies the library once")
        guard case .saved = controller?.performLibraryToggleForTesting() else {
            XCTFail("toggle must save")
            return
        }
        drainMainQueue()
        XCTAssertEqual(controller?.appliedReloadCount, 2, "one toggle must not reload twice")
        drainMainQueue()
        XCTAssertEqual(controller?.appliedReloadCount, 2, "a later drain must not apply the same revision again")
    }

    // MARK: - Voice HUD mask rasterization

    func testVoiceHUDMaskSkipsRasterizationUnderReduceTransparencyOrLiquidGlass() {
        _ = NSApplication.shared
        defer { ThemeEngine.shared.resetSimulation() }

        let rect = NSRect(x: 0, y: 0, width: 304, height: 68)
        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(reduceTransparency: true, reduceMotion: false)
        )

        var now: CFTimeInterval = 10.0
        let opaqueBlob = LiquidGlassBlobHUDView(
            frame: rect,
            prefersLiquidGlass: false,
            nowProvider: { now }
        )
        defer { opaqueBlob.setAnimationEnabled(false) }

        XCTAssertFalse(opaqueBlob.usesVisualEffectBackdrop)
        XCTAssertFalse(opaqueBlob.hasVisualEffectMask)
        XCTAssertEqual(opaqueBlob.maskRasterizationCount, 0)

        opaqueBlob.setAnimationEnabled(true)
        opaqueBlob.updateAudioLevel(0.6)
        for tick in 1...240 {
            now = 10.0 + Double(tick) / 60.0
            opaqueBlob.stepAnimationTick()
        }

        XCTAssertEqual(
            opaqueBlob.maskRasterizationCount,
            0,
            "Reduce Transparency must never rasterize an NSVisualEffectView mask"
        )
        XCTAssertNotNil(
            opaqueBlob.layer?.mask as? CAShapeLayer,
            "layer?.mask must still clip the HUD silhouette on every frame"
        )

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(reduceTransparency: false, reduceMotion: false)
        )

        var glassNow: CFTimeInterval = 20.0
        let glassBlob = LiquidGlassBlobHUDView(
            frame: rect,
            prefersLiquidGlass: true,
            nowProvider: { glassNow }
        )
        defer { glassBlob.setAnimationEnabled(false) }

        glassBlob.setAnimationEnabled(true)
        glassBlob.updateAudioLevel(0.6)
        for tick in 1...60 {
            glassNow = 20.0 + Double(tick) / 60.0
            glassBlob.stepAnimationTick()
        }

        if glassBlob.isUsingLiquidGlass {
            XCTAssertFalse(glassBlob.usesVisualEffectBackdrop)
            XCTAssertEqual(
                glassBlob.maskRasterizationCount,
                0,
                "Liquid Glass must never rasterize an NSVisualEffectView mask"
            )
        } else {
            XCTAssertTrue(glassBlob.usesVisualEffectBackdrop)
            XCTAssertTrue(glassBlob.hasVisualEffectMask)
        }
    }

    func testVoiceHUDMaskBuildsOnceWhenIdle() {
        _ = NSApplication.shared
        defer { ThemeEngine.shared.resetSimulation() }

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(reduceTransparency: false, reduceMotion: true)
        )

        var now: CFTimeInterval = 100.0
        let blob = LiquidGlassBlobHUDView(
            frame: NSRect(x: 0, y: 0, width: 304, height: 68),
            prefersLiquidGlass: false,
            nowProvider: { now }
        )

        XCTAssertTrue(blob.usesVisualEffectBackdrop)
        XCTAssertTrue(blob.hasVisualEffectMask)
        XCTAssertEqual(blob.maskRasterizationCount, 1, "initial layout should build one idle mask")

        for _ in 0..<20 {
            now += 0.2
            blob.layout()
        }

        XCTAssertEqual(
            blob.maskRasterizationCount,
            1,
            "zero-level idle HUD must reuse its installed mask across repeated layouts"
        )
    }

    func testVoiceHUDMaskRasterizesOnceWhenTheLevelFallsToZeroInsideTheThrottleWindow() {
        typealias Blob = LiquidGlassBlobHUDView
        // Wobbly mask installed 10 ms ago; the level now drops to 0 (Reduce Motion / glow off).
        XCTAssertFalse(
            Blob.canReuseMask(hasValidMask: true, level: 0, lastMaskLevel: 0.3, now: 100.01, lastRasterizedAt: 100.0),
            "a stale non-zero mask must be replaced once the level reaches 0, even inside the throttle window"
        )
        // Once the still mask is installed, zero-level layouts reuse it indefinitely.
        XCTAssertTrue(Blob.canReuseMask(hasValidMask: true, level: 0, lastMaskLevel: 0, now: 500, lastRasterizedAt: 100))
        // Non-zero levels keep the 50 ms throttle.
        XCTAssertTrue(Blob.canReuseMask(hasValidMask: true, level: 0.2, lastMaskLevel: 0.3, now: 100.01, lastRasterizedAt: 100))
        XCTAssertFalse(Blob.canReuseMask(hasValidMask: true, level: 0.2, lastMaskLevel: 0.3, now: 100.06, lastRasterizedAt: 100))
        // No valid mask (size change, rebuilt backdrop) always rasterizes.
        XCTAssertFalse(Blob.canReuseMask(hasValidMask: false, level: 0, lastMaskLevel: 0, now: 100, lastRasterizedAt: 100))
        XCTAssertFalse(Blob.canReuseMask(hasValidMask: true, level: 0, lastMaskLevel: nil, now: 100, lastRasterizedAt: nil))
    }

    func testVoiceHUDMaskRebuildsImmediatelyOnBoundsAndSurfaceChanges() {
        _ = NSApplication.shared
        defer { ThemeEngine.shared.resetSimulation() }

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(reduceTransparency: false, reduceMotion: false)
        )

        var now: CFTimeInterval = 50.0
        let blob = LiquidGlassBlobHUDView(
            frame: NSRect(x: 0, y: 0, width: 304, height: 68),
            prefersLiquidGlass: false,
            nowProvider: { now }
        )

        XCTAssertEqual(blob.maskRasterizationCount, 1)
        XCTAssertTrue(blob.hasVisualEffectMask)

        now += 0.005
        blob.frame = NSRect(x: 0, y: 0, width: 420, height: 112)
        blob.layout()

        XCTAssertEqual(
            blob.maskRasterizationCount,
            2,
            "bounds size changes must bypass the 50 ms throttle"
        )
        XCTAssertTrue(blob.hasVisualEffectMask)

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(reduceTransparency: true, reduceMotion: false)
        )
        XCTAssertFalse(blob.usesVisualEffectBackdrop)
        XCTAssertFalse(blob.hasVisualEffectMask)
        XCTAssertEqual(
            blob.maskRasterizationCount,
            2,
            "switching to opaque fallback must not rasterize a mask"
        )

        now += 0.005
        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(reduceTransparency: false, reduceMotion: false)
        )
        XCTAssertTrue(blob.usesVisualEffectBackdrop)
        XCTAssertTrue(
            blob.hasVisualEffectMask,
            "rebuilt NSVisualEffectView must receive a mask immediately"
        )
        XCTAssertEqual(
            blob.maskRasterizationCount,
            3,
            "restoring the visual effect backdrop must rebuild the mask immediately"
        )
    }

    func testVoiceHUDMaskThrottlesRapidTicksOver240DisplayTicks() {
        _ = NSApplication.shared
        defer { ThemeEngine.shared.resetSimulation() }

        let rect = NSRect(x: 0, y: 0, width: 304, height: 68)

        let baselineStart = CFAbsoluteTimeGetCurrent()
        var baselineMaskCount = 0
        for tick in 0..<240 {
            let path = LiquidBlobGeometry.path(
                in: rect,
                phase: Double(tick) * 0.045,
                audioLevel: 0.5
            )
            _ = LiquidBlobGeometry.maskImage(path: path, size: rect.size)
            baselineMaskCount += 1
        }
        let baselineElapsed = CFAbsoluteTimeGetCurrent() - baselineStart
        XCTAssertEqual(baselineMaskCount, 240)
        XCTAssertGreaterThanOrEqual(baselineElapsed, 0)

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(reduceTransparency: false, reduceMotion: false)
        )

        var now: CFTimeInterval = 0.0
        let effectBlob = LiquidGlassBlobHUDView(
            frame: rect,
            prefersLiquidGlass: false,
            nowProvider: { now }
        )
        defer { effectBlob.setAnimationEnabled(false) }

        effectBlob.setAnimationEnabled(true)
        effectBlob.updateAudioLevel(0.65)

        let initialCount = effectBlob.maskRasterizationCount
        for _ in 0..<10 {
            now += 0.004
            effectBlob.stepAnimationTick()
        }
        XCTAssertEqual(
            effectBlob.maskRasterizationCount,
            initialCount,
            "rapid ticks within 50 ms must reuse the installed mask"
        )

        let beforeEffectCount = effectBlob.maskRasterizationCount
        let effectStart = CFAbsoluteTimeGetCurrent()
        for tick in 1...240 {
            now = 1.0 + Double(tick) / 60.0
            effectBlob.stepAnimationTick()
        }
        let effectElapsed = CFAbsoluteTimeGetCurrent() - effectStart
        let effectBuilds = effectBlob.maskRasterizationCount - beforeEffectCount

        XCTAssertGreaterThan(effectBuilds, 0)
        XCTAssertLessThanOrEqual(
            effectBuilds,
            85,
            "50 ms throttle must bound 240 60 Hz display ticks"
        )
        XCTAssertLessThan(effectBuilds, baselineMaskCount)
        XCTAssertGreaterThanOrEqual(effectElapsed, 0)

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(reduceTransparency: true, reduceMotion: false)
        )

        var opaqueNow: CFTimeInterval = 0.0
        let opaqueBlob = LiquidGlassBlobHUDView(
            frame: rect,
            prefersLiquidGlass: false,
            nowProvider: { opaqueNow }
        )
        defer { opaqueBlob.setAnimationEnabled(false) }

        opaqueBlob.setAnimationEnabled(true)
        opaqueBlob.updateAudioLevel(0.65)

        let opaqueStart = CFAbsoluteTimeGetCurrent()
        for tick in 1...240 {
            opaqueNow = Double(tick) / 60.0
            opaqueBlob.stepAnimationTick()
        }
        let opaqueElapsed = CFAbsoluteTimeGetCurrent() - opaqueStart

        XCTAssertEqual(opaqueBlob.maskRasterizationCount, 0)
        XCTAssertGreaterThanOrEqual(opaqueElapsed, 0)
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 10)
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }
}
