import AppKit
@testable import DevTypeAppCore
@testable import ExpanderEngine
import XCTest

@MainActor
final class AdaptiveInputOverlayGridPrimitivesTests: XCTestCase {
    private var tempDir: URL?

    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = NSApplication.shared
        WindowContentSizeLock.visibleFrameOverride = nil
        ThemeEngine.shared.resetSimulation()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AdaptivePrimitivesTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
    }

    override func tearDownWithError() throws {
        WindowContentSizeLock.visibleFrameOverride = nil
        ThemeEngine.shared.resetSimulation()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
            self.tempDir = nil
        }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func makeStore(groups: [SnippetGroup] = []) throws -> SnippetStore {
        let dir = try XCTUnwrap(tempDir)
        let store = SnippetStore(
            location: .init(
                fileURL: dir.appendingPathComponent("snippets-\(UUID().uuidString).json"),
                expectsExistingLibrary: false
            ),
            watcherFactory: { _ in nil },
            secretPurgeEnabled: false
        )
        if !groups.isEmpty {
            _ = store.saveGroups(groups)
        }
        return store
    }

    private func descendants(of view: NSView) -> [NSView] {
        var result: [NSView] = []
        for subview in view.subviews {
            result.append(subview)
            result.append(contentsOf: descendants(of: subview))
        }
        return result
    }

    // MARK: - Requirement 1: ThemedSecureTextField

    func testThemedSecureTextFieldScalesFontPlaceholderAndHeightLiveAndPreservesSecurity() {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        weak var weakField: ThemedSecureTextField?
        autoreleasepool {
            let field = ThemedSecureTextField(style: .body, minimumHeight: 24)
            field.setThemedPlaceholder("Enter passphrase")
            field.stringValue = "synthetic-passphrase-value"
            weakField = field

            let baseFontSize = field.font?.pointSize ?? 0
            let basePlaceholderFont = field.placeholderAttributedString?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            let baseHeight = field.intrinsicContentSize.height

            ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

            let scaledFontSize = field.font?.pointSize ?? 0
            let scaledPlaceholderFont = field.placeholderAttributedString?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            let scaledHeight = field.intrinsicContentSize.height

            XCTAssertGreaterThan(scaledFontSize, baseFontSize)
            XCTAssertGreaterThan(scaledPlaceholderFont?.pointSize ?? 0, basePlaceholderFont?.pointSize ?? 0)
            XCTAssertGreaterThan(scaledHeight, baseHeight)
            XCTAssertGreaterThanOrEqual(scaledHeight, 36)

            // Preserves NSSecureTextField security guarantees: never exposes plaintext in AX label/help.
            XCTAssertNotEqual(field.accessibilityLabel(), "synthetic-passphrase-value")
            XCTAssertNotEqual(field.accessibilityHelp(), "synthetic-passphrase-value")
            XCTAssertNotEqual(field.accessibilityValue() as? String, "synthetic-passphrase-value")
        }

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        XCTAssertNil(weakField, "ThemedSecureTextField must deallocate cleanly via weak ThemeEngine registration")
    }

    // MARK: - Requirement 2: VaultPassphraseSheetController, SecretEditorSheet, ConcealableFieldPair

    func testVaultPassphraseSecretEditorAndConcealableFieldPairScaleInputsLive() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        // 1. ConcealableFieldPair
        let pair = ConcealableFieldPair()
        XCTAssertTrue(pair.concealedField is ThemedSecureTextField)
        XCTAssertTrue(pair.revealedField is ThemedTextField)
        let pairBaseConcealedFont = pair.concealedField.font?.pointSize ?? 0
        let pairBaseRevealedFont = pair.revealedField.font?.pointSize ?? 0
        let pairBaseConcealedHeight = pair.concealedField.intrinsicContentSize.height

        // 2. VaultPassphraseSheetController
        let vaultController = VaultPassphraseSheetController(
            mode: .createNew(minimumLength: 8),
            onSubmit: { _, _ in },
            onCancel: {}
        )
        _ = vaultController.view
        XCTAssertTrue(vaultController.passphraseFieldForTesting is ThemedSecureTextField)
        XCTAssertTrue(vaultController.confirmPassphraseFieldForTesting is ThemedSecureTextField)
        let vaultBasePrimaryFont = vaultController.passphraseFieldForTesting.font?.pointSize ?? 0
        let vaultBaseConfirmFont = vaultController.confirmPassphraseFieldForTesting.font?.pointSize ?? 0

        // 3. SecretEditorController
        let store = try makeStore()
        let editor = SecretEditorController(existing: nil, store: store, onDismiss: {})
        _ = editor.view
        XCTAssertTrue(editor.nameField is ThemedTextField)
        XCTAssertTrue(editor.tagsField is ThemedTextField)
        XCTAssertTrue(editor.valueField is ThemedSecureTextField)
        XCTAssertTrue(editor.revealedField is ThemedTextField)
        let editorBaseNameFont = editor.nameField.font?.pointSize ?? 0
        let editorBaseTagsFont = editor.tagsField.font?.pointSize ?? 0
        let editorBaseValueFont = editor.valueField.font?.pointSize ?? 0

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        XCTAssertGreaterThan(pair.concealedField.font?.pointSize ?? 0, pairBaseConcealedFont)
        XCTAssertGreaterThan(pair.revealedField.font?.pointSize ?? 0, pairBaseRevealedFont)
        XCTAssertGreaterThan(pair.concealedField.intrinsicContentSize.height, pairBaseConcealedHeight)

        XCTAssertGreaterThan(vaultController.passphraseFieldForTesting.font?.pointSize ?? 0, vaultBasePrimaryFont)
        XCTAssertGreaterThan(vaultController.confirmPassphraseFieldForTesting.font?.pointSize ?? 0, vaultBaseConfirmFont)

        XCTAssertGreaterThan(editor.nameField.font?.pointSize ?? 0, editorBaseNameFont)
        XCTAssertGreaterThan(editor.tagsField.font?.pointSize ?? 0, editorBaseTagsFont)
        XCTAssertGreaterThan(editor.valueField.font?.pointSize ?? 0, editorBaseValueFont)
    }

    // MARK: - Requirement 3: AdaptiveFloatingPanelLayout

    func testAdaptiveFloatingPanelLayoutScalesClampsReflowsLiveAndDeallocates() {
        let largeScreen = NSRect(x: 0, y: 0, width: 1_440, height: 900)
        let compactScreen = NSRect(x: 0, y: 0, width: 400, height: 320)

        let oneX = ThemeSnapshot(textScale: 1.0)
        let maxX = ThemeSnapshot(textScale: 1.5)

        XCTAssertEqual(
            AdaptiveFloatingPanelLayout.scaledWidth(base: 320, snapshot: oneX, visibleFrame: largeScreen),
            320,
            accuracy: 0.5
        )
        XCTAssertEqual(
            AdaptiveFloatingPanelLayout.scaledWidth(base: 320, snapshot: maxX, visibleFrame: largeScreen),
            480,
            accuracy: 0.5
        )
        XCTAssertEqual(
            AdaptiveFloatingPanelLayout.scaledWidth(
                base: 320,
                snapshot: maxX,
                visibleFrame: compactScreen,
                horizontalInset: 24
            ),
            376,
            accuracy: 0.5
        )

        let clamped = AdaptiveFloatingPanelLayout.clampedFrame(
            NSRect(x: 350, y: 280, width: 500, height: 400),
            to: compactScreen,
            inset: 12
        )
        XCTAssertTrue(compactScreen.contains(clamped), "Clamped frame must stay inside visibleFrame")
        XCTAssertLessThanOrEqual(clamped.width, 376.5)
        XCTAssertLessThanOrEqual(clamped.height, 296.5)

        ThemeEngine.shared.applySimulatedSnapshot(oneX)
        weak var weakLayout: AdaptiveFloatingPanelLayout?
        var reflowSizes: [NSSize] = []

        autoreleasepool {
            let container = NSView()
            container.translatesAutoresizingMaskIntoConstraints = false
            let label = DevTypeTheme.makeLabel(
                "Adaptive panel body copy that wraps cleanly as Dynamic Type scales up.",
                style: .body,
                color: DevTypeTheme.textPrimary,
                wrapping: true
            )
            label.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(label)
            NSLayoutConstraint.activate([
                label.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
                label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
                label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
                label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12)
            ])

            let layout = AdaptiveFloatingPanelLayout(
                containerView: container,
                baseWidth: 300,
                minimumHeight: 80,
                visibleFrameProvider: { largeScreen },
                onReflow: { size, _ in
                    reflowSizes.append(size)
                }
            )
            weakLayout = layout

            XCTAssertEqual(layout.lastMeasuredSize.width, 300, accuracy: 0.5)
            let baseHeight = layout.lastMeasuredSize.height

            ThemeEngine.shared.applySimulatedSnapshot(maxX)
            XCTAssertEqual(layout.lastMeasuredSize.width, 450, accuracy: 0.5)
            XCTAssertGreaterThan(layout.lastMeasuredSize.height, baseHeight)
            XCTAssertGreaterThanOrEqual(reflowSizes.count, 2)
        }

        ThemeEngine.shared.applySimulatedSnapshot(oneX)
        XCTAssertNil(weakLayout, "AdaptiveFloatingPanelLayout must deallocate without manual unregister")
    }

    // MARK: - Requirement 4: ActivityStatusHUDPanel, SecretProtectionPopoverController

    func testActivityStatusHUDPanelScalesWidthReflowsHeightAndClampsToCompactScreen() throws {
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_440, height: 900)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let center = AsyncOperationCenter()
        let hud = ActivityStatusHUDPanel(operationCenter: center)
        defer { hud.orderOut(nil) }

        let opID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "Refining snippet formatting",
                detail: "Step 1 of 2",
                showsInFloatingHUD: true,
                onCancel: {}
            )
        )
        defer { center.finish(id: opID, outcome: .completed) }

        let baseWidth = hud.frame.width
        let baseHeight = hud.frame.height
        XCTAssertEqual(baseWidth, 320, accuracy: 1.0)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        XCTAssertEqual(hud.frame.width, 480, accuracy: 1.0)
        XCTAssertGreaterThan(hud.frame.height, baseHeight)

        // Compact display clamps width inside visibleFrame.
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 400, height: 500)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        XCTAssertLessThanOrEqual(hud.frame.width, 368.5)
    }

    func testSecretProtectionPopoverScalesWidthAndPreferredContentSizeAt15x() throws {
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_440, height: 900)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let suiteName = "devtype.test.popover.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let gate = BiometricGate(authenticator: StubBiometricAuthenticator(), defaults: testDefaults)
        let coordinator = SecretVaultOperationCoordinator(biometricGate: gate, defaults: testDefaults)
        let controller = SecretProtectionPopoverController(
            coordinator: coordinator,
            biometricGate: gate,
            defaults: testDefaults,
            onOpenPreferences: {},
            onDismiss: { _ in }
        )
        _ = controller.view

        let baseSize = controller.preferredContentSize
        XCTAssertEqual(baseSize.width, 300, accuracy: 1.0)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        let scaledSize = controller.preferredContentSize
        XCTAssertEqual(scaledSize.width, 450, accuracy: 1.0)
        XCTAssertGreaterThan(scaledSize.height, baseSize.height)

        // Compact screen clamps width inside visibleFrame.
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 380, height: 500)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        XCTAssertLessThanOrEqual(controller.preferredContentSize.width, 356.5)
    }

    // MARK: - Requirements 4 & 5: InlineSearchPanel, PalettePreviewPaneView, SearchHitCellView

    func testInlineSearchControllerPreviewPaneAndSearchHitCellScaleLiveAt15x() throws {
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_600, height: 1_000)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let snippet = SnippetModel(
            title: "Greeting Template",
            triggerKeyword: ";greet",
            replacementText: "Hello team, please review the updated release notes."
        )
        let group = SnippetGroup(name: "General", snippets: [snippet])
        let store = try makeStore(groups: [group])

        let controller = InlineSearchController(
            store: store,
            loc: .shared,
            onPick: { _ in },
            onCancel: {}
        )
        let panel = FormKeyablePanel(
            contentRect: NSRect(
                x: 100,
                y: 100,
                width: InlineSearchPanel.collapsedPanelWidth,
                height: InlineSearchPanel.panelHeight
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentView = controller.view
        XCTAssertEqual(panel.frame.width, InlineSearchPanel.collapsedPanelWidth, accuracy: 1.0)

        // Configure PalettePreviewPaneView and verify live ThemeReactive font scaling.
        let hit = SearchHit(
            snippet: snippet,
            groupID: group.id,
            groupName: group.name,
            score: 100,
            highlights: [
                SearchHighlight(field: .title, ranges: [0..<5]),
                SearchHighlight(field: .content, ranges: [0..<5])
            ]
        )
        controller.previewPane.configure(for: .snippet(hit), loc: .shared)
        let basePreviewFontSize = controller.previewPane.bodyTextView.font?.pointSize ?? 0

        // Configure SearchHitCellView with highlighted attributed strings and verify live re-render.
        let cell = SearchHitCellView(frame: NSRect(x: 0, y: 0, width: 640, height: 48))
        cell.configureSnippet(with: hit, jumpNumber: 1)
        let baseTitleAttrFont = cell.titleLabel.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let basePreviewAttrFont = cell.previewLabel.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont

        // Broadcast 1.5x theme update.
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        XCTAssertEqual(panel.frame.width, 960, accuracy: 1.0)
        XCTAssertEqual(panel.frame.height, 690, accuracy: 1.0)
        XCTAssertGreaterThan(controller.previewPane.bodyTextView.font?.pointSize ?? 0, basePreviewFontSize)

        let scaledTitleAttrFont = cell.titleLabel.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let scaledPreviewAttrFont = cell.previewLabel.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertGreaterThan(scaledTitleAttrFont?.pointSize ?? 0, baseTitleAttrFont?.pointSize ?? 0)
        XCTAssertGreaterThan(scaledPreviewAttrFont?.pointSize ?? 0, basePreviewAttrFont?.pointSize ?? 0)

        // Toggle preview pane open at 1.5x and confirm expanded width scales and clamps cleanly.
        controller.setPreviewVisible(true, announce: false)
        XCTAssertEqual(panel.frame.width, 1_320, accuracy: 1.0)

        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_024, height: 640)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        XCTAssertLessThanOrEqual(panel.frame.width, 1_000.5)
        XCTAssertLessThanOrEqual(panel.frame.height, 616.5)
    }

    // MARK: - Requirement 6: SecretLockStatusButton Differentiate Without Color Glyph Width

    func testSecretLockStatusButtonReservesScaledGlyphAndChevronWidthAt15x() {
        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(textScale: 1.0, differentiateWithoutColor: false)
        )
        let button = SecretLockStatusButton(text: "Touch ID Protected", tint: DevTypeTheme.statusOrange)
        let baseNoGlyphWidth = button.intrinsicContentSize.width

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(textScale: 1.5, differentiateWithoutColor: false)
        )
        let scaledNoGlyphWidth = button.intrinsicContentSize.width

        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(textScale: 1.5, differentiateWithoutColor: true)
        )
        let scaledWithGlyphWidth = button.intrinsicContentSize.width

        XCTAssertGreaterThan(scaledNoGlyphWidth, baseNoGlyphWidth)
        XCTAssertGreaterThan(
            scaledWithGlyphWidth,
            scaledNoGlyphWidth,
            "Differentiate Without Color glyph must expand intrinsic width at 1.5x"
        )

        // Verify exact rendered span (leading padding + scaled glyph + gap + text + gap + chevron + trailing padding) fits.
        let snapshot = ThemeSnapshot(textScale: 1.5, differentiateWithoutColor: true)
        let font = snapshot.font(for: .micro, weight: .semibold)
        let textWidth = ceil(("Touch ID Protected" as NSString).size(withAttributes: [.font: font]).width)
        let glyphWidth = DevTypeTheme.tintedSymbol(
            "exclamationmark.triangle.fill",
            size: snapshot.scaled(10),
            weight: .semibold,
            color: DevTypeTheme.statusOrange
        ).map { max(11, ceil($0.size.width)) } ?? snapshot.scaled(10)
        let chevronWidth = DevTypeTheme.tintedSymbol(
            "chevron.down",
            size: snapshot.scaled(9),
            weight: .semibold,
            color: DevTypeTheme.statusOrange
        ).map { max(snapshot.scaled(9), ceil($0.size.width)) } ?? snapshot.scaled(9)
        let requiredWidth = 10 + glyphWidth + 6 + textWidth + 5 + chevronWidth + 9
        XCTAssertGreaterThanOrEqual(scaledWithGlyphWidth, requiredWidth - 0.5)
    }

    // MARK: - Requirement 7: AdaptiveMetricGridView, AccessibleMetricCardView, StatsViewController

    func testAdaptiveMetricGridReflowsAndStatsCardsExposeGroupedVoiceOverAndWrappingLabels() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        // Standalone AccessibleMetricCardView grouping contract
        let card = AccessibleMetricCardView(caption: "Total Expansions", value: "42", symbol: "bolt.fill")
        XCTAssertTrue(card.isAccessibilityElement())
        XCTAssertEqual(card.accessibilityRole(), .group)
        XCTAssertEqual(card.accessibilityLabel(), "Total Expansions: 42")
        XCTAssertEqual(card.accessibilityChildren()?.isEmpty, true)
        XCTAssertFalse(card.valueLabel.isAccessibilityElement())
        XCTAssertFalse(card.captionLabel.isAccessibilityElement())

        card.setValue("99")
        XCTAssertEqual(card.accessibilityLabel(), "Total Expansions: 99")

        // StatsViewController adoption
        let unusedSnippets = (1...3).map { index in
            SnippetModel(title: "Unused \(index)", triggerKeyword: ";unused\(index)", replacementText: "Body \(index)")
        }
        let store = try makeStore(groups: [SnippetGroup(name: "Work", snippets: unusedSnippets)])
        let controller = StatsViewController(store: store, localization: .shared)
        _ = controller.view
        controller.refresh()

        let grid = try XCTUnwrap(controller.metricGridForTesting)
        let headerRow = try XCTUnwrap(controller.topHeaderRowForTesting)
        let cards = controller.metricCardsForTesting

        XCTAssertEqual(cards.count, 4)
        XCTAssertEqual(grid.currentColumnCount, 4)
        XCTAssertEqual(grid.rowCount, 1)
        XCTAssertEqual(headerRow.orientation, .horizontal)

        for metricCard in cards {
            XCTAssertTrue(metricCard.isAccessibilityElement())
            XCTAssertEqual(metricCard.accessibilityRole(), .group)
            XCTAssertEqual(metricCard.accessibilityChildren()?.isEmpty, true)
            XCTAssertTrue(metricCard.accessibilityLabel()?.contains(metricCard.captionText) == true)
            XCTAssertTrue(metricCard.accessibilityLabel()?.contains(metricCard.valueText) == true)
        }

        // Verify insight card labels wrap cleanly.
        let insightDesc = LocalizationManager.shared.s("stats.insight.unused.desc", 3)
        let insightLabel = try XCTUnwrap(
            descendants(of: controller.view)
                .compactMap { $0 as? NSTextField }
                .first { $0.stringValue == insightDesc }
        )
        XCTAssertFalse(insightLabel.usesSingleLineMode)
        XCTAssertEqual(insightLabel.lineBreakMode, .byWordWrapping)

        // Broadcast 1.5x scale -> metric grid reflows to 2 columns (2 rows) and header wraps vertically.
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        XCTAssertEqual(grid.currentColumnCount, 2)
        XCTAssertEqual(grid.rowCount, 2)
        XCTAssertEqual(headerRow.orientation, .vertical)
        XCTAssertEqual(headerRow.alignment, .leading)
    }
}
