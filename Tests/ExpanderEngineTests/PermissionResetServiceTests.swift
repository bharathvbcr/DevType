import XCTest
@testable import ExpanderEngine

/// The runner is always a fake: these tests must never run the real `tccutil`.
final class PermissionResetServiceTests: XCTestCase {
    private struct Call: Equatable {
        let executable: String
        let arguments: [String]
    }

    func testEveryPermissionMapsToItsOwnService() {
        let expected: [(PermissionKind, String)] = [
            (.accessibility, "Accessibility"),
            (.inputMonitoring, "ListenEvent"),
            (.postEvent, "PostEvent"),
            (.microphone, "Microphone"),
            (.speechRecognition, "SpeechRecognition")
        ]
        XCTAssertEqual(expected.count, PermissionKind.allCases.count)
        for (kind, service) in expected {
            XCTAssertEqual(PermissionResetService.tccServiceName(for: kind), service)
        }
    }

    func testResetNamesTheBundleInEveryCall() throws {
        var calls: [Call] = []
        let service = try XCTUnwrap(PermissionResetService(bundleID: "com.devtype.app") { executable, arguments in
            calls.append(Call(executable: executable, arguments: arguments))
            return true
        })

        let outcome = service.reset([.postEvent, .inputMonitoring, .accessibility])

        XCTAssertEqual(calls, ["Accessibility", "ListenEvent", "PostEvent"].map {
            Call(executable: "/usr/bin/tccutil", arguments: ["reset", $0, "com.devtype.app"])
        })
        XCTAssertEqual(outcome.succeeded, [.accessibility, .inputMonitoring, .postEvent])
        XCTAssertTrue(outcome.isComplete)
    }

    func testPartialFailureKeepsGoingAndReportsWhatFailed() throws {
        let service = try XCTUnwrap(PermissionResetService(bundleID: "com.devtype.app") { _, arguments in
            arguments[1] != "Accessibility"
        })

        let outcome = service.reset([.accessibility, .inputMonitoring])

        XCTAssertEqual(outcome.failed, [.accessibility])
        XCTAssertEqual(outcome.succeeded, [.inputMonitoring])
        XCTAssertFalse(outcome.isComplete)
    }

    func testNothingToResetIsNotASuccess() throws {
        let service = try XCTUnwrap(PermissionResetService(bundleID: "com.devtype.app") { _, _ in
            XCTFail("nothing should run")
            return true
        })
        XCTAssertFalse(service.reset([]).isComplete)
    }

    /// `tccutil reset <service>` with no bundle ID resets the permission for every app.
    func testRefusesAMissingOrImplausibleBundleID() {
        for bundleID in [nil, "", " ", "DevType", "-com.devtype.app", "com.devtype app", ".com"] {
            XCTAssertNil(PermissionResetService(bundleID: bundleID) { _, _ in true }, bundleID ?? "nil")
        }
    }

    func testRefusesAnUnpackagedBinary() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-reset-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try XCTUnwrap(Bundle(url: directory))
        XCTAssertNil(PermissionResetService.forRunningApp(bundle: bundle))
    }

    func testGuidanceNamesTheButtonNotTheDeveloperScript() {
        let loc = LocalizationManager()
        for language in [AppLanguage.en, .ko, .ja] {
            loc.language = language
            let guidance = PermissionCopy.localized(using: loc).staleTCCRecordGuidance
            XCTAssertTrue(guidance.contains(loc.s("permission.reset.button")), "\(language)")
            XCTAssertFalse(guidance.contains("reset-tcc.sh"), "\(language)")
        }
        XCTAssertFalse(PermissionCopy.staleTCCRecordGuidance.contains("reset-tcc.sh"))
    }
}
