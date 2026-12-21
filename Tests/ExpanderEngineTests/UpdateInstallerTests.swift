import Foundation
import XCTest
@testable import ExpanderEngine

final class UpdateInstallerTests: XCTestCase {

    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        UpdateInstaller.resetRelaunchHandoffForTesting()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-installer-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        UpdateInstaller.resetRelaunchHandoffForTesting()
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try? FileManager.default.removeItem(at: UpdateInstaller.pendingCleanLaunchMarkerURL())
        try? FileManager.default.removeItem(at: UpdateInstaller.rollbackCompletedMarkerURL())
        UpdatePreferences.reset()
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func makeFakeAppBundle(
        at url: URL,
        bundleID: String = UpdateInstaller.expectedBundleIdentifier,
        version: String = "1.0.0",
        build: String = "10"
    ) throws {
        let fm = FileManager.default
        let macOSDir = url.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleExecutable": UpdateInstaller.expectedExecutableName,
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: url.appendingPathComponent("Contents/Info.plist"))

        let exeURL = macOSDir.appendingPathComponent(UpdateInstaller.expectedExecutableName)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: exeURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exeURL.path)
    }

    private func mockProcessRunner(
        codesignSucceeds: @escaping @Sendable (String) -> Bool = { _ in true },
        signedByTeam: Bool = true,
        spctlExitCode: Int32 = 0,
        designatedRequirement: @escaping @Sendable (String) -> String? = { _ in nil }
    ) -> UpdateInstaller.ProcessRunner {
        { executablePath, arguments in
            if executablePath == "/usr/bin/ditto", arguments.count == 2 {
                let src = URL(fileURLWithPath: arguments[0])
                let dst = URL(fileURLWithPath: arguments[1])
                try FileManager.default.copyItem(at: src, to: dst)
                return UpdateProcessResult(exitCode: 0)
            }
            if executablePath == "/usr/bin/codesign" {
                let targetPath = arguments.last ?? ""
                if arguments.contains("-R") {
                    XCTAssertTrue(arguments.contains("=\(UpdateInstaller.developerRequirement)"))
                    return UpdateProcessResult(exitCode: signedByTeam ? 0 : 3)
                }
                if arguments.contains("--verify") {
                    return UpdateProcessResult(exitCode: codesignSucceeds(targetPath) ? 0 : 1)
                }
                if arguments.contains("-r-") {
                    guard let requirement = designatedRequirement(targetPath) else {
                        return UpdateProcessResult(exitCode: 1)
                    }
                    return UpdateProcessResult(exitCode: 0, stdout: Data("designated => \(requirement)\n".utf8))
                }
                if arguments.contains("-dvvv") {
                    let output = "Identifier=\(UpdateInstaller.expectedBundleIdentifier)\n"
                    return UpdateProcessResult(exitCode: 0, stderr: Data(output.utf8))
                }
            }
            if executablePath == "/usr/sbin/spctl" {
                return UpdateProcessResult(exitCode: spctlExitCode)
            }
            return UpdateProcessResult(exitCode: 0)
        }
    }

    // MARK: - SHA-256 & URL guards

    func testSHA256HexMatchesKnownVector() throws {
        let fileURL = tempRoot.appendingPathComponent("sample.bin")
        try Data("abc".utf8).write(to: fileURL)
        let digest = try UpdateInstaller.sha256Hex(ofFileAt: fileURL)
        XCTAssertEqual(digest, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testRedirectAllowlistEnforcesGitHubHTTPSOnly() throws {
        let allowed = [
            "https://github.com/bharathvbcr/DevType/releases/download/v1.6.1/DevType-1.6.1.dmg",
            "https://objects.githubusercontent.com/github-production-release-asset/123",
            "https://release-assets.githubusercontent.com/file.dmg"
        ]
        for raw in allowed {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertTrue(UpdateInstaller.isAllowedDownloadRedirectURL(url), raw)
        }

        let rejected = [
            "http://github.com/bharathvbcr/DevType/releases/download/v1.6.1/DevType-1.6.1.dmg",
            "https://evil.example.com/DevType.dmg",
            "https://github.com.evil.example/DevType.dmg",
            "file:///Applications/DevType.app"
        ]
        for raw in rejected {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertFalse(UpdateInstaller.isAllowedDownloadRedirectURL(url), raw)
        }
    }

    func testParsesHdiutilPlistMountPoint() throws {
        let plist: [String: Any] = [
            "system-entities": [
                ["content-hint": "GUID_partition_scheme"],
                ["mount-point": "/Volumes/DevType 1.6.1"]
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let mount = UpdateInstaller.parseHdiutilMountPoint(from: data)
        XCTAssertEqual(mount?.path, "/Volumes/DevType 1.6.1")
    }

    // MARK: - Atomic swap, auto-rollback, and manual rollback

    func testAtomicSwapPreservesPreviousBackupAndManualRollbackRestoresIt() async throws {
        let targetApp = tempRoot.appendingPathComponent("DevType.app", isDirectory: true)
        let sourceApp = tempRoot.appendingPathComponent("StagedSource/DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: targetApp, version: "1.6.0", build: "100")
        try makeFakeAppBundle(at: sourceApp, version: "1.6.1", build: "101")

        let installer = UpdateInstaller(processRunner: mockProcessRunner())
        let expectedVersion = try XCTUnwrap(AppVersion("1.6.1"))
        let digest = String(repeating: "d", count: 64)

        try await installer.installStagedBundle(
            from: sourceApp,
            to: targetApp,
            expectedVersion: expectedVersion,
            verifiedSHA256: digest
        )

        // Installed app is now 1.6.1.
        XCTAssertEqual(
            UpdateInstaller.infoDictionary(at: targetApp)?["CFBundleShortVersionString"] as? String,
            "1.6.1"
        )
        // Verified `.previous` backup holds 1.6.0.
        let backup = await installer.verifiedPreviousBackup(for: targetApp)
        XCTAssertEqual(backup?.version, "1.6.0")
        XCTAssertEqual(UpdatePreferences.installedAssetSHA256, digest)
        XCTAssertEqual(UpdatePreferences.pendingCleanLaunchVersion, "1.6.1")

        // Manual rollback restores 1.6.0 cleanly.
        let restored = try await installer.rollbackToPrevious(targetAppURL: targetApp)
        XCTAssertEqual(restored.version, "1.6.0")
        XCTAssertEqual(
            UpdateInstaller.infoDictionary(at: targetApp)?["CFBundleShortVersionString"] as? String,
            "1.6.0"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: UpdateInstaller.previousBackupURL(for: targetApp).path))
    }

    func testPostInstallValidationFailureAutomaticallyRestoresPreviousBundle() async throws {
        let targetApp = tempRoot.appendingPathComponent("DevType.app", isDirectory: true)
        let sourceApp = tempRoot.appendingPathComponent("StagedSource/DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: targetApp, version: "1.6.0", build: "100")
        try makeFakeAppBundle(at: sourceApp, version: "1.6.1", build: "101")

        // Fail codesign verification only once the bundle is moved to `targetApp` (post-swap).
        let targetPath = targetApp.path
        let installer = UpdateInstaller(
            processRunner: mockProcessRunner(codesignSucceeds: { path in
                path != targetPath
            })
        )
        let expectedVersion = try XCTUnwrap(AppVersion("1.6.1"))

        do {
            try await installer.installStagedBundle(
                from: sourceApp,
                to: targetApp,
                expectedVersion: expectedVersion
            )
            XCTFail("Expected postInstallValidationFailed error")
        } catch let error as UpdateInstallError {
            XCTAssertEqual(error, .postInstallValidationFailed(rolledBack: true))
        }

        // Original 1.6.0 bundle must be back in place.
        XCTAssertEqual(
            UpdateInstaller.infoDictionary(at: targetApp)?["CFBundleShortVersionString"] as? String,
            "1.6.0"
        )
    }

    func testRejectsMismatchedBundleIdentifierBeforeModifyingTarget() async throws {
        let targetApp = tempRoot.appendingPathComponent("DevType.app", isDirectory: true)
        let badSourceApp = tempRoot.appendingPathComponent("StagedSource/DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: targetApp, version: "1.6.0")
        try makeFakeAppBundle(at: badSourceApp, bundleID: "com.evil.other", version: "1.6.1")

        let installer = UpdateInstaller(processRunner: mockProcessRunner())
        do {
            try await installer.installStagedBundle(
                from: badSourceApp,
                to: targetApp,
                expectedVersion: AppVersion("1.6.1")
            )
            XCTFail("Expected invalidBundleIdentity error")
        } catch let error as UpdateInstallError {
            XCTAssertEqual(error, .invalidBundleIdentity(found: "com.evil.other"))
        }

        XCTAssertEqual(
            UpdateInstaller.infoDictionary(at: targetApp)?["CFBundleShortVersionString"] as? String,
            "1.6.0"
        )
    }

    /// The rollback copy must not sit next to the installed bundle: a `DevType.app.previous`
    /// in /Applications is a second, older DevType that Spotlight, Launchpad and the user's
    /// own Finder window all offer to launch, and it stays there forever because nothing
    /// removes it once the update is confirmed.
    func testRollbackBackupLivesInApplicationSupportRatherThanBesideTheInstalledApp() {
        let installed = URL(fileURLWithPath: "/Applications/DevType.app", isDirectory: true)
        let backup = UpdateInstaller.previousBackupURL(for: installed)
        XCTAssertFalse(backup.path.hasPrefix("/Applications/"), backup.path)
        XCTAssertEqual(backup.deletingLastPathComponent().standardizedFileURL, SupportDirectory.updateRollback.standardizedFileURL)
        XCTAssertEqual(backup.lastPathComponent, "DevType.app")
    }

    func testInstallLeavesOnlyTheNewBundleInTheInstallFolder() async throws {
        let installFolder = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        let targetApp = installFolder.appendingPathComponent("DevType.app", isDirectory: true)
        let sourceApp = tempRoot.appendingPathComponent("StagedSource/DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: targetApp, version: "1.6.0", build: "100")
        try makeFakeAppBundle(at: sourceApp, version: "1.6.1", build: "101")
        defer { try? FileManager.default.removeItem(at: UpdateInstaller.previousBackupURL(for: targetApp)) }

        let installer = UpdateInstaller(processRunner: mockProcessRunner())
        try await installer.installStagedBundle(
            from: sourceApp,
            to: targetApp,
            expectedVersion: try XCTUnwrap(AppVersion("1.6.1"))
        )

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: installFolder.path), ["DevType.app"])
        let backup = await installer.verifiedPreviousBackup(for: targetApp)
        XCTAssertEqual(backup?.version, "1.6.0")
    }

    // MARK: - Signing identity

    private static let developerIDRequirement =
        "identifier \"com.devtype.app\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = TEAM123456"

    private static let otherTeamRequirement =
        "identifier \"com.devtype.app\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = OTHER99999"

    func testDeveloperIDDesignatedRequirementValidation() {
        XCTAssertTrue(UpdateInstaller.isDeveloperIDDesignatedRequirement(Self.developerIDRequirement))
        XCTAssertFalse(UpdateInstaller.isDeveloperIDDesignatedRequirement("cdhash H\"0123456789abcdef\""))
        XCTAssertFalse(UpdateInstaller.isDeveloperIDDesignatedRequirement(
            "identifier \"com.other.app\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]"
        ))
        XCTAssertFalse(UpdateInstaller.isDeveloperIDDesignatedRequirement("identifier \"com.devtype.app\" and anchor trusted"))
        XCTAssertFalse(UpdateInstaller.isDeveloperIDDesignatedRequirement(""))
    }

    /// Installs 1.6.1 over 1.6.0 while "running" from `runningApp` with the given requirements.
    private func installWithRequirements(
        running: String?,
        candidate: String?,
        candidateSignedByTeam: Bool = true
    ) async throws -> (target: URL, error: UpdateInstallError?) {
        let runningApp = tempRoot.appendingPathComponent("Running/DevType.app", isDirectory: true)
        let targetApp = tempRoot.appendingPathComponent("Applications/DevType.app", isDirectory: true)
        let sourceApp = tempRoot.appendingPathComponent("StagedSource/DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: runningApp, version: "1.6.0")
        try makeFakeAppBundle(at: targetApp, version: "1.6.0")
        try makeFakeAppBundle(at: sourceApp, version: "1.6.1")
        defer { try? FileManager.default.removeItem(at: UpdateInstaller.previousBackupURL(for: targetApp)) }

        let runningPath = runningApp.path
        let installer = UpdateInstaller(
            processRunner: mockProcessRunner(signedByTeam: candidateSignedByTeam, designatedRequirement: { path in
                path == runningPath ? running : candidate
            }),
            runningAppURL: runningApp
        )
        do {
            try await installer.installStagedBundle(
                from: sourceApp,
                to: targetApp,
                expectedVersion: try XCTUnwrap(AppVersion("1.6.1"))
            )
            return (targetApp, nil)
        } catch let error as UpdateInstallError {
            return (targetApp, error)
        }
    }

    private func installedVersion(_ app: URL) -> String? {
        UpdateInstaller.infoDictionary(at: app)?["CFBundleShortVersionString"] as? String
    }

    func testDeveloperIDSignedAppRefusesAnUpdateSignedByAnotherTeam() async throws {
        let result = try await installWithRequirements(running: Self.developerIDRequirement, candidate: Self.otherTeamRequirement)
        XCTAssertEqual(result.error, .signingIdentityMismatch)
        XCTAssertEqual(installedVersion(result.target), "1.6.0", "the installed bundle must not be touched")
    }

    func testDeveloperIDSignedAppRefusesAnUpdateWhoseRequirementCannotBeRead() async throws {
        let result = try await installWithRequirements(running: Self.developerIDRequirement, candidate: nil)
        XCTAssertEqual(result.error, .signingIdentityMismatch)
        XCTAssertEqual(installedVersion(result.target), "1.6.0")
    }

    func testDeveloperIDSignedAppAcceptsAnUpdateFromTheSameTeam() async throws {
        let result = try await installWithRequirements(running: Self.developerIDRequirement, candidate: Self.developerIDRequirement)
        XCTAssertNil(result.error)
        XCTAssertEqual(installedVersion(result.target), "1.6.1")
    }

    func testAdHocSignedAppAcceptsOnlyAnUpdateFromTheDevTypeTeam() async throws {
        let adHoc = "cdhash H\"0123456789abcdef\""
        let refused = try await installWithRequirements(
            running: adHoc, candidate: Self.otherTeamRequirement, candidateSignedByTeam: false
        )
        XCTAssertEqual(refused.error, .signingIdentityMismatch)
        XCTAssertEqual(installedVersion(refused.target), "1.6.0", "the installed bundle must not be touched")

        try FileManager.default.removeItem(at: tempRoot.appendingPathComponent("Applications"))
        try FileManager.default.removeItem(at: tempRoot.appendingPathComponent("Running"))
        try FileManager.default.removeItem(at: tempRoot.appendingPathComponent("StagedSource"))
        let accepted = try await installWithRequirements(running: adHoc, candidate: Self.developerIDRequirement)
        XCTAssertNil(accepted.error)
        XCTAssertEqual(installedVersion(accepted.target), "1.6.1")
    }

    /// Runs the real `codesign`: a well-formed, intact bundle that nobody at DevType signed.
    func testRealCodesignRefusesAnIntactBundleSignedByNobody() async throws {
        let app = tempRoot.appendingPathComponent("AdHoc/DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: app, version: "1.6.1")
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", "--identifier", UpdateInstaller.expectedBundleIdentifier, app.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)

        let installer = UpdateInstaller(runningAppURL: nil)
        try await installer.validateAppBundle(at: app, expectedVersion: AppVersion("1.6.1"))
        do {
            try await installer.verifyDeveloperSignature(app)
            XCTFail("An ad-hoc signed bundle must be refused")
        } catch let error as UpdateInstallError {
            XCTAssertEqual(error, .signingIdentityMismatch)
        }
    }

    // MARK: - Relaunch helper

    /// Runs the relaunch helper synchronously with a fake opener that records what it opened.
    private func runRelaunchHelper(
        pid: Int32,
        app: URL,
        previous: URL?,
        openerExitCode: Int32 = 0,
        cleanLaunchMarkerURL: URL? = nil,
        rollbackCompletedMarkerURL: URL? = nil,
        watchdogMaxPolls: Int = 5,
        processProbe: String? = nil,
        openerBody: String? = nil
    ) throws -> [String] {
        let log = tempRoot.appendingPathComponent("opened-\(UUID().uuidString).log")
        let opener = tempRoot.appendingPathComponent("fake-open-\(UUID().uuidString)")
        let script = openerBody ?? "#!/bin/sh\nprintf '%s\\n' \"$*\" >> '\(log.path)'\nexit \(openerExitCode)\n"
        try Data(script.utf8).write(to: opener)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: opener.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = UpdateInstaller.relaunchHelperArguments(
            appURL: app,
            previousBackupURL: previous,
            currentPID: pid,
            pollInterval: "0.02",
            maxPolls: 5,
            opener: opener.path,
            cleanLaunchMarkerURL: cleanLaunchMarkerURL,
            rollbackCompletedMarkerURL: rollbackCompletedMarkerURL,
            watchdogMaxPolls: watchdogMaxPolls,
            processProbe: processProbe
        )
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let opened = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        return opened.split(separator: "\n").map(String.init)
    }

    private func exitedPID() throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        return process.processIdentifier
    }

    func testRelaunchHelperGivesUpWhenTheOldProcessOutlivesTheWait() throws {
        let app = tempRoot.appendingPathComponent("DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: app)
        // This test process stays alive for the whole wait, like a vetoed terminate.
        let opened = try runRelaunchHelper(pid: getpid(), app: app, previous: nil)
        XCTAssertEqual(opened, [], "a second instance must not be started while the old one runs")
    }

    func testRelaunchHelperOpensTheAppWithoutForcingANewInstanceOnceTheProcessExits() throws {
        let app = tempRoot.appendingPathComponent("DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: app)
        let opened = try runRelaunchHelper(pid: try exitedPID(), app: app, previous: nil)
        // The fake opener logs every argument, so this also proves no `-n` (force a new instance).
        XCTAssertEqual(opened, [app.path])
    }

    func testRelaunchHelperRestoresTheBackupWhenOpeningTheNewBundleFails() throws {
        let app = tempRoot.appendingPathComponent("DevType.app", isDirectory: true)
        let previous = tempRoot.appendingPathComponent("Rollback/DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: app, version: "1.6.1")
        try makeFakeAppBundle(at: previous, version: "1.6.0")

        let opened = try runRelaunchHelper(pid: try exitedPID(), app: app, previous: previous, openerExitCode: 1)

        XCTAssertEqual(opened, [app.path, app.path], "open once, restore, open again")
        XCTAssertEqual(
            UpdateInstaller.infoDictionary(at: app)?["CFBundleShortVersionString"] as? String,
            "1.6.0"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
    }

    func testInstallWritesCleanLaunchMarkerAndConfirmCleanLaunchClearsBoth() async throws {
        let targetApp = tempRoot.appendingPathComponent("DevType.app", isDirectory: true)
        let sourceApp = tempRoot.appendingPathComponent("StagedSource/DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: targetApp, version: "1.6.0", build: "100")
        try makeFakeAppBundle(at: sourceApp, version: "1.6.1", build: "101")
        defer { try? FileManager.default.removeItem(at: UpdateInstaller.previousBackupURL(for: targetApp)) }

        let installer = UpdateInstaller(processRunner: mockProcessRunner())
        let expectedVersion = try XCTUnwrap(AppVersion("1.6.1"))
        try await installer.installStagedBundle(
            from: sourceApp,
            to: targetApp,
            expectedVersion: expectedVersion
        )

        let markerURL = UpdateInstaller.pendingCleanLaunchMarkerURL()
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerURL.path))
        let markerText = try String(contentsOf: markerURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(markerText, "1.6.1")
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: SupportDirectory.updateRollback.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        UpdateInstaller.confirmCleanLaunch(currentVersion: expectedVersion, markerURL: markerURL)
        XCTAssertNil(UpdatePreferences.pendingCleanLaunchVersion)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: UpdateInstaller.previousBackupURL(for: targetApp).path))
    }

    func testRelaunchHelperRestoresBackupWhenNewBuildExitsImmediatelyWithoutClearingMarker() throws {
        let app = tempRoot.appendingPathComponent("DevType.app", isDirectory: true)
        let rollbackDir = tempRoot.appendingPathComponent("Rollback", isDirectory: true)
        let previous = rollbackDir.appendingPathComponent("DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: app, version: "1.6.1")
        try makeFakeAppBundle(at: previous, version: "1.6.0")

        let exeURL = app.appendingPathComponent("Contents/MacOS/\(UpdateInstaller.expectedExecutableName)")
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: exeURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exeURL.path)

        XCTAssertTrue(UpdateInstaller.writePendingCleanLaunchMarker(version: "1.6.1", in: rollbackDir))
        let marker = UpdateInstaller.pendingCleanLaunchMarkerURL(in: rollbackDir)
        let rollbackMarker = UpdateInstaller.rollbackCompletedMarkerURL(in: rollbackDir)

        let log = tempRoot.appendingPathComponent("opened-\(UUID().uuidString).log")
        let openerBody = """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        "$1/Contents/MacOS/\(UpdateInstaller.expectedExecutableName)" >/dev/null 2>&1 &
        exit 0
        """

        _ = try runRelaunchHelper(
            pid: try exitedPID(),
            app: app,
            previous: previous,
            cleanLaunchMarkerURL: marker,
            rollbackCompletedMarkerURL: rollbackMarker,
            watchdogMaxPolls: 5,
            openerBody: openerBody
        )

        let opened = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(opened, [app.path, app.path], "open crashing build, restore backup, open restored build")
        XCTAssertEqual(installedVersion(app), "1.6.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rollbackMarker.path))
        let recorded = try String(contentsOf: rollbackMarker, encoding: .utf8)
        XCTAssertTrue(recorded.contains("version=1.6.1"), recorded)
    }

    /// A new build that starts, is seen by the watchdog's `ps`, and only then crashes. A fixed
    /// lifetime raced that `ps`: on a loaded machine the build was gone before it was looked for,
    /// which the helper can only report as `startup_timeout`.
    ///
    /// Returns the flag the `ps` shim creates and the `PATH` directory holding the shim. The shim
    /// runs the real `ps`, slowly, so the helper's own detection is what sees the build.
    private func makeBuildThatCrashesOnceSeen(executable: URL) throws -> (seen: URL, shimDirectory: URL) {
        let seen = tempRoot.appendingPathComponent("seen-\(UUID().uuidString)")
        let shimDirectory = tempRoot.appendingPathComponent("bin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: shimDirectory, withIntermediateDirectories: true)
        let shim = shimDirectory.appendingPathComponent("ps")
        try Data("""
        #!/bin/sh
        sleep 0.2
        listing="$(/bin/ps "$@")"
        case "$listing" in *"$TARGET_EXEC"*) : > '\(seen.path)' ;; esac
        printf '%s\\n' "$listing"
        """.utf8).write(to: shim)
        // The loop is bounded so a helper that never looks cannot leave the process behind.
        try Data("""
        #!/bin/sh
        i=0
        while [ ! -f '\(seen.path)' ] && [ "$i" -lt 3000 ]; do sleep 0.01; i=$((i + 1)); done
        exit 1
        """.utf8).write(to: executable)
        for script in [shim, executable] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        }
        return (seen, shimDirectory)
    }

    /// Runs `spawn` with `directory` first on `PATH`, which the spawned helper inherits.
    private func withPathPrefix<T>(_ directory: URL, _ spawn: () throws -> T) rethrows -> T {
        let original = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        setenv("PATH", "\(directory.path):\(original)", 1)
        defer { setenv("PATH", original, 1) }
        return try spawn()
    }

    func testRelaunchHelperRestoresBackupWhenNewBuildCrashesAfterStarting() throws {
        let app = tempRoot.appendingPathComponent("DevType.app", isDirectory: true)
        let rollbackDir = tempRoot.appendingPathComponent("Rollback", isDirectory: true)
        let previous = rollbackDir.appendingPathComponent("DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: app, version: "1.6.1")
        try makeFakeAppBundle(at: previous, version: "1.6.0")

        let exeURL = app.appendingPathComponent("Contents/MacOS/\(UpdateInstaller.expectedExecutableName)")
        let build = try makeBuildThatCrashesOnceSeen(executable: exeURL)

        XCTAssertTrue(UpdateInstaller.writePendingCleanLaunchMarker(version: "1.6.1", in: rollbackDir))
        let marker = UpdateInstaller.pendingCleanLaunchMarkerURL(in: rollbackDir)
        let rollbackMarker = UpdateInstaller.rollbackCompletedMarkerURL(in: rollbackDir)

        let log = tempRoot.appendingPathComponent("opened-\(UUID().uuidString).log")
        let openerBody = """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        "$1/Contents/MacOS/\(UpdateInstaller.expectedExecutableName)" >/dev/null 2>&1 &
        exit 0
        """

        _ = try withPathPrefix(build.shimDirectory) {
            try runRelaunchHelper(
                pid: try exitedPID(),
                app: app,
                previous: previous,
                cleanLaunchMarkerURL: marker,
                rollbackCompletedMarkerURL: rollbackMarker,
                watchdogMaxPolls: 100,
                openerBody: openerBody
            )
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: build.seen.path), "the watchdog saw the build running")
        let opened = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(opened, [app.path, app.path])
        XCTAssertEqual(installedVersion(app), "1.6.0")
        XCTAssertTrue(FileManager.default.fileExists(atPath: rollbackMarker.path))
        let recorded = try String(contentsOf: rollbackMarker, encoding: .utf8)
        XCTAssertTrue(recorded.contains("version=1.6.1"), recorded)
        XCTAssertTrue(recorded.contains("reason=startup_crash"), recorded)
    }

    func testRelaunchHelperExitsCleanlyWhenUpdatedBuildConfirmsCleanLaunch() throws {
        let app = tempRoot.appendingPathComponent("DevType.app", isDirectory: true)
        let rollbackDir = tempRoot.appendingPathComponent("Rollback", isDirectory: true)
        let previous = rollbackDir.appendingPathComponent("DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: app, version: "1.6.1")
        try makeFakeAppBundle(at: previous, version: "1.6.0")

        let expectedVersion = try XCTUnwrap(AppVersion("1.6.1"))
        UpdatePreferences.recordInstalledUpdate(version: expectedVersion, assetSHA256: nil)
        XCTAssertTrue(UpdateInstaller.writePendingCleanLaunchMarker(version: "1.6.1", in: rollbackDir))
        let marker = UpdateInstaller.pendingCleanLaunchMarkerURL(in: rollbackDir)
        let rollbackMarker = UpdateInstaller.rollbackCompletedMarkerURL(in: rollbackDir)

        let log = tempRoot.appendingPathComponent("opened-\(UUID().uuidString).log")
        let launchedFlag = tempRoot.appendingPathComponent("launched-\(UUID().uuidString)")
        let opener = tempRoot.appendingPathComponent("fake-open-\(UUID().uuidString)")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$*\" >> '\(log.path)'\ntouch '\(launchedFlag.path)'\nexit 0\n".utf8).write(to: opener)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: opener.path)

        let probe = tempRoot.appendingPathComponent("fake-probe-\(UUID().uuidString)")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: probe)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: probe.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = UpdateInstaller.relaunchHelperArguments(
            appURL: app,
            previousBackupURL: previous,
            currentPID: try exitedPID(),
            pollInterval: "0.02",
            maxPolls: 5,
            opener: opener.path,
            cleanLaunchMarkerURL: marker,
            rollbackCompletedMarkerURL: rollbackMarker,
            watchdogMaxPolls: 50,
            processProbe: probe.path
        )
        try process.run()

        let deadline = Date().addingTimeInterval(2.0)
        while !FileManager.default.fileExists(atPath: launchedFlag.path), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: launchedFlag.path))

        UpdateInstaller.confirmCleanLaunch(currentVersion: expectedVersion, markerURL: marker)
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 0)
        let opened = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(opened, [app.path])
        XCTAssertEqual(installedVersion(app), "1.6.1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: previous.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollbackMarker.path))
        XCTAssertNil(UpdatePreferences.pendingCleanLaunchVersion)
    }

    func testRelaunchHelperDoesNotFalseRollbackWhileProcessIsStillRunningUnderGatekeeper() throws {
        let app = tempRoot.appendingPathComponent("DevType.app", isDirectory: true)
        let rollbackDir = tempRoot.appendingPathComponent("Rollback", isDirectory: true)
        let previous = rollbackDir.appendingPathComponent("DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: app, version: "1.6.1")
        try makeFakeAppBundle(at: previous, version: "1.6.0")

        XCTAssertTrue(UpdateInstaller.writePendingCleanLaunchMarker(version: "1.6.1", in: rollbackDir))
        let marker = UpdateInstaller.pendingCleanLaunchMarkerURL(in: rollbackDir)
        let rollbackMarker = UpdateInstaller.rollbackCompletedMarkerURL(in: rollbackDir)

        let probe = tempRoot.appendingPathComponent("fake-probe-\(UUID().uuidString)")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: probe)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: probe.path)

        let opened = try runRelaunchHelper(
            pid: try exitedPID(),
            app: app,
            previous: previous,
            openerExitCode: 0,
            cleanLaunchMarkerURL: marker,
            rollbackCompletedMarkerURL: rollbackMarker,
            watchdogMaxPolls: 4,
            processProbe: probe.path
        )

        XCTAssertEqual(opened, [app.path])
        XCTAssertEqual(installedVersion(app), "1.6.1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: previous.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollbackMarker.path))
    }

    func testRelaunchWatchdogOutlastsASlowFirstLaunchAssessment() {
        // The helper rolls back with reason startup_timeout when the new build is never seen
        // running within the watchdog window; a first-launch Gatekeeper assessment of a freshly
        // swapped bundle can take tens of seconds, so the window must be well past the 30 s
        // old-process wait (and at least two minutes at the 0.1 s poll interval).
        XCTAssertEqual(Double(UpdateInstaller.relaunchPollInterval), 0.1)
        XCTAssertGreaterThanOrEqual(Double(UpdateInstaller.relaunchWatchdogMaxPolls) * 0.1, 120)
        XCTAssertGreaterThan(UpdateInstaller.relaunchWatchdogMaxPolls, UpdateInstaller.relaunchMaxPolls)

        let arguments = UpdateInstaller.relaunchHelperArguments(
            appURL: URL(fileURLWithPath: "/Applications/DevType.app"),
            previousBackupURL: URL(fileURLWithPath: "/tmp/Rollback/DevType.app"),
            currentPID: 1
        )
        XCTAssertTrue(arguments.contains(String(UpdateInstaller.relaunchWatchdogMaxPolls)))
    }

    func testConfirmCleanLaunchReportsAndKeepsAMarkerForAnotherVersion() throws {
        let rollbackDir = tempRoot.appendingPathComponent("Rollback", isDirectory: true)
        let marker = UpdateInstaller.pendingCleanLaunchMarkerURL(in: rollbackDir)
        let running = try XCTUnwrap(AppVersion("1.6.0"))

        XCTAssertEqual(UpdateInstaller.confirmCleanLaunch(currentVersion: running, markerURL: marker), .noMarker)

        XCTAssertTrue(UpdateInstaller.writePendingCleanLaunchMarker(version: "1.6.1", in: rollbackDir))
        XCTAssertEqual(
            UpdateInstaller.confirmCleanLaunch(currentVersion: running, markerURL: marker),
            .keptForDifferentVersion(markerVersion: "1.6.1", runningVersion: "1.6.0")
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))

        let updated = try XCTUnwrap(AppVersion("1.6.1"))
        XCTAssertEqual(UpdateInstaller.confirmCleanLaunch(currentVersion: updated, markerURL: marker), .cleared)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testNoteCleanTerminationPreservesMarkerForDifferentVersion() throws {
        let rollbackDir = tempRoot.appendingPathComponent("Rollback", isDirectory: true)
        let marker = UpdateInstaller.pendingCleanLaunchMarkerURL(in: rollbackDir)
        let outgoing = try XCTUnwrap(AppVersion("1.6.0"))

        XCTAssertTrue(UpdateInstaller.writePendingCleanLaunchMarker(version: "1.6.1", in: rollbackDir))
        XCTAssertFalse(UpdateInstaller.isRelaunchHandoffActive)

        UpdateInstaller.noteCleanTermination(currentVersion: outgoing, markerURL: marker)

        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        let markerText = try String(contentsOf: marker, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(markerText, "1.6.1")
    }

    func testNoteCleanTerminationPreservesSameVersionMarkerDuringRelaunchHandoff() throws {
        let app = tempRoot.appendingPathComponent("DevType.app", isDirectory: true)
        let rollbackDir = tempRoot.appendingPathComponent("Rollback", isDirectory: true)
        let previous = rollbackDir.appendingPathComponent("DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: app, version: "1.6.1")
        try makeFakeAppBundle(at: previous, version: "1.6.1")

        XCTAssertTrue(UpdateInstaller.writePendingCleanLaunchMarker(version: "1.6.1", in: rollbackDir))
        let marker = UpdateInstaller.pendingCleanLaunchMarkerURL(in: rollbackDir)
        let sameVersion = try XCTUnwrap(AppVersion("1.6.1"))

        let opener = tempRoot.appendingPathComponent("fake-open-\(UUID().uuidString)")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: opener)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: opener.path)

        // Manual rollback (previousBackupURL: nil) must not activate the watchdog handoff flag.
        let noWatchdogHelper = try UpdateInstaller.spawnRelaunchHelperProcess(
            appURL: app,
            previousBackupURL: nil,
            currentPID: getpid(),
            pollInterval: "0.02",
            maxPolls: 2,
            opener: opener.path
        )
        XCTAssertFalse(UpdateInstaller.isRelaunchHandoffActive)
        noWatchdogHelper.waitUntilExit()

        // Update relaunch (non-nil previousBackupURL) activates handoff and preserves the marker
        // even when a republished release reuses the same CFBundleShortVersionString.
        let watchdogHelper = try UpdateInstaller.spawnRelaunchHelperProcess(
            appURL: app,
            previousBackupURL: previous,
            currentPID: getpid(),
            pollInterval: "0.02",
            maxPolls: 2,
            opener: opener.path
        )
        defer { watchdogHelper.waitUntilExit() }

        XCTAssertTrue(UpdateInstaller.isRelaunchHandoffActive)
        UpdateInstaller.noteCleanTermination(currentVersion: sameVersion, markerURL: marker)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func testNoteCleanTerminationDeletesMatchingMarkerOnCleanEarlyQuit() throws {
        let rollbackDir = tempRoot.appendingPathComponent("Rollback", isDirectory: true)
        let marker = UpdateInstaller.pendingCleanLaunchMarkerURL(in: rollbackDir)
        let launched = try XCTUnwrap(AppVersion("1.6.1"))

        XCTAssertTrue(UpdateInstaller.writePendingCleanLaunchMarker(version: "1.6.1", in: rollbackDir))
        XCTAssertFalse(UpdateInstaller.isRelaunchHandoffActive)

        UpdateInstaller.noteCleanTermination(currentVersion: launched, markerURL: marker)

        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testWatchdogRollsBackBrokenUpdateAfterOutgoingNoteCleanTermination() throws {
        let app = tempRoot.appendingPathComponent("DevType.app", isDirectory: true)
        let rollbackDir = tempRoot.appendingPathComponent("Rollback", isDirectory: true)
        let previous = rollbackDir.appendingPathComponent("DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: app, version: "1.6.1")
        try makeFakeAppBundle(at: previous, version: "1.6.0")

        let exeURL = app.appendingPathComponent("Contents/MacOS/\(UpdateInstaller.expectedExecutableName)")
        let build = try makeBuildThatCrashesOnceSeen(executable: exeURL)

        XCTAssertTrue(UpdateInstaller.writePendingCleanLaunchMarker(version: "1.6.1", in: rollbackDir))
        let marker = UpdateInstaller.pendingCleanLaunchMarkerURL(in: rollbackDir)
        let rollbackMarker = UpdateInstaller.rollbackCompletedMarkerURL(in: rollbackDir)

        let log = tempRoot.appendingPathComponent("opened-\(UUID().uuidString).log")
        let opener = tempRoot.appendingPathComponent("fake-open-\(UUID().uuidString)")
        let openerBody = """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        "$1/Contents/MacOS/\(UpdateInstaller.expectedExecutableName)" >/dev/null 2>&1 &
        exit 0
        """
        try Data(openerBody.utf8).write(to: opener)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: opener.path)

        let quitFlag = tempRoot.appendingPathComponent("quit-\(UUID().uuidString)")
        let outgoingProcess = Process()
        outgoingProcess.executableURL = URL(fileURLWithPath: "/bin/sh")
        outgoingProcess.arguments = ["-c", "while [ ! -f '\(quitFlag.path)' ]; do sleep 0.01; done"]
        try outgoingProcess.run()
        defer {
            if outgoingProcess.isRunning {
                outgoingProcess.terminate()
                outgoingProcess.waitUntilExit()
            }
        }

        let helperProcess = try withPathPrefix(build.shimDirectory) {
            try UpdateInstaller.spawnRelaunchHelperProcess(
                appURL: app,
                previousBackupURL: previous,
                currentPID: outgoingProcess.processIdentifier,
                pollInterval: "0.02",
                maxPolls: 100,
                opener: opener.path,
                watchdogMaxPolls: 100
            )
        }
        defer {
            if helperProcess.isRunning {
                helperProcess.terminate()
                helperProcess.waitUntilExit()
            }
        }

        let outgoingVersion = try XCTUnwrap(AppVersion("1.6.0"))
        UpdateInstaller.noteCleanTermination(currentVersion: outgoingVersion, markerURL: marker)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))

        try Data().write(to: quitFlag)
        outgoingProcess.waitUntilExit()
        helperProcess.waitUntilExit()

        XCTAssertEqual(helperProcess.terminationStatus, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: build.seen.path), "the watchdog saw the build running")
        let opened = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(opened, [app.path, app.path])
        XCTAssertEqual(installedVersion(app), "1.6.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rollbackMarker.path))
        let recorded = try String(contentsOf: rollbackMarker, encoding: .utf8)
        XCTAssertTrue(recorded.contains("version=1.6.1"), recorded)
        XCTAssertTrue(recorded.contains("reason=startup_crash"), recorded)
    }

    func testRelaunchHelperWritesRollbackCompletedMarkerOnOpenerFailure() throws {
        let app = tempRoot.appendingPathComponent("DevType.app", isDirectory: true)
        let rollbackDir = tempRoot.appendingPathComponent("Rollback", isDirectory: true)
        let previous = rollbackDir.appendingPathComponent("DevType.app", isDirectory: true)
        try makeFakeAppBundle(at: app, version: "1.6.1")
        try makeFakeAppBundle(at: previous, version: "1.6.0")

        XCTAssertTrue(UpdateInstaller.writePendingCleanLaunchMarker(version: "1.6.1", in: rollbackDir))
        let marker = UpdateInstaller.pendingCleanLaunchMarkerURL(in: rollbackDir)
        let rollbackMarker = UpdateInstaller.rollbackCompletedMarkerURL(in: rollbackDir)

        let opened = try runRelaunchHelper(
            pid: try exitedPID(),
            app: app,
            previous: previous,
            openerExitCode: 1,
            cleanLaunchMarkerURL: marker,
            rollbackCompletedMarkerURL: rollbackMarker
        )

        XCTAssertEqual(opened, [app.path, app.path])
        XCTAssertEqual(installedVersion(app), "1.6.0")
        XCTAssertTrue(FileManager.default.fileExists(atPath: rollbackMarker.path))
        let recorded = try String(contentsOf: rollbackMarker, encoding: .utf8)
        XCTAssertTrue(recorded.contains("version=1.6.1"), recorded)
        XCTAssertTrue(recorded.contains("reason=open_failed"), recorded)
    }

    func testReconcileAutomaticRollbackUpdatesPreferencesAndSuppressesReinstallLoop() throws {
        let rollbackDir = tempRoot.appendingPathComponent("Rollback", isDirectory: true)
        try FileManager.default.createDirectory(at: rollbackDir, withIntermediateDirectories: true)

        let failedVersion = try XCTUnwrap(AppVersion("1.6.1"))
        let restoredVersion = try XCTUnwrap(AppVersion("1.6.0"))
        let newerVersion = try XCTUnwrap(AppVersion("1.6.2"))
        let failedDigest = String(repeating: "a", count: 64)
        let fixedDigest = String(repeating: "b", count: 64)

        UpdatePreferences.recordInstalledUpdate(version: failedVersion, assetSHA256: failedDigest)
        let rollbackMarker = UpdateInstaller.rollbackCompletedMarkerURL(in: rollbackDir)
        try Data("version=1.6.1\nreason=startup_crash\n".utf8).write(to: rollbackMarker)

        let info = UpdateInstaller.reconcileAutomaticRollbackIfNeeded(
            currentVersion: restoredVersion,
            rollbackDirectory: rollbackDir
        )

        XCTAssertEqual(
            info,
            AutomaticRollbackInfo(
                failedVersion: "1.6.1",
                restoredVersion: "1.6.0",
                reason: .startupCrash
            )
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollbackMarker.path))
        XCTAssertNil(UpdatePreferences.pendingCleanLaunchVersion)
        XCTAssertEqual(UpdatePreferences.installedVersion, "1.6.0")
        XCTAssertNil(UpdatePreferences.installedAssetSHA256)
        XCTAssertTrue(UpdatePreferences.isSkipped(failedVersion, assetSHA256: failedDigest))
        XCTAssertFalse(UpdatePreferences.isSkipped(failedVersion, assetSHA256: fixedDigest))
        XCTAssertFalse(UpdatePreferences.isSkipped(newerVersion))
        XCTAssertNil(
            UpdateInstaller.reconcileAutomaticRollbackIfNeeded(
                currentVersion: restoredVersion,
                rollbackDirectory: rollbackDir
            )
        )
    }

    // MARK: - Offline ReleaseNotesProvider

    func testReleaseNotesProviderLoadsAndBoundsMarkdownFile() throws {
        let notesURL = tempRoot.appendingPathComponent("ReleaseNotes.md")
        try Data("# DevType v1.6.1\n\n- Native updater\n".utf8).write(to: notesURL)

        let loaded = ReleaseNotesProvider.loadReleaseNotes(from: notesURL)
        XCTAssertEqual(loaded, "# DevType v1.6.1\n\n- Native updater")

        let bounded = ReleaseNotesProvider.loadReleaseNotes(from: notesURL, maxCharacters: 10)
        XCTAssertEqual(bounded, "# DevType \n\n…")
    }
}
