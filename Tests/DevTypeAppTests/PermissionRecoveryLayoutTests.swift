import AppKit
import XCTest
import SourceTreeTestSupport
@testable import DevTypeAppCore

/// Regression coverage for permission UI defects that are otherwise only visible after the
/// window has shipped. These checks intentionally exercise DevType's real minimum/default size.
final class PermissionRecoveryLayoutTests: XCTestCase {
    func testPermissionRecoveryLabelsFitAtDefaultWindowSize() {
        _ = NSApplication.shared
        let controller = PermissionRecoveryController()
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        PermissionRecoveryWindowLayout.apply(to: window)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        XCTAssertNotNil(controller.hostingController)
        XCTAssertFalse(controller.viewModel.summaryText.isEmpty)
        XCTAssertFalse(controller.viewModel.guidanceText.isEmpty)
        XCTAssertGreaterThanOrEqual(controller.view.bounds.width, PermissionRecoveryWindowLayout.minimumContentSize.width)
        XCTAssertGreaterThanOrEqual(controller.view.bounds.height, PermissionRecoveryWindowLayout.minimumContentSize.height)

        let rows = [
            controller.viewModel.accessibilityRow,
            controller.viewModel.inputMonitoringRow,
            controller.viewModel.postEventRow
        ]
        for row in rows {
            XCTAssertTrue(row.openAccessibilityLabel.contains(row.title))
            XCTAssertTrue(row.requestAccessibilityLabel.contains(row.title))
        }
        XCTAssertEqual(Set(rows.map(\.requestAccessibilityLabel)).count, 3)
    }

    func testPermissionRequestButtonsAreVisiblyDisabledDuringSettle() {
        XCTAssertEqual(
            PermissionRequestButtonPresentation.resolve(
                isGranted: false,
                requestInFlight: false
            ),
            PermissionRequestButtonPresentation(isGranted: false, isEnabled: true)
        )
        XCTAssertEqual(
            PermissionRequestButtonPresentation.resolve(
                isGranted: false,
                requestInFlight: true
            ),
            PermissionRequestButtonPresentation(isGranted: false, isEnabled: false)
        )
        XCTAssertEqual(
            PermissionRequestButtonPresentation.resolve(
                isGranted: true,
                requestInFlight: false
            ),
            PermissionRequestButtonPresentation(isGranted: true, isEnabled: false)
        )
    }

    func testPermissionRecoveryWindowCannotResizeBelowUsableContentBounds() {
        _ = NSApplication.shared
        let window = NSWindow()

        PermissionRecoveryWindowLayout.apply(to: window)

        XCTAssertEqual(window.contentMinSize, NSSize(width: 560, height: 520))
        XCTAssertEqual(window.contentView?.frame.size, NSSize(width: 640, height: 720))
    }

    func testRecoveryWindowOwnsPersistentTapFailureWithoutStackingAModalAlert() throws {
        let delegate = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate.swift")
        let alertBody = try SourceTree.functionBody("func presentTapFailedAlert()", in: delegate)

        XCTAssertTrue(delegate.contains("var isPermissionRecoveryVisible: Bool"))
        XCTAssertTrue(alertBody.contains("isOnboardingVisible || isPermissionRecoveryVisible"))
    }

    /// A misspelled or unavailable SF Symbol becomes a blank badge with no visible fallback.
    /// Scan every direct `symbol:` literal in the app-core UI so the whole class of defect stays
    /// fixed rather than pinning the test to the one spelling that exposed it.
    func testEveryDirectUISymbolLiteralRenders() throws {
        let sourceRoot = SourceTree.root.appendingPathComponent("Sources/DevTypeAppCore", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(
            at: sourceRoot,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" }
        let regex = try NSRegularExpression(pattern: #"\bsymbol:\s*\"([^\"]+)\""#)

        var checked = Set<String>()
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let range = NSRange(source.startIndex..., in: source)
            for match in regex.matches(in: source, range: range) {
                guard let capture = Range(match.range(at: 1), in: source) else { continue }
                checked.insert(String(source[capture]))
            }
        }

        XCTAssertFalse(checked.isEmpty)
        for symbol in checked.sorted() {
            XCTAssertNotNil(
                NSImage(systemSymbolName: symbol, accessibilityDescription: nil),
                "UI symbol does not render on the deployment system: \(symbol)"
            )
        }
    }
}
