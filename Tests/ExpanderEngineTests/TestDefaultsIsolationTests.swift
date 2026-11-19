import Foundation
import XCTest

/// `UserDefaults.standard` inside a test process must not be the preferences domain every other
/// test process, and every earlier run, shares.
///
/// Without isolation the xctest domain (`com.apple.dt.xctest.tool`) is one file for the whole
/// machine. Parallel workers raced on it, a test killed between its set and its restore left the
/// value behind for the next run (the domain was found holding `AppleLanguages = ja-JP`), and a
/// test could pass or fail depending on what an earlier process had written. `TestWindowShield`
/// gives each process a private defaults suite instead; this fails if that stops being installed.
final class TestDefaultsIsolationTests: XCTestCase {
    private let key = "devtype.tests.isolation.canary"

    override func setUpWithError() throws {
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["DEVTYPE_TEST_SHARED_DEFAULTS"] == "1",
            "DEVTYPE_TEST_SHARED_DEFAULTS=1 uses the shared xctest preferences on purpose"
        )
    }

    /// What the shared per-user domain for this executable holds, bypassing `UserDefaults.standard`.
    private func sharedDomainValue() -> Any? {
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        return CFPreferencesCopyAppValue(key as CFString, kCFPreferencesCurrentApplication)
    }

    func testStandardDefaultsWritesNeverReachTheSharedDomain() {
        UserDefaults.standard.set("written-by-a-test", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }

        XCTAssertEqual(UserDefaults.standard.string(forKey: key), "written-by-a-test", "the test still reads what it wrote")
        XCTAssertNil(sharedDomainValue(), "a test's defaults write reached the xctest domain every process shares")
    }

    func testTheSharedDomainsLanguageIsNotWhatStandardReads() {
        let shared = CFPreferencesCopyAppValue("AppleLanguages" as CFString, kCFPreferencesCurrentApplication)
        UserDefaults.standard.set(["ko-KR"], forKey: "AppleLanguages")
        defer { UserDefaults.standard.removeObject(forKey: "AppleLanguages") }

        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        let after = CFPreferencesCopyAppValue("AppleLanguages" as CFString, kCFPreferencesCurrentApplication)
        XCTAssertEqual(after as? [String], shared as? [String], "setting AppleLanguages in a test changed the shared domain")
    }
}
