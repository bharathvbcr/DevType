import XCTest
@testable import ExpanderEngine

final class AppBundleRelocatorTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-relocator-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    @discardableResult
    private func makeFakeBundle(at url: URL, marker: String = "v2") throws -> URL {
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let infoPlist = contents.appendingPathComponent("Info.plist")
        try "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>Marker</key><string>\(marker)</string></dict></plist>"
            .write(to: infoPlist, atomically: true, encoding: .utf8)
        return url
    }

    private func marker(at bundleURL: URL) throws -> String {
        let infoPlist = bundleURL.appendingPathComponent("Contents/Info.plist")
        return try String(contentsOf: infoPlist, encoding: .utf8)
    }

    // MARK: - BundleInstallState

    func testBundleInstallStateClassifiesPreferredRelocatedAndUnpackagedPaths() {
        let home = "/Users/tester"
        XCTAssertEqual(
            ProcessIdentity.classifyBundleInstallState(
                bundlePath: "/Applications/DevType.app",
                homeDirectory: home
            ),
            .installedAtPreferredPath
        )
        XCTAssertEqual(
            ProcessIdentity.classifyBundleInstallState(
                bundlePath: "/Users/tester/Applications/DevType.app",
                homeDirectory: home
            ),
            .installedAtPreferredPath
        )
        XCTAssertEqual(
            ProcessIdentity.classifyBundleInstallState(
                bundlePath: "/Users/tester/Downloads/DevType.app",
                homeDirectory: home
            ),
            .relocatedAppBundle
        )
        XCTAssertEqual(
            ProcessIdentity.classifyBundleInstallState(
                bundlePath: "/Volumes/DevType/DevType.app",
                homeDirectory: home
            ),
            .relocatedAppBundle
        )
        XCTAssertEqual(
            ProcessIdentity.classifyBundleInstallState(
                bundlePath: "/private/var/folders/xx/abc/T/AppTranslocation/1234/d/DevType.app",
                homeDirectory: home
            ),
            .relocatedAppBundle
        )
        XCTAssertEqual(
            ProcessIdentity.classifyBundleInstallState(
                bundlePath: "/Users/tester/DevType/.build/DevType.app",
                homeDirectory: home
            ),
            .relocatedAppBundle
        )
        XCTAssertEqual(
            ProcessIdentity.classifyBundleInstallState(
                bundlePath: "/tmp/build/DevType",
                homeDirectory: home
            ),
            .unpackaged
        )
        XCTAssertEqual(
            ProcessIdentity.classifyBundleInstallState(
                isPackaged: false,
                bundlePath: "/Applications/DevType.app",
                homeDirectory: home
            ),
            .unpackaged
        )
    }

    func testRelocatedAppBundleWarningMatchesClassifierAcrossLanguages() throws {
        let home = "/Users/tester"
        XCTAssertNil(
            ProcessIdentity.relocatedAppBundleWarning(
                bundlePath: "/Applications/DevType.app",
                homeDirectory: home
            )
        )
        XCTAssertNil(
            ProcessIdentity.relocatedAppBundleWarning(
                bundlePath: "/tmp/build/DevType",
                homeDirectory: home
            )
        )
        let englishWarning = try XCTUnwrap(
            ProcessIdentity.relocatedAppBundleWarning(
                bundlePath: "/Users/tester/Downloads/DevType.app",
                homeDirectory: home
            )
        )
        XCTAssertTrue(englishWarning.contains("/Users/tester/Downloads/DevType.app"))
        XCTAssertTrue(englishWarning.contains(ProcessIdentity.preferredInstalledAppPath))

        for language in AppLanguage.concreteCases {
            let loc = LocalizationManager()
            loc.language = language
            let copy = PermissionCopy.localized(using: loc)
            let warning = try XCTUnwrap(
                copy.relocatedAppBundleWarning(
                    bundlePath: "/Users/tester/Downloads/DevType.app",
                    homeDirectory: home
                )
            )
            XCTAssertTrue(warning.contains("/Users/tester/Downloads/DevType.app"))
            XCTAssertTrue(warning.contains(ProcessIdentity.preferredInstalledAppPath))
        }
    }

    // MARK: - Copy vs Move selection

    func testPreferredOperationSelectsMoveForWritableSameVolumeFolder() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let downloads = fakeHome.appendingPathComponent("Downloads", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        let source = try makeFakeBundle(at: downloads.appendingPathComponent("DevType.app", isDirectory: true))
        let destination = systemApps.appendingPathComponent("DevType.app", isDirectory: true)

        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in false },
            volumeIdentifierProvider: { _ in "VOL-MAIN" },
            isWritablePathProvider: { _ in true }
        )

        XCTAssertEqual(relocator.preferredOperation(forSourceURL: source, destinationURL: destination), .move)
    }

    func testPreferredOperationSelectsCopyForReadOnlyVolumeDMGTranslocationAndCrossVolume() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        let destination = systemApps.appendingPathComponent("DevType.app", isDirectory: true)

        let baseRelocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in false },
            volumeIdentifierProvider: { _ in "VOL-MAIN" },
            isWritablePathProvider: { _ in true }
        )

        XCTAssertEqual(
            baseRelocator.preferredOperation(
                forSourceURL: URL(fileURLWithPath: "/Volumes/DevType/DevType.app", isDirectory: true),
                destinationURL: destination
            ),
            .copy
        )
        XCTAssertEqual(
            baseRelocator.preferredOperation(
                forSourceURL: URL(
                    fileURLWithPath: "/private/var/folders/xx/abc/T/AppTranslocation/1234/d/DevType.app",
                    isDirectory: true
                ),
                destinationURL: destination
            ),
            .copy
        )

        let readOnlyRelocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in true },
            volumeIdentifierProvider: { _ in "VOL-MAIN" },
            isWritablePathProvider: { _ in true }
        )
        let localSource = fakeHome.appendingPathComponent("Downloads/DevType.app", isDirectory: true)
        XCTAssertEqual(
            readOnlyRelocator.preferredOperation(forSourceURL: localSource, destinationURL: destination),
            .copy
        )

        let crossVolumeRelocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in false },
            volumeIdentifierProvider: { url in
                url.path.contains("Downloads") ? "VOL-EXT" : "VOL-MAIN"
            },
            isWritablePathProvider: { _ in true }
        )
        XCTAssertEqual(
            crossVolumeRelocator.preferredOperation(forSourceURL: localSource, destinationURL: destination),
            .copy
        )

        let readOnlyParentRelocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in false },
            volumeIdentifierProvider: { _ in "VOL-MAIN" },
            isWritablePathProvider: { path in !path.contains("Downloads") }
        )
        XCTAssertEqual(
            readOnlyParentRelocator.preferredOperation(forSourceURL: localSource, destinationURL: destination),
            .copy
        )
    }

    // MARK: - Execution & Fallback

    func testRelocateMovesFromWritableDownloadsToSystemApplications() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let downloads = fakeHome.appendingPathComponent("Downloads", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        let source = try makeFakeBundle(at: downloads.appendingPathComponent("DevType.app", isDirectory: true), marker: "fresh")

        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in false },
            volumeIdentifierProvider: { _ in "VOL-MAIN" }
        )

        let plan = try relocator.plan(forSourceURL: source).get()
        XCTAssertEqual(plan.operation, .move)
        XCTAssertFalse(plan.destinationExists)
        XCTAssertFalse(plan.usesUserApplicationsFallback)
        XCTAssertEqual(plan.destinationURL.path, systemApps.appendingPathComponent("DevType.app").path)

        let installedURL = try relocator.relocate(plan: plan, replaceExisting: false).get()
        XCTAssertEqual(installedURL, plan.destinationURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(try marker(at: installedURL).contains("fresh"))
    }

    func testRelocateCopiesFromReadOnlyVolumePreservingSource() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let dmgDir = tempRoot.appendingPathComponent("MountedDMG", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        let source = try makeFakeBundle(at: dmgDir.appendingPathComponent("DevType.app", isDirectory: true), marker: "dmg")

        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in true },
            volumeIdentifierProvider: { _ in "VOL-DMG" }
        )

        let plan = try relocator.plan(forSourceURL: source).get()
        XCTAssertEqual(plan.operation, .copy)

        let installedURL = try relocator.relocate(plan: plan, replaceExisting: false).get()
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "Copy must leave read-only source intact")
        XCTAssertTrue(try marker(at: installedURL).contains("dmg"))
    }

    func testFallbackToUserApplicationsWhenSystemApplicationsIsNotWritable() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let downloads = fakeHome.appendingPathComponent("Downloads", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("SystemApplications", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        let source = try makeFakeBundle(at: downloads.appendingPathComponent("DevType.app", isDirectory: true), marker: "user-apps")

        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in false },
            volumeIdentifierProvider: { _ in "VOL-MAIN" },
            isWritablePathProvider: { path in path != systemApps.path }
        )

        let plan = try relocator.plan(forSourceURL: source).get()
        XCTAssertTrue(plan.usesUserApplicationsFallback)
        XCTAssertEqual(
            plan.destinationURL.path,
            fakeHome.appendingPathComponent("Applications/DevType.app").path
        )

        let installedURL = try relocator.relocate(plan: plan, replaceExisting: false).get()
        XCTAssertTrue(FileManager.default.fileExists(atPath: installedURL.path))
        XCTAssertTrue(try marker(at: installedURL).contains("user-apps"))
    }

    func testFailsWithNoWritableApplicationsDirectoryWhenBothTargetsAreUnwritable() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let downloads = fakeHome.appendingPathComponent("Downloads", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("SystemApplications", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        let source = try makeFakeBundle(at: downloads.appendingPathComponent("DevType.app", isDirectory: true))

        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isWritablePathProvider: { _ in false }
        )

        let result = relocator.plan(forSourceURL: source)
        XCTAssertEqual(result, .failure(.noWritableApplicationsDirectory))
    }

    // MARK: - Destination Conflicts & Running Sibling Protection

    func testDestinationConflictRequiresConfirmationAndReplacesWhenConfirmed() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let downloads = fakeHome.appendingPathComponent("Downloads", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)

        let source = try makeFakeBundle(at: downloads.appendingPathComponent("DevType.app", isDirectory: true), marker: "new-version")
        let existingDest = try makeFakeBundle(at: systemApps.appendingPathComponent("DevType.app", isDirectory: true), marker: "old-version")

        let fakeTrash = tempRoot.appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeTrash, withIntermediateDirectories: true)
        var trashedPaths: [String] = []
        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in false },
            volumeIdentifierProvider: { _ in "VOL-MAIN" },
            trashItemProvider: { url in
                trashedPaths.append(url.path)
                let destination = fakeTrash.appendingPathComponent(url.lastPathComponent, isDirectory: true)
                try FileManager.default.moveItem(at: url, to: destination)
                return destination
            }
        )

        let plan = try relocator.plan(forSourceURL: source).get()
        XCTAssertTrue(plan.destinationExists)

        let unconfirmed = relocator.relocate(plan: plan, replaceExisting: false)
        XCTAssertEqual(unconfirmed, .failure(.destinationExistsRequiresConfirmation(destinationURL: existingDest)))
        XCTAssertTrue(try marker(at: existingDest).contains("old-version"))
        XCTAssertTrue(trashedPaths.isEmpty)

        let installedURL = try relocator.relocate(plan: plan, replaceExisting: true).get()
        XCTAssertEqual(installedURL.path, existingDest.path)
        XCTAssertTrue(try marker(at: installedURL).contains("new-version"))

        // The displaced copy goes to the Trash, recoverable, instead of being deleted.
        XCTAssertEqual(trashedPaths, [existingDest.path])
        let trashedCopy = fakeTrash.appendingPathComponent("DevType.app", isDirectory: true)
        XCTAssertTrue(try marker(at: trashedCopy).contains("old-version"))
    }

    func testDevelopmentBundleIsNeverOfferedOrRelocatedOverTheInstalledApp() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        let devBundle = try makeFakeBundle(
            at: tempRoot.appendingPathComponent("Repo/.build/DevType.app", isDirectory: true),
            marker: "dev-build"
        )
        let installed = try makeFakeBundle(
            at: systemApps.appendingPathComponent("DevType.app", isDirectory: true),
            marker: "installed-release"
        )

        // The classifier still reports a dev package as relocated (TCC warning stays), but the
        // move offer excludes it while still offering it for a transient packaged copy.
        XCTAssertEqual(
            ProcessIdentity.classifyBundleInstallState(isPackaged: true, bundlePath: devBundle.path, homeDirectory: fakeHome.path),
            .relocatedAppBundle
        )
        XCTAssertFalse(AppBundleRelocator.offersMove(installState: .relocatedAppBundle, bundlePath: devBundle.path))
        XCTAssertTrue(AppBundleRelocator.offersMove(
            installState: .relocatedAppBundle,
            bundlePath: fakeHome.appendingPathComponent("Downloads/DevType.app").path
        ))
        XCTAssertFalse(AppBundleRelocator.offersMove(
            installState: .installedAtPreferredPath,
            bundlePath: installed.path
        ))

        var trashCalls = 0
        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in false },
            volumeIdentifierProvider: { _ in "VOL-MAIN" },
            trashItemProvider: { _ in
                trashCalls += 1
                return nil
            }
        )

        guard case .failure(.developmentBundle) = relocator.plan(forSourceURL: devBundle) else {
            return XCTFail("planning a move for a .build/DevType.app must be refused")
        }

        // A hand-built plan is refused at execution too, leaving both bundles untouched.
        let forgedPlan = AppBundleRelocator.Plan(
            sourceURL: devBundle,
            destinationURL: installed,
            operation: .move,
            destinationExists: true,
            usesUserApplicationsFallback: false
        )
        guard case .failure(.developmentBundle) = relocator.relocate(plan: forgedPlan, replaceExisting: true) else {
            return XCTFail("relocating a .build/DevType.app must be refused")
        }
        XCTAssertEqual(trashCalls, 0)
        XCTAssertTrue(try marker(at: installed).contains("installed-release"))
        XCTAssertTrue(try marker(at: devBundle).contains("dev-build"))
    }

    func testRefusesToOverwriteRunningSiblingAtDestination() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let downloads = fakeHome.appendingPathComponent("Downloads", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)

        let source = try makeFakeBundle(at: downloads.appendingPathComponent("DevType.app", isDirectory: true), marker: "new")
        let existingDest = try makeFakeBundle(at: systemApps.appendingPathComponent("DevType.app", isDirectory: true), marker: "running")

        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [existingDest.path] },
            isVolumeReadOnlyProvider: { _ in false },
            volumeIdentifierProvider: { _ in "VOL-MAIN" }
        )

        let result = relocator.plan(forSourceURL: source)
        XCTAssertEqual(result, .failure(.destinationRunning(path: existingDest.path)))
        XCTAssertTrue(try marker(at: existingDest).contains("running"))
    }

    func testRelocateAsyncRunsOffMainThreadAndDeliversOnMainThread() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let downloads = fakeHome.appendingPathComponent("Downloads", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        let source = try makeFakeBundle(at: downloads.appendingPathComponent("DevType.app", isDirectory: true), marker: "async")

        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in true },
            volumeIdentifierProvider: { _ in "VOL-DMG" }
        )

        let plan = try relocator.plan(forSourceURL: source).get()
        let expectation = expectation(description: "relocateAsync finishes on main queue")
        var completedOnMain = false
        var installedURL: URL?

        relocator.relocateAsync(plan: plan, replaceExisting: false) { result in
            completedOnMain = Thread.isMainThread
            installedURL = try? result.get()
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 5.0)
        XCTAssertTrue(completedOnMain)
        XCTAssertEqual(installedURL?.path, plan.destinationURL.path)
    }

    func testRejectsInvalidSourceBundleMissingInfoPlist() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let badBundle = fakeHome.appendingPathComponent("Downloads/DevType.app", isDirectory: true)
        try FileManager.default.createDirectory(at: badBundle, withIntermediateDirectories: true)

        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: tempRoot.appendingPathComponent("Applications", isDirectory: true),
            runningBundlePathsProvider: { [] }
        )

        let result = relocator.plan(forSourceURL: badBundle)
        XCTAssertEqual(result, .failure(.invalidSourceBundle(path: ProcessIdentity.normalizedBundlePath(badBundle.path))))
    }
}
