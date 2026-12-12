import XCTest
@testable import ExpanderEngine

final class SupportLinksTests: XCTestCase {
    func testDocumentationURLsUseRepositoryOwnerAndName() {
        let base = "https://github.com/\(UpdateChecker.repositoryOwner)/\(UpdateChecker.repositoryName)"
        XCTAssertEqual(SupportLinks.repositoryURL.absoluteString, base)
        XCTAssertEqual(
            SupportLinks.userGuideURL.absoluteString,
            "\(base)/blob/main/docs/USER_GUIDE.md"
        )
        XCTAssertEqual(
            SupportLinks.supportFAQURL.absoluteString,
            "\(base)/blob/main/SUPPORT.md"
        )
        XCTAssertEqual(
            SupportLinks.permissionsGuideURL.absoluteString,
            "\(base)/blob/main/docs/PERMISSIONS_GUIDE.md"
        )
    }

    func testMacOSDropdownMappingMatchesBugReportTemplateOptions() {
        XCTAssertEqual(
            SupportLinks.macOSDropdownValue(majorVersion: 26, isAppleSilicon: true),
            "macOS 26+ (Apple Silicon - M1/M2/M3/M4)"
        )
        XCTAssertEqual(
            SupportLinks.macOSDropdownValue(majorVersion: 27, isAppleSilicon: true),
            "macOS 26+ (Apple Silicon - M1/M2/M3/M4)"
        )
        XCTAssertEqual(
            SupportLinks.macOSDropdownValue(majorVersion: 26, isAppleSilicon: false),
            "Other (Specify in description)"
        )
        XCTAssertEqual(
            SupportLinks.macOSDropdownValue(majorVersion: 15, isAppleSilicon: true),
            "macOS 15 Sequoia (Apple Silicon)"
        )
        XCTAssertEqual(
            SupportLinks.macOSDropdownValue(majorVersion: 15, isAppleSilicon: false),
            "macOS 15 Sequoia (Intel)"
        )
        XCTAssertEqual(
            SupportLinks.macOSDropdownValue(majorVersion: 14, isAppleSilicon: true),
            "macOS 14 Sonoma (Apple Silicon)"
        )
        XCTAssertEqual(
            SupportLinks.macOSDropdownValue(majorVersion: 14, isAppleSilicon: false),
            "macOS 14 Sonoma (Intel)"
        )
        XCTAssertEqual(
            SupportLinks.macOSDropdownValue(majorVersion: 13, isAppleSilicon: true),
            "Other (Specify in description)"
        )
    }

    func testBugReportURLEncodesQueryParametersForTemplateFields() throws {
        let url = SupportLinks.bugReportURL(
            appVersion: "1.3.0",
            macOSVersion: "macOS 15 Sequoia (Apple Silicon)",
            targetApp: "VS Code & Safari",
            additionalContext: "Attach exported logs.\nLine 2"
        )

        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "github.com")
        XCTAssertEqual(
            components.path,
            "/\(UpdateChecker.repositoryOwner)/\(UpdateChecker.repositoryName)/issues/new"
        )

        let query = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(query["template"], "bug_report.yml")
        XCTAssertEqual(query["version"], "1.3.0")
        XCTAssertEqual(query["macos_version"], "macOS 15 Sequoia (Apple Silicon)")
        XCTAssertEqual(query["target_app"], "VS Code & Safari")
        XCTAssertEqual(query["additional_context"], "Attach exported logs.\nLine 2")
    }

    func testBugReportURLOmitsEmptyOptionalFields() throws {
        let url = SupportLinks.bugReportURL(
            appVersion: "   ",
            macOSVersion: "Other (Specify in description)",
            targetApp: nil,
            additionalContext: "\n\t"
        )

        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let names = Set((components.queryItems ?? []).map(\.name))
        XCTAssertTrue(names.contains("template"))
        XCTAssertTrue(names.contains("macos_version"))
        XCTAssertFalse(names.contains("version"))
        XCTAssertFalse(names.contains("target_app"))
        XCTAssertFalse(names.contains("additional_context"))
    }

    func testBugReportURLCapsAdditionalContextToPreventOversizedURLs() throws {
        let oversized = String(repeating: "x", count: 800 * 1_024)
        let url = SupportLinks.bugReportURL(
            appVersion: "1.3.0",
            macOSVersion: "macOS 15 Sequoia (Apple Silicon)",
            targetApp: nil,
            additionalContext: oversized
        )

        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let contextItem = try XCTUnwrap(
            components.queryItems?.first { $0.name == "additional_context" }?.value
        )
        XCTAssertEqual(contextItem.count, SupportLinks.maximumAdditionalContextCharacters)
        XCTAssertTrue(contextItem.hasSuffix("…"))
        XCTAssertLessThan(url.absoluteString.utf8.count, 4_096)
    }
}
