import CryptoKit
import Foundation
import XCTest
@testable import ExpanderEngine

private final class MockUpdateURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var handlers: [String: (Data, Int)] = [:]

    static func register(url: URL, data: Data, statusCode: Int = 200) {
        lock.lock()
        handlers[url.absoluteString] = (data, statusCode)
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        handlers = [:]
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.lock.lock()
        let entry = Self.handlers[url.absoluteString]
        Self.lock.unlock()

        guard let (data, statusCode) = entry else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }

        if let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": String(data.count)]
        ) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class UpdateInstallerTests: XCTestCase {

    private static let validDeveloperIDRequirement =
        "identifier \"com.devtype.app\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = TEAM123456"

    private static let differentTeamDeveloperIDRequirement =
        "identifier \"com.devtype.app\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = OTHER99999"

    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        MockUpdateURLProtocol.reset()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-update-installer-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        MockUpdateURLProtocol.reset()
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockUpdateURLProtocol.self]
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }

    private func makeRelease(version: String = "2.1.0") throws -> ReleaseInfo {
        let appVersion = try XCTUnwrap(AppVersion(version))
        let tag = "v\(version)"
        let releaseURL = try XCTUnwrap(URL(string: "https://github.com/bharathvbcr/DevType/releases/tag/\(tag)"))
        let dmgURL = try XCTUnwrap(URL(string: "https://github.com/bharathvbcr/DevType/releases/download/\(tag)/DevType-\(version).dmg"))
        let shaURL = try XCTUnwrap(URL(string: "https://github.com/bharathvbcr/DevType/releases/download/\(tag)/DevType-\(version).dmg.sha256"))
        return ReleaseInfo(
            version: appVersion,
            tagName: tag,
            name: "DevType \(tag)",
            notes: "Release notes",
            releaseURL: releaseURL,
            publishedAt: Date(),
            dmgDownloadURL: dmgURL,
            checksumDownloadURL: shaURL
        )
    }

    private func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makeFakeBundle(at url: URL, marker: String, bundleID: String = "com.devtype.app") throws {
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": bundleID]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        try Data(marker.utf8).write(to: contents.appendingPathComponent("marker.txt"))
    }

    private func makeHdiutilPlist(mountPoint: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>system-entities</key>
            <array>
                <dict>
                    <key>mount-point</key>
                    <string>\(mountPoint)</string>
                </dict>
            </array>
        </dict>
        </plist>
        """
    }

    // MARK: - Parsing & policy helpers

    func testParseSHA256FileValidAndMalformed() {
        let digest = String(repeating: "a", count: 64)
        XCTAssertEqual(
            UpdateInstaller.parseSHA256File("\(digest)  DevType-2.1.0.dmg\n", expectedFilename: "DevType-2.1.0.dmg"),
            digest
        )
        XCTAssertEqual(
            UpdateInstaller.parseSHA256File("\(digest.uppercased()) *DevType-2.1.0.dmg", expectedFilename: "DevType-2.1.0.dmg"),
            digest
        )
        XCTAssertNil(
            UpdateInstaller.parseSHA256File("\(digest)  Other.dmg", expectedFilename: "DevType-2.1.0.dmg")
        )
        XCTAssertNil(
            UpdateInstaller.parseSHA256File("not-a-hash  DevType-2.1.0.dmg", expectedFilename: "DevType-2.1.0.dmg")
        )
        XCTAssertNil(
            UpdateInstaller.parseSHA256File("\(digest)  DevType-2.1.0.dmg\nextra line", expectedFilename: "DevType-2.1.0.dmg")
        )
    }

    func testDeveloperIDDesignatedRequirementValidation() {
        XCTAssertTrue(
            UpdateInstaller.isDeveloperIDDesignatedRequirement(Self.validDeveloperIDRequirement)
        )
        XCTAssertFalse(
            UpdateInstaller.isDeveloperIDDesignatedRequirement("cdhash H\"0123456789abcdef\"")
        )
        XCTAssertFalse(
            UpdateInstaller.isDeveloperIDDesignatedRequirement(
                "identifier \"com.other.app\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]"
            )
        )
        XCTAssertFalse(
            UpdateInstaller.isDeveloperIDDesignatedRequirement("identifier \"com.devtype.app\" and anchor trusted")
        )
        XCTAssertFalse(UpdateInstaller.isDeveloperIDDesignatedRequirement(""))
    }

    func testParseMountPointFromHdiutilPlist() {
        let plist = makeHdiutilPlist(mountPoint: "/Volumes/DevType 2.1.0")
        XCTAssertEqual(
            UpdateInstaller.parseMountPoint(fromHdiutilPlist: plist),
            "/Volumes/DevType 2.1.0"
        )
        XCTAssertNil(UpdateInstaller.parseMountPoint(fromHdiutilPlist: "not a plist"))
    }

    func testDetectReadOnlyBundleReasonForAppTranslocation() {
        let translocated = URL(
            fileURLWithPath: "/private/var/folders/ab/cd/T/AppTranslocation/1234/d/DevType.app",
            isDirectory: true
        )
        XCTAssertEqual(
            UpdateInstaller.detectReadOnlyBundleReason(bundleURL: translocated),
            .appTranslocated
        )
    }

    // MARK: - Verification & rejection paths

    func testInstallRejectsChecksumMismatch() async throws {
        let release = try makeRelease()
        let dmgData = Data("fake-dmg-bytes".utf8)
        let wrongDigest = String(repeating: "f", count: 64)
        let checksumData = Data("\(wrongDigest)  DevType-2.1.0.dmg\n".utf8)

        MockUpdateURLProtocol.register(url: try XCTUnwrap(release.dmgDownloadURL), data: dmgData)
        MockUpdateURLProtocol.register(url: try XCTUnwrap(release.checksumDownloadURL), data: checksumData)

        let runningApp = tempRoot.appendingPathComponent("DevType.app", isDirectory: true)
        try makeFakeBundle(at: runningApp, marker: "v1")

        let installer = UpdateInstaller(
            dependencies: UpdateInstaller.Dependencies(
                session: makeMockSession(),
                runCommand: { _, _, _, _ in
                    XCTFail("hdiutil/codesign must never run after a checksum mismatch")
                    return nil
                },
                currentBundleURL: { runningApp },
                detectReadOnlyReason: { _ in nil }
            )
        )

        do {
            _ = try await installer.install(release: release)
            XCTFail("expected checksum mismatch error")
        } catch let error as UpdateInstallError {
            XCTAssertEqual(error, .checksumMismatch(expected: wrongDigest, actual: sha256Hex(of: dmgData)))
        }
    }

    func testInstallRejectsSignatureMismatchAndDetachesDMG() async throws {
        let release = try makeRelease()
        let dmgData = Data("verified-dmg-bytes".utf8)
        let checksumData = Data("\(sha256Hex(of: dmgData))  DevType-2.1.0.dmg\n".utf8)

        MockUpdateURLProtocol.register(url: try XCTUnwrap(release.dmgDownloadURL), data: dmgData)
        MockUpdateURLProtocol.register(url: try XCTUnwrap(release.checksumDownloadURL), data: checksumData)

        let runningApp = tempRoot.appendingPathComponent("Running/DevType.app", isDirectory: true)
        try makeFakeBundle(at: runningApp, marker: "v1")

        let mountDir = tempRoot.appendingPathComponent("MountedVolume", isDirectory: true)
        let mountedApp = mountDir.appendingPathComponent("DevType.app", isDirectory: true)
        try makeFakeBundle(at: mountedApp, marker: "v2")

        let detachExpectation = expectation(description: "hdiutil detach called on verification failure")
        let plistOutput = makeHdiutilPlist(mountPoint: mountDir.path)

        let installer = UpdateInstaller(
            dependencies: UpdateInstaller.Dependencies(
                session: makeMockSession(),
                runCommand: { executable, arguments, _, _ in
                    if executable == "/usr/bin/hdiutil", arguments.first == "attach" {
                        return BoundedProcess.Result(output: plistOutput, exitCode: 0, timedOut: false)
                    }
                    if executable == "/usr/bin/hdiutil", arguments.first == "detach" {
                        detachExpectation.fulfill()
                        return BoundedProcess.Result(output: "", exitCode: 0, timedOut: false)
                    }
                    return BoundedProcess.Result(output: "", exitCode: 0, timedOut: false)
                },
                readDesignatedRequirement: { path in
                    if path == runningApp.path {
                        return Self.validDeveloperIDRequirement
                    }
                    return Self.differentTeamDeveloperIDRequirement
                },
                currentBundleURL: { runningApp },
                detectReadOnlyReason: { _ in nil }
            )
        )

        do {
            _ = try await installer.install(release: release)
            XCTFail("expected designatedRequirementMismatch")
        } catch let error as UpdateInstallError {
            XCTAssertEqual(
                error,
                .designatedRequirementMismatch(
                    expected: Self.validDeveloperIDRequirement,
                    actual: Self.differentTeamDeveloperIDRequirement
                )
            )
        }

        await fulfillment(of: [detachExpectation], timeout: 1.0)
    }

    func testInstallOpensVerifiedDMGWhenBundleIsReadOnly() async throws {
        let release = try makeRelease()
        let dmgData = Data("verified-dmg-bytes".utf8)
        let checksumData = Data("\(sha256Hex(of: dmgData))  DevType-2.1.0.dmg\n".utf8)

        MockUpdateURLProtocol.register(url: try XCTUnwrap(release.dmgDownloadURL), data: dmgData)
        MockUpdateURLProtocol.register(url: try XCTUnwrap(release.checksumDownloadURL), data: checksumData)

        let mountDir = tempRoot.appendingPathComponent("MountedReadOnly", isDirectory: true)
        let mountedApp = mountDir.appendingPathComponent("DevType.app", isDirectory: true)
        try makeFakeBundle(at: mountedApp, marker: "v2")

        let plistOutput = makeHdiutilPlist(mountPoint: mountDir.path)
        let openedDMGBox = LockedBox<URL?>(nil)

        let installer = UpdateInstaller(
            dependencies: UpdateInstaller.Dependencies(
                session: makeMockSession(),
                runCommand: { executable, arguments, _, _ in
                    if executable == "/usr/bin/hdiutil", arguments.first == "attach" {
                        return BoundedProcess.Result(output: plistOutput, exitCode: 0, timedOut: false)
                    }
                    return BoundedProcess.Result(output: "", exitCode: 0, timedOut: false)
                },
                readDesignatedRequirement: { _ in Self.validDeveloperIDRequirement },
                launchSwapHelper: { _ in
                    XCTFail("swap helper must not run for read-only bundle")
                    return -1
                },
                terminateApp: {
                    XCTFail("app must not terminate for read-only fallback")
                },
                openVerifiedDMG: { url in
                    openedDMGBox.set(url)
                    return true
                },
                currentBundleURL: { URL(fileURLWithPath: "/Volumes/DevType/DevType.app", isDirectory: true) },
                detectReadOnlyReason: { _ in .nonWritableLocation }
            )
        )

        let outcome = try await installer.install(release: release)
        guard case .openedVerifiedDMG(let dmgPath, let reason) = outcome else {
            XCTFail("expected openedVerifiedDMG outcome, got \(outcome)")
            return
        }
        XCTAssertEqual(reason, .nonWritableLocation)
        XCTAssertEqual(openedDMGBox.get()?.path, dmgPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dmgPath))
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: dmgPath).deletingLastPathComponent())
    }

    func testInstallSchedulesSwapHelperAndTerminatesOnVerifiedBundle() async throws {
        let release = try makeRelease()
        let dmgData = Data("verified-dmg-bytes".utf8)
        let checksumData = Data("\(sha256Hex(of: dmgData))  DevType-2.1.0.dmg\n".utf8)

        MockUpdateURLProtocol.register(url: try XCTUnwrap(release.dmgDownloadURL), data: dmgData)
        MockUpdateURLProtocol.register(url: try XCTUnwrap(release.checksumDownloadURL), data: checksumData)

        let runningApp = tempRoot.appendingPathComponent("Applications/DevType.app", isDirectory: true)
        try makeFakeBundle(at: runningApp, marker: "v1")

        let mountDir = tempRoot.appendingPathComponent("MountedInstall", isDirectory: true)
        let mountedApp = mountDir.appendingPathComponent("DevType.app", isDirectory: true)
        try makeFakeBundle(at: mountedApp, marker: "v2")

        let plistOutput = makeHdiutilPlist(mountPoint: mountDir.path)
        let helperArgsBox = LockedBox<[String]>([])
        let terminatedBox = LockedBox<Bool>(false)

        let installer = UpdateInstaller(
            dependencies: UpdateInstaller.Dependencies(
                session: makeMockSession(),
                runCommand: { executable, arguments, _, _ in
                    if executable == "/usr/bin/hdiutil", arguments.first == "attach" {
                        return BoundedProcess.Result(output: plistOutput, exitCode: 0, timedOut: false)
                    }
                    return BoundedProcess.Result(output: "", exitCode: 0, timedOut: false)
                },
                readDesignatedRequirement: { _ in Self.validDeveloperIDRequirement },
                launchSwapHelper: { arguments in
                    helperArgsBox.set(arguments)
                    return 4242
                },
                terminateApp: {
                    terminatedBox.set(true)
                },
                currentBundleURL: { runningApp },
                currentPID: { 1234 },
                detectReadOnlyReason: { _ in nil }
            )
        )

        let outcome = try await installer.install(release: release)
        XCTAssertEqual(outcome, .relaunchScheduled(targetBundlePath: runningApp.path))
        XCTAssertTrue(terminatedBox.get())

        let args = helperArgsBox.get()
        XCTAssertEqual(args.count, 11)
        XCTAssertEqual(args[3], "1234")
        XCTAssertEqual(args[4], mountedApp.path)
        XCTAssertEqual(args[5], runningApp.path)
        XCTAssertEqual(args[6], mountDir.path)
        try? FileManager.default.removeItem(atPath: args[7])
    }

    // MARK: - Atomic swap & rollback

    func testPerformStagedSwapRollsBackPreviousBundleOnPostSwapValidationFailure() throws {
        let destApp = tempRoot.appendingPathComponent("Dest/DevType.app", isDirectory: true)
        let sourceApp = tempRoot.appendingPathComponent("Source/DevType.app", isDirectory: true)
        try makeFakeBundle(at: destApp, marker: "original-v1")
        try makeFakeBundle(at: sourceApp, marker: "replacement-v2")

        var validationCalls = 0
        XCTAssertThrowsError(
            try UpdateInstaller.performStagedSwap(
                sourceAppURL: sourceApp,
                destinationURL: destApp,
                validateBundle: { _ in
                    validationCalls += 1
                    // Pass staged validation (call 1), fail post-swap installed validation (call 2).
                    return validationCalls == 1
                }
            )
        ) { error in
            XCTAssertEqual(
                error as? UpdateInstallError,
                .codeSignatureVerificationFailed(reason: "installed bundle validation failed")
            )
        }

        let restoredMarker = try String(
            contentsOf: destApp.appendingPathComponent("Contents/marker.txt"),
            encoding: .utf8
        )
        XCTAssertEqual(restoredMarker, "original-v1", "rollback must restore the previous working bundle")
    }

    func testSwapHelperScriptPassesPOSIXShellSyntaxCheck() throws {
        let result = BoundedProcess.run(
            executable: "/bin/sh",
            arguments: ["-n", "-c", UpdateInstaller.swapHelperScript],
            timeout: 5,
            mergeStandardError: true
        )
        XCTAssertEqual(result?.succeeded, true, "swap helper script must be valid POSIX sh: \(result?.output ?? "")")
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}
