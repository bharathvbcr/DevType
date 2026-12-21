import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class EmbeddedModelTableAccessibilityTests: XCTestCase {
    private var previousLanguage: AppLanguage?
    private var previousProviderMode: AIProviderMode?
    private var previousSelectedLocalModelID: String?
    private var tempDirectory: URL?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        previousProviderMode = AIPreferences.providerMode
        previousSelectedLocalModelID = AIPreferences.selectedLocalModelID
        LocalizationManager.shared.language = .en
        DevTypeAccessibility.textScaleOverride = nil
        ThemeEngine.shared.resetSimulation()
    }

    override func tearDown() {
        DevTypeAccessibility.textScaleOverride = nil
        ThemeEngine.shared.resetSimulation()
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        } else {
            LocalizationManager.shared.language = .system
        }
        if let previousProviderMode {
            AIPreferences.providerMode = previousProviderMode
        }
        AIPreferences.selectedLocalModelID = previousSelectedLocalModelID
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
            self.tempDirectory = nil
        }
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeTestCatalog() throws -> [CuratedLocalModel] {
        let qwenURL = try XCTUnwrap(URL(string: "https://huggingface.co/example/qwen.gguf"))
        let llamaURL = try XCTUnwrap(URL(string: "https://huggingface.co/example/llama.gguf"))
        return [
            CuratedLocalModel(
                id: "qwen-test",
                displayName: "Qwen 2.5 3B Instruct",
                quantization: "Q4_K_M",
                parameterSummary: "3B",
                recommendedRAMGB: 8,
                byteCount: 2_104_932_736,
                contextSize: 8_192,
                downloadURL: qwenURL,
                sha256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                filename: "qwen-test.gguf",
                isRecommended: true
            ),
            CuratedLocalModel(
                id: "llama-test",
                displayName: "Llama 3.2 3B Instruct",
                quantization: "Q4_K_M",
                parameterSummary: "3B",
                recommendedRAMGB: 8,
                byteCount: 2_019_377_696,
                contextSize: 8_192,
                downloadURL: llamaURL,
                sha256: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
                filename: "llama-test.gguf",
                isRecommended: false
            )
        ]
    }

    private func makeTestStorage() throws -> (LocalModelStorageManager, [CuratedLocalModel]) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-embedded-model-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectory = dir
        let catalog = try makeTestCatalog()
        let storage = LocalModelStorageManager(catalog: catalog, modelsDirectory: dir)
        return (storage, catalog)
    }

    private func makeRecordingCoordinator(
        recorded: @escaping (String, NSAccessibilityPriorityLevel, Bool) -> Void
    ) -> VoiceOverAnnouncementCoordinator {
        VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0,
            post: recorded,
            schedule: { _, block in
                block()
                return {}
            }
        )
    }

    private func assertNoHorizontalOverflowOrOverlap(
        views: [NSView],
        within container: NSView,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let visible = views.filter { !$0.isHidden }
        let containerWidth = container.bounds.width
        var frames: [(NSView, NSRect)] = []
        for view in visible {
            let rect = view.convert(view.bounds, to: container)
            XCTAssertGreaterThanOrEqual(
                rect.minX,
                -1.0,
                "\(context): view \(view) clipped on leading edge (\(rect))",
                file: file,
                line: line
            )
            XCTAssertLessThanOrEqual(
                rect.maxX,
                containerWidth + 1.0,
                "\(context): view \(view) overflowed trailing edge (\(rect.maxX) > \(containerWidth))",
                file: file,
                line: line
            )
            frames.append((view, rect))
        }

        for lhsIndex in 0..<frames.count {
            for rhsIndex in (lhsIndex + 1)..<frames.count {
                let intersection = frames[lhsIndex].1.intersection(frames[rhsIndex].1)
                if !intersection.isNull {
                    XCTAssertTrue(
                        intersection.width <= 1.0 || intersection.height <= 1.0,
                        "\(context): sibling views overlapped by \(intersection)",
                        file: file,
                        line: line
                    )
                }
            }
        }
    }

    // MARK: - Reduce Motion & Progress Binding

    func testEmbeddedModelCellViewBindsProgressBarAndSuppressesAnimationUnderReduceMotion() throws {
        let model = try XCTUnwrap(try makeTestCatalog().first)
        let cell = EmbeddedModelCellView(frame: NSRect(x: 0, y: 0, width: 520, height: 64))

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: false))
        cell.configure(model: model, state: .verifying, isActive: false)
        XCTAssertTrue(cell.progressBar.isIndeterminate)
        XCTAssertFalse(cell.progressBar.isHidden)
        XCTAssertTrue(
            cell.progressBar.dtIsIndeterminateAnimatingForTesting,
            "Verification progress bar must animate via dtBindIndeterminateProgress when Reduce Motion is off"
        )

        // Enabling Reduce Motion live must stop animation immediately.
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: true))
        XCTAssertFalse(
            cell.progressBar.dtIsIndeterminateAnimatingForTesting,
            "Verification progress bar must stop animating when ThemeSnapshot.reduceMotion is true"
        )

        // Re-configuring in .verifying while Reduce Motion is active stays still.
        cell.configure(model: model, state: .verifying, isActive: false)
        XCTAssertFalse(cell.progressBar.dtIsIndeterminateAnimatingForTesting)

        // Turning Reduce Motion off resumes animation, and leaving .verifying stops it.
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: false))
        XCTAssertTrue(cell.progressBar.dtIsIndeterminateAnimatingForTesting)

        cell.configure(model: model, state: .installed(byteCount: model.byteCount), isActive: true)
        XCTAssertFalse(cell.progressBar.dtIsIndeterminateAnimatingForTesting)
        XCTAssertTrue(cell.progressBar.isHidden)

        cell.configure(model: model, state: .failed("Checksum mismatch"), isActive: false)
        XCTAssertFalse(cell.progressBar.dtIsIndeterminateAnimatingForTesting)
        XCTAssertTrue(cell.progressBar.isHidden)

        // Source guardrail: no raw startAnimation(_:) calls in either file.
        let cellSource = try SourceTree.text("Sources/DevTypeAppCore/Preferences/EmbeddedModelCellView.swift")
        let prefsSource = try SourceTree.text("Sources/DevTypeAppCore/Preferences/AIPreferencesViewController.swift")
        XCTAssertTrue(cellSource.contains("dtBindIndeterminateProgress(isRunning:"))
        XCTAssertFalse(cellSource.contains("startAnimation("))
        XCTAssertFalse(prefsSource.contains("startAnimation("))
    }

    // MARK: - VoiceOver Labels & Row Titles

    func testEmbeddedModelCellViewAccessibilityLabelsIncludeModelDisplayNameAcrossAllStates() throws {
        let model = try XCTUnwrap(try makeTestCatalog().first)
        let cell = EmbeddedModelCellView(frame: NSRect(x: 0, y: 0, width: 520, height: 64))

        let states: [(LocalModelDownloadState, Bool)] = [
            (.notDownloaded, false),
            (.downloading(progress: 0.42), false),
            (.verifying, false),
            (.installed(byteCount: model.byteCount), false),
            (.installed(byteCount: model.byteCount), true),
            (.failed("Network unavailable"), false)
        ]

        for (state, isActive) in states {
            cell.configure(model: model, state: state, isActive: isActive)

            let progressLabel = try XCTUnwrap(cell.progressBar.accessibilityLabel())
            let primaryLabel = try XCTUnwrap(cell.primaryButton.accessibilityLabel())
            let deleteLabel = try XCTUnwrap(cell.deleteButton.accessibilityLabel())
            let rowTitle = try XCTUnwrap(cell.accessibilityTitle())

            XCTAssertTrue(
                progressLabel.contains(model.displayName),
                "progressBar accessibilityLabel '\(progressLabel)' must include '\(model.displayName)' in state \(state)"
            )
            XCTAssertTrue(
                primaryLabel.contains(model.displayName),
                "primaryButton accessibilityLabel '\(primaryLabel)' must include '\(model.displayName)' in state \(state)"
            )
            XCTAssertTrue(
                deleteLabel.contains(model.displayName),
                "deleteButton accessibilityLabel '\(deleteLabel)' must include '\(model.displayName)' in state \(state)"
            )
            XCTAssertTrue(
                rowTitle.contains(model.displayName),
                "row accessibilityTitle '\(rowTitle)' must include '\(model.displayName)' in state \(state)"
            )
            XCTAssertTrue(
                rowTitle.contains(cell.statusLabel.stringValue),
                "row accessibilityTitle '\(rowTitle)' must include status '\(cell.statusLabel.stringValue)' in state \(state)"
            )
        }
    }

    // MARK: - Dedicated VoiceOver Announcement Coordinator

    func testEmbeddedModelAnnouncementCoordinatorPostsOncePerDiscreteTransitionAndIgnoresDownloadTicks() throws {
        let (storage, catalog) = try makeTestStorage()
        let qwen = catalog[0]
        let llama = catalog[1]
        let loc = LocalizationManager.shared

        var modelAnnouncements: [(String, NSAccessibilityPriorityLevel)] = []
        var scanAnnouncements: [(String, NSAccessibilityPriorityLevel)] = []

        let coordinator = makeRecordingCoordinator { message, priority, _ in
            modelAnnouncements.append((message, priority))
        }
        let pane = AIPreferencesViewController(
            featureAvailable: true,
            showExperimentalLappi: false,
            modelStorage: storage,
            embeddedModelAnnouncementCoordinator: coordinator
        )
        pane.statusAnnouncer = PreferencesStatusAnnouncer { message, priority in
            scanAnnouncements.append((message, priority))
        }

        AIPreferences.providerMode = .embeddedLocalLLM
        _ = pane.view
        pane.reload()

        XCTAssertTrue(modelAnnouncements.isEmpty, "Initial load must not emit embedded model announcements")
        XCTAssertTrue(scanAnnouncements.isEmpty, "Initial load must not emit Ollama scan announcements")

        // Intermediate download percentage ticks must only announce once when download starts.
        for progress in [0.05, 0.25, 0.50, 0.85, 0.99] {
            pane.refreshLocalModelsUI(
                statesByID: [qwen.id: .downloading(progress: progress), llama.id: .notDownloaded],
                activeModelID: nil
            )
        }
        XCTAssertEqual(modelAnnouncements.count, 1)
        XCTAssertEqual(modelAnnouncements.last?.0, loc.s("prefs.ai.models.announce.downloading", qwen.displayName))
        XCTAssertEqual(modelAnnouncements.last?.1, .medium)

        // Verification transition announces once.
        pane.refreshLocalModelsUI(
            statesByID: [qwen.id: .verifying, llama.id: .notDownloaded],
            activeModelID: nil
        )
        XCTAssertEqual(modelAnnouncements.count, 2)
        XCTAssertEqual(modelAnnouncements.last?.0, loc.s("prefs.ai.models.announce.verifying", qwen.displayName))

        // Install transition announces once (does not double-announce switch on first install).
        pane.refreshLocalModelsUI(
            statesByID: [qwen.id: .installed(byteCount: qwen.byteCount), llama.id: .notDownloaded],
            activeModelID: qwen.id
        )
        XCTAssertEqual(modelAnnouncements.count, 3)
        XCTAssertEqual(modelAnnouncements.last?.0, loc.s("prefs.ai.models.announce.installed", qwen.displayName))

        // Install second model, then switch active model to it.
        pane.refreshLocalModelsUI(
            statesByID: [
                qwen.id: .installed(byteCount: qwen.byteCount),
                llama.id: .installed(byteCount: llama.byteCount)
            ],
            activeModelID: qwen.id
        )
        XCTAssertEqual(modelAnnouncements.count, 4)
        XCTAssertEqual(modelAnnouncements.last?.0, loc.s("prefs.ai.models.announce.installed", llama.displayName))

        pane.refreshLocalModelsUI(
            statesByID: [
                qwen.id: .installed(byteCount: qwen.byteCount),
                llama.id: .installed(byteCount: llama.byteCount)
            ],
            activeModelID: llama.id
        )
        XCTAssertEqual(modelAnnouncements.count, 5)
        XCTAssertEqual(modelAnnouncements.last?.0, loc.s("prefs.ai.models.announce.switched", llama.displayName))

        // Failure transition announces once with high priority.
        pane.refreshLocalModelsUI(
            statesByID: [
                qwen.id: .failed("Checksum mismatch"),
                llama.id: .installed(byteCount: llama.byteCount)
            ],
            activeModelID: llama.id
        )
        XCTAssertEqual(modelAnnouncements.count, 6)
        XCTAssertEqual(
            modelAnnouncements.last?.0,
            loc.s("prefs.ai.models.announce.failed", qwen.displayName, "Checksum mismatch")
        )
        XCTAssertEqual(modelAnnouncements.last?.1, .high)

        // Deletion transition announces once.
        pane.refreshLocalModelsUI(
            statesByID: [qwen.id: .notDownloaded, llama.id: .notDownloaded],
            activeModelID: nil
        )
        XCTAssertEqual(modelAnnouncements.count, 7)
        XCTAssertEqual(modelAnnouncements.last?.0, loc.s("prefs.ai.models.announce.deleted", llama.displayName))

        // Ollama scan announcements stay isolated on statusAnnouncer.
        pane.applyLocalModelScanResult(["llama3.2"])
        XCTAssertEqual(scanAnnouncements.count, 1)
        XCTAssertEqual(modelAnnouncements.count, 7)
    }

    // MARK: - Dynamic Type Layout & Row Height Invalidation

    func testEmbeddedModelTableRowsAndSummaryRowResizeAndWrapWithoutClippingAtLargeTextScale() throws {
        let (storage, catalog) = try makeTestStorage()
        AIPreferences.providerMode = .embeddedLocalLLM

        let pane = AIPreferencesViewController(
            featureAvailable: true,
            showExperimentalLappi: false,
            modelStorage: storage
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = pane
        let contentView = try XCTUnwrap(window.contentView)

        DevTypeAccessibility.textScaleOverride = 1.0
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        pane.reload()
        contentView.layoutSubtreeIfNeeded()
        pane.view.layoutSubtreeIfNeeded()
        contentView.layoutSubtreeIfNeeded()

        let table = pane.embeddedModelsTableView
        XCTAssertTrue(table.usesAutomaticRowHeights)
        XCTAssertEqual(table.numberOfRows, catalog.count)
        XCTAssertEqual(table.tableColumns.count, 1)

        let baselineRowHeight = table.rect(ofRow: 0).height
        XCTAssertGreaterThan(baselineRowHeight, 0)

        let summaryRow = try XCTUnwrap(pane.outputModesSummaryRowForTesting)
        assertNoHorizontalOverflowOrOverlap(
            views: summaryRow.arrangedViews,
            within: summaryRow,
            context: "summaryRow 1.0x"
        )

        // Scale up to 1.5x Dynamic Type at a compact 520pt width to force wrapping.
        DevTypeAccessibility.textScaleOverride = 1.5
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        window.setContentSize(NSSize(width: 520, height: 640))
        contentView.layoutSubtreeIfNeeded()
        pane.view.layoutSubtreeIfNeeded()
        contentView.layoutSubtreeIfNeeded()

        let scaledRowHeight = table.rect(ofRow: 0).height
        XCTAssertGreaterThan(
            scaledRowHeight,
            baselineRowHeight,
            "Embedded model table rows must grow when ThemeSnapshot.textScale increases to 1.5x"
        )

        if let firstCell = table.view(atColumn: 0, row: 0, makeIfNecessary: false) as? EmbeddedModelCellView {
            firstCell.layoutSubtreeIfNeeded()
            assertNoHorizontalOverflowOrOverlap(
                views: firstCell.flowRow.arrangedViews,
                within: firstCell.flowRow,
                context: "EmbeddedModelCellView 1.5x"
            )
        } else {
            XCTFail("Expected EmbeddedModelCellView for row 0")
        }

        summaryRow.layoutSubtreeIfNeeded()
        assertNoHorizontalOverflowOrOverlap(
            views: summaryRow.arrangedViews,
            within: summaryRow,
            context: "summaryRow 1.5x"
        )

        // Showing progressBar in .downloading must invalidate and grow the row height.
        let heightBeforeProgress = table.rect(ofRow: 0).height
        pane.refreshLocalModelsUI(
            statesByID: [catalog[0].id: .downloading(progress: 0.4), catalog[1].id: .notDownloaded],
            activeModelID: nil
        )
        contentView.layoutSubtreeIfNeeded()
        pane.view.layoutSubtreeIfNeeded()
        contentView.layoutSubtreeIfNeeded()

        let heightWithProgress = table.rect(ofRow: 0).height
        XCTAssertGreaterThanOrEqual(
            heightWithProgress,
            heightBeforeProgress,
            "Showing progressBar must update row height without clipping"
        )
    }
}
