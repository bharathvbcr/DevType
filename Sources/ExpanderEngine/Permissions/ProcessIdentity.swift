import Cocoa
import Foundation

/// Shared install-state classification for Welcome, Recovery, and the drag companion.
public enum BundleInstallState: Equatable, Sendable {
    /// Packaged `.app` installed under `/Applications` or `~/Applications`.
    case installedAtPreferredPath
    /// Packaged `.app` running from another location (Downloads, Desktop, DMG, App Translocation, `.build`, etc.).
    case relocatedAppBundle
    /// Unpackaged raw binary (e.g. `swift run`).
    case unpackaged
}

/// Process identity for TCC: bundle ID, path, cached CDHash, siblings, packaging checks.
public final class ProcessIdentity {
    public static let shared = ProcessIdentity()
    public static let expectedBundleIdentifier = "com.devtype.app"
    /// Pre-rename / stale TCC identity — grants for this ID do not apply to com.devtype.app.
    public static let legacyStaleBundleIdentifier = "app.devtype.DevType"

    public static let onboardingCompletedDefaultsKey = "devtype.permissions.onboardingCompleted"
    public static let onboardingDeferredDefaultsKey = "devtype.permissions.onboardingDeferred"
    public static let onboardingPostureDefaultsKey = "devtype.permissions.onboardingPosture"
    public static let onboardingCDHashDefaultsKey = "devtype.permissions.onboardingCDHash"
    public static let onboardingPathDefaultsKey = "devtype.permissions.onboardingPath"
    /// Designated requirement string from `codesign -d -r-`. TCC pins grants to this, not CDHash,
    /// when the app is certificate-signed.
    public static let onboardingDesignatedRequirementDefaultsKey = "devtype.permissions.onboardingDesignatedRequirement"
    public static let lastKnownCDHashDefaultsKey = "devtype.permissions.lastKnownCDHash"
    public static let lastKnownPathDefaultsKey = "devtype.permissions.lastKnownPath"
    public static let lastKnownDesignatedRequirementDefaultsKey = "devtype.permissions.lastKnownDesignatedRequirement"
    public static let accessibilityGrantedCDHashDefaultsKey = "devtype.permissions.accessibilityGrantedCDHash"
    /// Set when DevType quits with Setup open, so the next launch returns to it. macOS offers to
    /// quit and reopen an app after its Input Monitoring switch is turned on.
    public static let reopenSetupOnLaunchDefaultsKey = "devtype.permissions.reopenSetupOnLaunch"
    /// Permissions that were still off when Setup relaunched DevType to apply them.
    public static let relaunchedToApplyDefaultsKey = "devtype.permissions.relaunchedToApply"
    /// Set when the user chose to go on without Input Monitoring in Setup.
    public static let continuedWithoutInputMonitoringDefaultsKey = "devtype.permissions.continuedWithoutInputMonitoring"
    /// Persisted inverse of `EventTapEngine.isEnabled` (user pause).
    public static let userPausedDefaultsKey = "devtype.engine.userPaused"

    /// Ceiling for `codesign` identity probes. Healthy runs are tens of milliseconds; this only
    /// bounds the pathological case (stalled network mount) that would otherwise strand Setup.
    public static let codesignTimeout: TimeInterval = 5.0
    /// Ceiling for Spotlight discovery. Shorter than `codesignTimeout` — a rebuilding index must
    /// not delay a purely advisory dual-install warning.
    public static let mdfindTimeout: TimeInterval = 3.0

    private let cacheLock = NSLock()
    private var cachedCDHash: String?
    private var cachedDesignatedRequirement: String?
    private var cachedCDHashPath: String?
    private var cdHashInFlight = false
    private var cdHashPendingCompletions: [(String?) -> Void] = []
    private var cachedDevBundlePresent: Bool?
    private var devBundleProbeInFlight = false
    private var devBundlePendingCompletions: [(Bool) -> Void] = []

    public init() {}

    public var bundleIdentifier: String {
        Bundle.main.bundleIdentifier ?? Self.expectedBundleIdentifier
    }

    public var bundlePath: String {
        Bundle.main.bundleURL.path
    }

    public var executablePath: String {
        Bundle.main.executableURL?.path
            ?? Self.executablePath(forAppBundlePath: bundlePath)
    }

    public var isPackaged: Bool {
        Self.isPackagedAppBundle(bundlePath: bundlePath)
    }

    /// True when the running bundle is installed under `/Applications` or `~/Applications`
    /// (subfolders included). See `isInstalledAtPreferredPath(bundlePath:homeDirectory:)`.
    public var isInstalledAtPreferredPath: Bool {
        Self.isInstalledAtPreferredPath(bundlePath: bundlePath)
    }

    /// Unified install-state classification for the running process.
    public var bundleInstallState: BundleInstallState {
        Self.classifyBundleInstallState(bundlePath: bundlePath)
    }

