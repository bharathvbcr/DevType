import AppKit
import ExpanderEngine
import Foundation
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class PermissionOnboardingTests: XCTestCase {
    func testIdentityBlockHiddenOnCleanPackagedInstall() {
        XCTAssertFalse(
            PermissionOnboardingController.shouldShowIdentityBlock(
                isPackaged: true,
                hasDuplicateSiblings: false,
                hasDualInstall: false,
                hasStaleLegacyBundle: false
            )
        )
    }

    func testIdentityBlockShownWhenAnyInstallAnomalyExists() {
        XCTAssertTrue(
            PermissionOnboardingController.shouldShowIdentityBlock(
                isPackaged: false,
                hasDuplicateSiblings: false,
                hasDualInstall: false,
                hasStaleLegacyBundle: false
            )
        )
        XCTAssertTrue(
            PermissionOnboardingController.shouldShowIdentityBlock(
                isPackaged: true,
                hasDuplicateSiblings: true,
                hasDualInstall: false,
                hasStaleLegacyBundle: false
            )
        )
        XCTAssertTrue(
            PermissionOnboardingController.shouldShowIdentityBlock(
                isPackaged: true,
                hasDuplicateSiblings: false,
                hasDualInstall: true,
                hasStaleLegacyBundle: false
            )
        )
        XCTAssertTrue(
            PermissionOnboardingController.shouldShowIdentityBlock(
                isPackaged: true,
                hasDuplicateSiblings: false,
                hasDualInstall: false,
                hasStaleLegacyBundle: true
            )
        )
    }

    func testEscapeDismissesOnboardingAcrossAllStepsWithoutBindingTertiaryButton() {
        _ = NSApplication.shared
        for step in PermissionOnboardingController.Step.allCases {
            var finishedCount = 0
            let controller = PermissionOnboardingController {
                finishedCount += 1
            }
            let window = NSWindow(contentViewController: controller)
            window.setContentSize(NSSize(width: 620, height: 640))
            _ = controller.view
            controller.setStepForTesting(step)

            XCTAssertEqual(
                controller.tertiaryButtonKeyEquivalentForTesting,
                "",
                "tertiaryButton must not bind Escape on step \(step)"
            )
            XCTAssertTrue(
                controller.footerHintTextForTesting.contains("⌘⇧P"),
                "Footer hint should direct users to Permission Recovery (⌘⇧P) on step \(step)"
            )

            controller.cancelOperation(nil)

            XCTAssertEqual(
                finishedCount,
                1,
                "cancelOperation(_:) must invoke onFinished on step \(step)"
            )
            XCTAssertFalse(
                window.isVisible,
                "cancelOperation(_:) must close the onboarding window on step \(step)"
            )
        }
    }

    func testFooterRecoveryHintResolvesInAllLanguages() {
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            let hint = table["onboarding.footer.recoveryHint"] ?? ""
            XCTAssertFalse(hint.isEmpty, "\(language.rawValue) missing onboarding.footer.recoveryHint")
            XCTAssertTrue(
                hint.contains("⌘⇧P"),
                "\(language.rawValue) onboarding.footer.recoveryHint must mention ⌘⇧P"
            )
        }
    }

    func testVisibleOnboardingCopyAvoidsEngineeringJargonInAllLanguages() {
        let forbiddenTerms = [
            "AX inject",
            "AX-only",
            "AX のみ",
            "AX 전용",
            "HID",
            "TCC",
            "degraded",
            "縮退",
            "축소",
            "code signature hash",
            "コード署名ハッシュ",
            "코드 서명 해시",
            "fail-closed",
            "Privacy_PostEvent"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            let visibleOnboarding = table.filter { key, _ in
                key.hasPrefix("onboarding.") && !key.hasPrefix("onboarding.identity.")
            }
            XCTAssertFalse(visibleOnboarding.isEmpty)
            for (key, value) in visibleOnboarding {
                for term in forbiddenTerms {
                    XCTAssertFalse(
                        value.localizedCaseInsensitiveContains(term),
                        "[\(language.rawValue)] \(key) still contains engineering jargon \"\(term)\": \(value)"
                    )
                }
            }
        }
    }

    func testOnboardingSourceDecouplesEscapeAndOmitsStaleMismatchGuidance() throws {
        let onboarding = try SourceTree.text("Sources/DevTypeAppCore/PermissionOnboardingController.swift")
        XCTAssertTrue(onboarding.contains("override func cancelOperation(_ sender: Any?)"))
        XCTAssertFalse(onboarding.contains("tertiaryButton.keyEquivalent = \"\\u{1b}\""))
        XCTAssertFalse(onboarding.contains("permissionCopy.staleLegacyBundleIdGuidance"))
    }
}