    /// Cached CDHash if already resolved for the current path; nil until async load finishes.
    public var cachedCodeDirectoryHash: String? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard cachedCDHashPath == Self.normalizedBundlePath(bundlePath) else { return nil }
        return cachedCDHash
    }

    /// Cached designated requirement for the current path; nil until async load finishes.
    public var cachedDesignatedRequirementString: String? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard cachedCDHashPath == Self.normalizedBundlePath(bundlePath) else { return nil }
        return cachedDesignatedRequirement
    }

    /// True once async binary identity loading has finished for the current bundle path,
    /// even if `codesign` returned no hash.
    public var hasResolvedIdentityForCurrentPath: Bool {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedCDHashPath == Self.normalizedBundlePath(bundlePath)
    }

    /// Loads CDHash + designated requirement off the main thread and caches them. Safe to call repeatedly.
    public func refreshCDHashAsync(completion: ((String?) -> Void)? = nil) {
        let path = bundlePath
        let normalized = Self.normalizedBundlePath(path)

        cacheLock.lock()
        if cachedCDHashPath == normalized, cachedCDHash != nil {
            let value = cachedCDHash
            cacheLock.unlock()
            DispatchQueue.main.async { completion?(value) }
            return
        }
        if let completion {
            cdHashPendingCompletions.append(completion)
        }
        if cdHashInFlight {
            cacheLock.unlock()
            return
        }
        cdHashInFlight = true
        cacheLock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let hash = Self.readCDHash(forPath: path)
            let requirement = Self.readDesignatedRequirement(forPath: path)
            DispatchQueue.main.async {
                guard let self else { return }
                self.cacheLock.lock()
                self.cachedCDHash = hash
                self.cachedDesignatedRequirement = requirement
                self.cachedCDHashPath = normalized
                self.cdHashInFlight = false
                let pending = self.cdHashPendingCompletions
                self.cdHashPendingCompletions = []
                self.cacheLock.unlock()
                if let hash {
                    UserDefaults.standard.set(hash, forKey: Self.lastKnownCDHashDefaultsKey)
                    UserDefaults.standard.set(normalized, forKey: Self.lastKnownPathDefaultsKey)
                }
                if let requirement, !requirement.isEmpty {
                    UserDefaults.standard.set(
                        requirement,
                        forKey: Self.lastKnownDesignatedRequirementDefaultsKey
                    )
                }
                // Quietly keep onboarding CDHash/requirement current when TCC identity is unchanged.
                Self.reconcileOnboardingIdentityIfStable(
                    currentCDHash: hash,
                    currentRequirement: requirement,
                    currentPath: path
                )
                for callback in pending {
                    callback(hash)
                }
            }
        }
    }

    /// Last resolved answer to "is a `.build/DevType.app` present?", or `false` until the first
    /// async probe lands.
    ///
    /// Setup and Recovery re-render on every activation, button press, and post-request settle.
    /// Resolving this synchronously meant spawning `mdfind` on the main thread on each of those,
    /// so a slow Spotlight index beach-balled the very window the user opened to unstick
    /// themselves. The warning it feeds is advisory, so showing nothing for the first few hundred
    /// milliseconds is strictly better than blocking the run loop.
    public var cachedDevelopmentBundlePresent: Bool {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedDevBundlePresent ?? false
    }

    /// Resolves dual-install presence off the main thread and caches it. Safe to call repeatedly;
    /// concurrent callers coalesce onto one probe. `completion` runs on the main queue.
    public func refreshDevelopmentBundlePresenceAsync(completion: ((Bool) -> Void)? = nil) {
        let runningPath = bundlePath
        let siblings = siblingPaths()

        cacheLock.lock()
        if let completion {
            devBundlePendingCompletions.append(completion)
        }
        if devBundleProbeInFlight {
            cacheLock.unlock()
            return
        }
        devBundleProbeInFlight = true
        cacheLock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let present = Self.developmentAppBundlePresentIncludingOnDisk(
                runningPath: runningPath,
                siblingPaths: siblings
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.cacheLock.lock()
                self.cachedDevBundlePresent = present
                self.devBundleProbeInFlight = false
                let pending = self.devBundlePendingCompletions
                self.devBundlePendingCompletions = []
                self.cacheLock.unlock()
                for callback in pending {
                    callback(present)
                }
            }
        }
    }

    public func siblingPaths() -> [String] {
        Self.siblingDevTypePaths(
            fromRunningApps: NSWorkspace.shared.runningApplications.map {
                (
                    bundleIdentifier: $0.bundleIdentifier,
                    bundlePath: $0.bundleURL?.path,
                    localizedName: $0.localizedName
                )
            },
            currentBundleID: bundleIdentifier,
            currentPath: bundlePath
        )
    }

    /// Diagnostic-only streaming view of other running DevType identities. Unlike `siblingPaths`,
    /// this does not first map, deduplicate, and sort every running application. Each qualifying
    /// process is counted and offered directly to the report's bounded builder; repeated paths are
    /// intentionally retained because multiple live processes at one path are relevant evidence.
    func siblingPathDiagnosticProjection(
        itemLimit: Int = DiagnosticReport.headerProjectionItemLimit,
        byteLimit: Int = DiagnosticReport.headerProjectionByteLimit
    ) -> DiagnosticReport.HeaderProjection {
        let current = Self.normalizedBundlePath(bundlePath)
        var builder = DiagnosticReport.HeaderProjectionBuilder(
            itemLimit: itemLimit,
            byteLimit: byteLimit
        )
        for app in NSWorkspace.shared.runningApplications {
            let id = app.bundleIdentifier
            let matchesID = id == bundleIdentifier
                || id == Self.expectedBundleIdentifier
                || id == Self.legacyStaleBundleIdentifier
            let matchesName = (id == nil || id?.isEmpty == true)
                && (app.localizedName ?? "").localizedCaseInsensitiveContains("DevType")
            guard matchesID || matchesName,
                  let rawPath = app.bundleURL?.path,
                  !rawPath.isEmpty else { continue }
            let path = Self.normalizedBundlePath(rawPath)
            guard path != current else { continue }
            builder.observe(
                DiagnosticPrivacy.boundedIdentifier(
                    path,
                    label: "siblingPath",
                    domain: "sibling-devtype-path"
                )
            )
        }
        return builder.finish()
    }

    // MARK: - Pure helpers

    public static func isPackagedAppBundle(bundlePath: String) -> Bool {
        let trimmed = bundlePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return (trimmed as NSString).pathExtension == "app"
            || bundlePath.hasSuffix(".app")
            || bundlePath.hasSuffix(".app/")
    }

    /// True when `bundlePath` is a packaged `.app` under `/Applications` or
    /// `<homeDirectory>/Applications`, including subfolders. Symlinks are resolved first, and
    /// `.build` development bundles and bundles nested inside another `.app` are refused.
    /// This only picks the drag-to-Settings companion's copy; it is not an authorization gate.
    public static func isInstalledAtPreferredPath(
        bundlePath: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> Bool {
        guard !bundlePath.isEmpty else { return false }
        let normalizedBundle = normalizedBundlePath(bundlePath)
        guard isPackagedAppBundle(bundlePath: normalizedBundle),
              !isDevelopmentAppBundlePath(normalizedBundle) else { return false }

        var allowedRoots = [normalizedBundlePath("/Applications")]
        if !homeDirectory.isEmpty {
            let userApplications = (homeDirectory as NSString).appendingPathComponent("Applications")
            allowedRoots.append(normalizedBundlePath(userApplications))
        }

        return allowedRoots.contains { root in
            guard !root.isEmpty else { return false }
            let prefix = root.hasSuffix("/") ? root : root + "/"
            guard normalizedBundle.hasPrefix(prefix) else { return false }
            // A bundle nested inside another bundle (`/Applications/Foo.app/Contents/DevType.app`)
            // is a helper of that bundle, not an install: refuse when any folder between the root
            // and the final component is itself a `.app`.
            let intermediate = normalizedBundle.dropFirst(prefix.count)
                .split(separator: "/")
                .dropLast()
            return !intermediate.contains { ($0 as Substring).lowercased().hasSuffix(".app") }
        }
    }

    /// Classifies a bundle path into `.installedAtPreferredPath`, `.relocatedAppBundle`,
    /// or `.unpackaged`.
    public static func classifyBundleInstallState(
        bundlePath: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> BundleInstallState {
        classifyBundleInstallState(
            isPackaged: isPackagedAppBundle(bundlePath: bundlePath),
            bundlePath: bundlePath,
            homeDirectory: homeDirectory
        )
    }

    /// Classifies a bundle path with an explicit packaging flag (used by surfaces that inject
    /// `isPackaged` independently in tests).
    public static func classifyBundleInstallState(
        isPackaged: Bool,
        bundlePath: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> BundleInstallState {
        guard isPackaged else { return .unpackaged }
        return isInstalledAtPreferredPath(bundlePath: bundlePath, homeDirectory: homeDirectory)
            ? .installedAtPreferredPath
            : .relocatedAppBundle
    }

    public static func normalizedBundlePath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public static func executablePath(forAppBundlePath appPath: String) -> String {
        (appPath as NSString).appendingPathComponent("Contents/MacOS/DevType")
    }

    /// Prefer matching bundle ID (incl. stale legacy); localized name is secondary for unpackaged helpers only.
    public static func siblingDevTypePaths(
        fromRunningApps apps: [(bundleIdentifier: String?, bundlePath: String?, localizedName: String?)],
        currentBundleID: String,
        currentPath: String
    ) -> [String] {
        let current = normalizedBundlePath(currentPath)
        var seen = Set<String>()
        var result: [String] = []
        for app in apps {
            let id = app.bundleIdentifier
            let matchesID = id == currentBundleID
                || id == expectedBundleIdentifier
                || id == legacyStaleBundleIdentifier
            // Name match only when bundle ID is missing (raw Mach-O) to avoid false siblings.
            let matchesName = (id == nil || id?.isEmpty == true)
                && (app.localizedName ?? "").localizedCaseInsensitiveContains("DevType")
            guard matchesID || matchesName else { continue }
            guard let rawPath = app.bundlePath, !rawPath.isEmpty else { continue }
            let path = normalizedBundlePath(rawPath)
            guard path != current else { continue }
            if seen.insert(path).inserted {
                result.append(path)
            }
        }
        return result.sorted()
    }

    /// True when a path looks like the development package (`.build/DevType.app`).
    public static func isDevelopmentAppBundlePath(_ path: String) -> Bool {
        path.contains("/.build/DevType.app") || path.hasSuffix(".build/DevType.app")
    }

    /// True when any running sibling (or known path list) looks like a `.build/DevType.app` package.
    public static func developmentAppBundlePresent(
        runningPath: String,
        siblingPaths: [String],
        additionalExistingPaths: [String] = []
    ) -> Bool {
        let paths = [runningPath] + siblingPaths + additionalExistingPaths
        return paths.contains { isDevelopmentAppBundlePath($0) }
    }

    /// Resolve a `.build/DevType.app` path that contains `path`, or sits under a parent of `path`.
    /// Does not require the development app to be running — only that it exists on disk.
    public static func developmentAppBundlePath(
        containingOrNear path: String,
        fileManager: FileManager = .default
    ) -> String? {
        let normalized = normalizedBundlePath(path)
        // Nested path like .../.build/DevType.app/Contents/MacOS/DevType → bundle root.
        if let range = normalized.range(of: "/.build/DevType.app") {
            let bundle = String(normalized[..<range.upperBound])
            if fileManager.fileExists(atPath: bundle) {
                return normalizedBundlePath(bundle)
            }
        }
        if isDevelopmentAppBundlePath(normalized), fileManager.fileExists(atPath: normalized) {
            return normalized
        }
        var dir = (normalized as NSString).deletingLastPathComponent
        for _ in 0..<16 {
            let candidate = (dir as NSString).appendingPathComponent(".build/DevType.app")
            if fileManager.fileExists(atPath: candidate) {
                return normalizedBundlePath(candidate)
            }
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir || parent.isEmpty { break }
            dir = parent
        }
        return nil
    }

    /// On-disk `.build/DevType.app` paths discovered from seeds + last-known defaults.
    /// Use for dual-install warnings even when the development copy is not running.
    /// - Parameter spotlightPaths: Inject Spotlight/`mdfind` results in tests; pass `nil` to query
    ///   `mdfind` for `com.devtype.app` bundles (empty array skips Spotlight).
    public static func onDiskDevelopmentAppBundlePaths(
        seedPaths: [String],
        fileManager: FileManager = .default,
        defaults: UserDefaults = .standard,
        spotlightPaths: [String]? = nil
    ) -> [String] {
        var found = Set<String>()
        var seeds = seedPaths
        if let last = defaults.string(forKey: lastKnownPathDefaultsKey), !last.isEmpty {
            seeds.append(last)
        }
        if let onboard = defaults.string(forKey: onboardingPathDefaultsKey), !onboard.isEmpty {
            seeds.append(onboard)
        }
        for seed in seeds {
            if let match = developmentAppBundlePath(containingOrNear: seed, fileManager: fileManager) {
                found.insert(normalizedBundlePath(match))
            }
        }
        let spotlight: [String]
        if let spotlightPaths {
            spotlight = spotlightPaths
        } else {
            spotlight = mdfindDevTypeAppPaths()
        }
        for path in spotlight where isDevelopmentAppBundlePath(path) {
            let normalized = normalizedBundlePath(path)
            if fileManager.fileExists(atPath: normalized) {
                found.insert(normalized)
            }
        }
        return found.sorted()
    }

    /// Convenience: development package present among running paths **or** on disk.
    ///
    /// Spawns `mdfind` when `spotlightPaths` is nil — blocking. UI callers must go through
    /// `refreshDevelopmentBundlePresenceAsync` / `cachedDevelopmentBundlePresent` instead.
    public static func developmentAppBundlePresentIncludingOnDisk(
        runningPath: String,
        siblingPaths: [String],
        fileManager: FileManager = .default,
        defaults: UserDefaults = .standard,
        spotlightPaths: [String]? = nil
    ) -> Bool {
        let onDisk = onDiskDevelopmentAppBundlePaths(
            seedPaths: [runningPath] + siblingPaths + [preferredInstalledAppPath],
            fileManager: fileManager,
            defaults: defaults,
            spotlightPaths: spotlightPaths
        )
        return developmentAppBundlePresent(
            runningPath: runningPath,
            siblingPaths: siblingPaths,
            additionalExistingPaths: onDisk
        )
    }

    /// Spotlight discovery of installed DevType.app bundles (best-effort; may be empty).
    ///
    /// Blocking and process-spawning — never call from the main thread. UI reads the cached
    /// result via `cachedDevelopmentBundlePresent`; see `refreshDevelopmentBundlePresenceAsync`.
    public static func mdfindDevTypeAppPaths() -> [String] {
        guard let result = BoundedProcess.run(
            executable: "/usr/bin/mdfind",
            arguments: ["kMDItemCFBundleIdentifier == '\(expectedBundleIdentifier)'"],
            timeout: mdfindTimeout
        ) else {
            return []
        }
        guard result.succeeded else {
            DevTypeLog.identity.notice(
                "[Identity] mdfind failed or incomplete — dual-install detection falls back to seed paths only"
            )
            return []
        }
        return result.output
            .split(whereSeparator: \.isNewline)
            .map { normalizedBundlePath(String($0)) }
            .filter { $0.hasSuffix(".app") }
    }

    /// Warn when Privacy lists may still show the pre-rename bundle id.
    public static func staleLegacyBundleWarning(
        runningBundleIDs: [String?]
    ) -> String? {
        let stale = runningBundleIDs.contains { $0 == legacyStaleBundleIdentifier }
        guard stale else { return nil }
        return """
        A process still uses the stale bundle id \(legacyStaleBundleIdentifier). Quit it and remove that entry from Accessibility / Input Monitoring — only \(expectedBundleIdentifier) grants apply to this app.
        """
    }

    /// Static guidance when Settings toggles look on but CG/AX preflight is still denied.
    public static func settingsToggleMismatchGuidance(
        executablePath: String,
        cdHash: String?
    ) -> String {
        var lines = [
            "If Settings shows DevType enabled but Listen/AX/Post below are Denied, you enabled a different DevType copy.",
            "Remove other DevType entries (including \(legacyStaleBundleIdentifier) if listed), click Request for THIS path, enable that exact entry, then Relaunch.",
            "This binary: \(executablePath)"
        ]
        if let cdHash, !cdHash.isEmpty {
            lines.append("This CDHash: \(cdHash)")
        }
        lines.append("Recommended identity: \(preferredInstalledAppPath) (\(expectedBundleIdentifier)).")
        return lines.joined(separator: "\n")
    }

    public static func duplicateProcessWarning(siblingPaths: [String]) -> String? {
        guard !siblingPaths.isEmpty else { return nil }
        let listed = siblingPaths.joined(separator: "\n• ")
        return """
        Other DevType copies are running — quit them so Settings toggles apply to THIS identity:
        • \(listed)
        """
    }

    /// Canonical installed path for Launchpad / stable TCC identity.
    public static let preferredInstalledAppPath = "/Applications/DevType.app"

    /// Development package path (secondary to Applications).
    public static let developmentAppPathHint = ".build/DevType.app"

    public static func unpackagedBinaryWarning(bundlePath: String) -> String? {
        guard !isPackagedAppBundle(bundlePath: bundlePath) else { return nil }
        return "This process is not a packaged .app (\(bundlePath)). Quit and open \(preferredInstalledAppPath) (or package + ./Scripts/install-app.sh) so TCC can list \(expectedBundleIdentifier)."
    }

    /// Warning when a packaged `.app` is running outside `/Applications` or `~/Applications`.
    public static func relocatedAppBundleWarning(
        bundlePath: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String? {
        guard classifyBundleInstallState(
            bundlePath: bundlePath,
            homeDirectory: homeDirectory
        ) == .relocatedAppBundle else {
            return nil
        }
        return "DevType is running from \(bundlePath) instead of \(preferredInstalledAppPath). Move DevType.app to /Applications or ~/Applications and relaunch so macOS permissions stay valid."
    }

    /// Warn when both Applications and a `.build` package exist — prefer Applications.
    public static func dualInstallWarning(
        runningPath: String,
        applicationsExists: Bool,
        buildBundleExists: Bool
    ) -> String? {
        guard applicationsExists, buildBundleExists else { return nil }
        let running = normalizedBundlePath(runningPath)
        let apps = normalizedBundlePath(preferredInstalledAppPath)
        let runningApps = running == apps
        return """
        Both \(preferredInstalledAppPath) and a \(developmentAppPathHint) exist. Prefer \(preferredInstalledAppPath) for TCC and Launchpad — quit the other copy\(runningApps ? " (.build is also present)" : " (you are not running Applications)").
        """
    }

    /// True when Finish / markOnboardingCompleted is allowed.
    /// Requires Accessibility only. Listen + running tap and CDHash load are not required to
    /// Finish (menu/Recovery stay honest about Active vs incomplete Listen/tap, and
    /// `reconcileOnboardingIdentityIfStable` backfills the CDHash in the background).
    /// `canListenTap`, `tapRunning`, `cdHash`, and `cdHashLoadFinished` remain in the signature
    /// for call-site compatibility.
    public static func canFinishOnboarding(
        canListenTap: Bool,
        tapRunning: Bool,
        canUseAX: Bool,
        cdHash: String?,
        cdHashLoadFinished: Bool
    ) -> Bool {
        _ = canListenTap
        _ = tapRunning
        _ = cdHash
        _ = cdHashLoadFinished
        return canUseAX
    }

    /// Input Monitoring → Accessibility advance rule.
    ///
    /// Mirrors `canAdvanceFromVerify`: Listen is needed for Active expansion, but it must never be
    /// a dead end. The step gated hard on `canListenTap`, so a user whose Input Monitoring grant
    /// cannot be established (stale TCC record for a previous copy is the common one) could not
    /// reach Verify — and therefore could never Finish — even though Verify and Done both treat a
    /// missing Listen as non-blocking. Advancing after a real request attempt keeps the ordering
    /// intact while letting such a user get to Accessibility and finish in the degraded mode the
    /// later steps already support.
    public static func canAdvanceFromInputMonitoring(
        canListenTap: Bool,
        didAttemptRequest: Bool
    ) -> Bool {
        canListenTap || didAttemptRequest
    }

    /// Verify → Done advances when Accessibility is granted.
    /// Listen + tap may still be incomplete (surfaced in UI; not blocking).
    public static func canAdvanceFromVerify(
        canListenTap: Bool,
        tapRunning: Bool,
        canUseAX: Bool
    ) -> Bool {
        _ = canListenTap
        _ = tapRunning
        return canUseAX
    }

    public static func parseCDHash(fromCodesignOutput output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("CDHash=") {
                let value = trimmed.dropFirst("CDHash=".count).trimmingCharacters(in: .whitespaces)
                return value.isEmpty ? nil : String(value)
            }
        }
        return nil
    }

    /// Parses `codesign -d -r-` output (`designated => …` or `# designated => …`).
    public static func parseDesignatedRequirement(fromCodesignRequirementOutput output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                trimmed = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
            }
            if trimmed.hasPrefix("designated => ") {
                let value = trimmed.dropFirst("designated => ".count).trimmingCharacters(in: .whitespaces)
                return value.isEmpty ? nil : String(value)
            }
        }
        return nil
    }

    public static func readCDHash(forPath path: String) -> String? {
        // Bounded: a hung `codesign` used to leave `cdHashLoadFinished` false forever, which
        // permanently disables Finish in the Setup wizard. See `BoundedProcess`.
        guard let result = BoundedProcess.run(
            executable: "/usr/bin/codesign",
            arguments: ["-dvvv", path],
            timeout: codesignTimeout,
            mergeStandardError: true
        ) else {
            return nil
        }
        let hash = result.succeeded ? parseCDHash(fromCodesignOutput: result.output) : nil
        if hash == nil {
            DevTypeLog.identity.notice(
                "[Identity] CDHash unavailable \(DevTypeLog.publicPathMetadata(path), privacy: .public) exit=\(result.exitCode, privacy: .public) timedOut=\(result.timedOut, privacy: .public)"
            )
        }
        return hash
    }

    public static func readDesignatedRequirement(forPath path: String) -> String? {
        // Requirement text is written to stdout; some codesign versions also use stderr.
        guard let result = BoundedProcess.run(
            executable: "/usr/bin/codesign",
            arguments: ["-d", "-r-", path],
            timeout: codesignTimeout,
            mergeStandardError: true
        ) else {
            return nil
        }
        guard result.succeeded else { return nil }
        return parseDesignatedRequirement(fromCodesignRequirementOutput: result.output)
    }

    /// Remembers Accessibility grant bound to the current CDHash (not sticky forever).
    public static func rememberAccessibilityGranted(
        _ granted: Bool,
        cdHash: String?,
        defaults: UserDefaults = .standard
    ) {
        guard granted, let cdHash, !cdHash.isEmpty else { return }
        defaults.set(cdHash, forKey: accessibilityGrantedCDHashDefaultsKey)
    }

    public static func accessibilityAppearsReset(
        grantedCDHash: String?,
        currentCDHash: String?,
        isCurrentlyGranted: Bool
    ) -> Bool {
        guard !isCurrentlyGranted else { return false }
        guard let granted = grantedCDHash, !granted.isEmpty else { return false }
        // Same binary identity previously had AX; now missing → reset for this CDHash.
        if let current = currentCDHash, !current.isEmpty {
            return granted == current
        }
        return true
    }

    public static func binaryIdentityChanged(
        storedCDHash: String?,
        storedPath: String?,
        currentCDHash: String?,
        currentPath: String,
        storedDesignatedRequirement: String? = nil,
        currentDesignatedRequirement: String? = nil
    ) -> Bool {
        let normalizedCurrent = normalizedBundlePath(currentPath)
        if let storedPath, !storedPath.isEmpty,
           normalizedBundlePath(storedPath) != normalizedCurrent {
            return true
        }
        // TCC pins certificate-signed apps to the designated requirement, not CDHash.
        // Requirement change (ad-hoc ↔ cert, or different cert) invalidates grants.
        if let storedReq = storedDesignatedRequirement, !storedReq.isEmpty,
           let currentReq = currentDesignatedRequirement, !currentReq.isEmpty,
           storedReq != currentReq {
            return true
        }
        // Legacy / still-loading: fall back to CDHash only when neither side has a requirement.
        // CDHash-only churn under a stable requirement must NOT count as identity change.
        let haveRequirement = !(storedDesignatedRequirement ?? "").isEmpty
            || !(currentDesignatedRequirement ?? "").isEmpty
        if !haveRequirement,
           let stored = storedCDHash, !stored.isEmpty,
           let current = currentCDHash, !current.isEmpty {
            return stored != current
        }
        return false
    }

    /// When onboarding completed without a CDHash (legacy / codesign race), backfill once hash arrives.
    @discardableResult
    public static func backfillOnboardingCDHashIfNeeded(
        currentCDHash: String?,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard defaults.bool(forKey: onboardingCompletedDefaultsKey) else { return false }
        let stored = defaults.string(forKey: onboardingCDHashDefaultsKey)
        guard stored == nil || stored?.isEmpty == true else { return false }
        guard let currentCDHash, !currentCDHash.isEmpty else { return false }
        defaults.set(currentCDHash, forKey: onboardingCDHashDefaultsKey)
        DevTypeLog.identity.info(
            "[Identity] backfilled onboarding CDHash=\(currentCDHash, privacy: .public)"
        )
        return true
    }

    /// Keep stored onboarding CDHash/requirement current when path + requirement are stable.
    /// Avoids Recovery loops after cert-signed rebuilds that only change CDHash.
    @discardableResult
    public static func reconcileOnboardingIdentityIfStable(
        currentCDHash: String?,
        currentRequirement: String?,
        currentPath: String,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard defaults.bool(forKey: onboardingCompletedDefaultsKey) else { return false }
        let storedPath = defaults.string(forKey: onboardingPathDefaultsKey)
        let storedReq = defaults.string(forKey: onboardingDesignatedRequirementDefaultsKey)
        let storedHash = defaults.string(forKey: onboardingCDHashDefaultsKey)
        if binaryIdentityChanged(
            storedCDHash: storedHash,
            storedPath: storedPath,
            currentCDHash: currentCDHash,
            currentPath: currentPath,
            storedDesignatedRequirement: storedReq,
            currentDesignatedRequirement: currentRequirement
        ) {
            return false
        }
        var changed = false
        if let currentCDHash, !currentCDHash.isEmpty, currentCDHash != storedHash {
            defaults.set(currentCDHash, forKey: onboardingCDHashDefaultsKey)
            changed = true
        }
        if let currentRequirement, !currentRequirement.isEmpty, currentRequirement != storedReq {
            // First-time requirement backfill for legacy onboarding rows (same CDHash path).
            defaults.set(currentRequirement, forKey: onboardingDesignatedRequirementDefaultsKey)
            changed = true
        }
        if changed {
            defaults.set(normalizedBundlePath(currentPath), forKey: onboardingPathDefaultsKey)
            DevTypeLog.identity.info(
                "[Identity] reconciled onboarding identity \(DevTypeLog.publicPathMetadata(normalizedBundlePath(currentPath)), privacy: .public) cdHash=\(currentCDHash ?? "nil", privacy: .public) requirement=\(DevTypeLog.publicTextMetadata(currentRequirement), privacy: .public)"
            )
        }
        return changed
    }

    public static func markOnboardingCompleted(
        cdHash: String?,
        path: String,
        designatedRequirement: String? = nil,
        posture: OnboardingPosture = .completedFull,
        defaults: UserDefaults = .standard
    ) {
        let completedPosture: OnboardingPosture = posture == .completedAccessibilityOnly
            ? .completedAccessibilityOnly
            : .completedFull
        defaults.set(true, forKey: onboardingCompletedDefaultsKey)
        defaults.set(false, forKey: onboardingDeferredDefaultsKey)
        defaults.set(completedPosture.rawValue, forKey: onboardingPostureDefaultsKey)
        defaults.set(normalizedBundlePath(path), forKey: onboardingPathDefaultsKey)
        if let cdHash, !cdHash.isEmpty {
            defaults.set(cdHash, forKey: onboardingCDHashDefaultsKey)
        }
        let requirement = designatedRequirement
            ?? ProcessIdentity.shared.cachedDesignatedRequirementString
        if let requirement, !requirement.isEmpty {
            defaults.set(requirement, forKey: onboardingDesignatedRequirementDefaultsKey)
        }
        DevTypeLog.identity.info(
            "[Identity] onboardingCompleted=true posture=\(completedPosture.rawValue, privacy: .public) \(DevTypeLog.publicPathMetadata(normalizedBundlePath(path)), privacy: .public) cdHash=\(cdHash ?? "nil", privacy: .public)"
        )
    }

    /// Marks first-run onboarding as explicitly deferred so users who decline Accessibility can
    /// open Home in limited mode without repeating the full five-step wizard on the next launch.
    public static func markOnboardingDeferred(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: onboardingDeferredDefaultsKey)
        if !defaults.bool(forKey: onboardingCompletedDefaultsKey) {
            defaults.set(OnboardingPosture.deferred.rawValue, forKey: onboardingPostureDefaultsKey)
        }
        DevTypeLog.identity.info("[Identity] onboardingDeferred=true")
    }

    public static func isOnboardingDeferred(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: onboardingDeferredDefaultsKey)
    }

    /// Records that Setup was open when DevType quit.
    public static func markReopenSetupOnLaunch(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: reopenSetupOnLaunchDefaultsKey)
        DevTypeLog.identity.info("[Identity] reopenSetupOnLaunch=true")
    }

    /// Returns whether Setup should open on this launch, and forgets it so it happens once.
    @discardableResult
    public static func consumeReopenSetupOnLaunch(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.bool(forKey: reopenSetupOnLaunchDefaultsKey) else { return false }
        defaults.removeObject(forKey: reopenSetupOnLaunchDefaultsKey)
        return true
    }

    /// Records which permissions a relaunch is meant to apply. One that is still off afterwards may
    /// be held back by an old entry in System Settings.
    public static func markRelaunchedToApply(_ kinds: Set<PermissionKind>, defaults: UserDefaults = .standard) {
        guard !kinds.isEmpty else {
            defaults.removeObject(forKey: relaunchedToApplyDefaultsKey)
            return
        }
        defaults.set(kinds.map { String(describing: $0) }.sorted(), forKey: relaunchedToApplyDefaultsKey)
    }

    /// Returns the permissions the last relaunch was meant to apply, and forgets them.
    public static func consumeRelaunchedToApply(defaults: UserDefaults = .standard) -> Set<PermissionKind> {
        guard let names = defaults.stringArray(forKey: relaunchedToApplyDefaultsKey) else { return [] }
        defaults.removeObject(forKey: relaunchedToApplyDefaultsKey)
        return Set(PermissionKind.allCases.filter { names.contains(String(describing: $0)) })
    }

    /// Remembers, or forgets, the user's choice to go on without Input Monitoring.
    public static func setContinuedWithoutInputMonitoring(_ continued: Bool, defaults: UserDefaults = .standard) {
        if continued {
            defaults.set(true, forKey: continuedWithoutInputMonitoringDefaultsKey)
        } else {
            defaults.removeObject(forKey: continuedWithoutInputMonitoringDefaultsKey)
        }
    }

    public static func continuedWithoutInputMonitoring(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: continuedWithoutInputMonitoringDefaultsKey)
    }

    /// Returns the persisted onboarding posture, falling back gracefully for legacy defaults that
    /// recorded only `onboardingCompleted` or `onboardingDeferred`.
    public static func onboardingPosture(defaults: UserDefaults = .standard) -> OnboardingPosture {
        if defaults.bool(forKey: onboardingCompletedDefaultsKey) {
            if let raw = defaults.string(forKey: onboardingPostureDefaultsKey),
               let stored = OnboardingPosture(rawValue: raw),
               stored.isCompleted {
                return stored
            }
            return .completedFull
        }
        if defaults.bool(forKey: onboardingDeferredDefaultsKey) {
            return .deferred
        }
        return .notStarted
    }

    /// Upgrades a persisted `.completedAccessibilityOnly` posture to `.completedFull` once Input
    /// Monitoring is granted, so a later Input Monitoring revocation routes to Recovery again
    /// instead of only the Home banner. Returns `true` when the stored posture changed.
    @discardableResult
    public static func upgradeOnboardingPostureIfNeeded(
        canListenTap: Bool,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard canListenTap,
              onboardingPosture(defaults: defaults) == .completedAccessibilityOnly else {
            return false
        }
        defaults.set(OnboardingPosture.completedFull.rawValue, forKey: onboardingPostureDefaultsKey)
        DevTypeLog.identity.info(
            "[Identity] onboarding posture upgraded completedAccessibilityOnly → completedFull (Input Monitoring granted)"
        )
        return true
    }

    /// Promotes a deferred onboarding state to `.completedFull` once both Accessibility and Input
    /// Monitoring are granted and binary identity loading has finished. Returns `true` when
    /// promotion occurred.
    @discardableResult
    public static func promoteDeferredOnboardingIfReady(
        canUseAX: Bool,
        canListenTap: Bool = true,
        cdHash: String?,
        path: String,
        designatedRequirement: String? = nil,
        cdHashLoadFinished: Bool,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard isOnboardingDeferred(defaults: defaults),
              !isOnboardingCompleted(defaults: defaults),
              canUseAX,
              canListenTap,
              cdHashLoadFinished else {
            return false
        }
        markOnboardingCompleted(
            cdHash: cdHash,
            path: path,
            designatedRequirement: designatedRequirement,
            posture: .completedFull,
            defaults: defaults
        )
        return true
    }

    /// After Recovery re-grant for a new binary identity, update stored onboarding CDHash/path
    /// so the next launch does not re-open Recovery in a loop.
    public static func updateOnboardingIdentity(
        cdHash: String?,
        path: String,
        designatedRequirement: String? = nil,
        defaults: UserDefaults = .standard
    ) {
        guard defaults.bool(forKey: onboardingCompletedDefaultsKey) else { return }
        defaults.set(normalizedBundlePath(path), forKey: onboardingPathDefaultsKey)
        if let cdHash, !cdHash.isEmpty {
            defaults.set(cdHash, forKey: onboardingCDHashDefaultsKey)
        }
        let requirement = designatedRequirement
            ?? ProcessIdentity.shared.cachedDesignatedRequirementString
        if let requirement, !requirement.isEmpty {
            defaults.set(requirement, forKey: onboardingDesignatedRequirementDefaultsKey)
        }
        DevTypeLog.identity.info(
            "[Identity] updated onboarding identity \(DevTypeLog.publicPathMetadata(normalizedBundlePath(path)), privacy: .public) cdHash=\(cdHash ?? "nil", privacy: .public)"
        )
    }

    public static func isOnboardingCompleted(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: onboardingCompletedDefaultsKey)
    }

    public static func shouldReOnboardForIdentityChange(
        defaults: UserDefaults = .standard,
        currentCDHash: String?,
        currentPath: String,
        currentDesignatedRequirement: String? = nil
    ) -> Bool {
        guard defaults.bool(forKey: onboardingCompletedDefaultsKey) else { return false }
        return binaryIdentityChanged(
            storedCDHash: defaults.string(forKey: onboardingCDHashDefaultsKey),
            storedPath: defaults.string(forKey: onboardingPathDefaultsKey),
            currentCDHash: currentCDHash,
            currentPath: currentPath,
            storedDesignatedRequirement: defaults.string(forKey: onboardingDesignatedRequirementDefaultsKey),
            currentDesignatedRequirement: currentDesignatedRequirement
        )
    }
}
