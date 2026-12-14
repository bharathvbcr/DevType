import Foundation

/// Persistence for the update checker (`devtype.updates.*`).
///
/// **Automatic checking defaults to on (opt-out).** On fresh installs `automaticCheckEnabled`
/// returns `true` so users discover releases without visiting Preferences first, and turning
/// the switch off persists `false` to stop background checks. A manual "Check for Updates…"
/// from the menu is an explicit request and runs regardless of this flag.
public enum UpdatePreferences {

    /// Posted after a successful check's timestamp and latest-version fields are both durable.
    public static let didChangeNotification = Notification.Name("devtype.updateStatus.didChange")

    public static let automaticCheckEnabledKey = "devtype.updates.automaticCheckEnabled"
    public static let lastCheckDateKey = "devtype.updates.lastCheckDate"
    public static let lastFoundVersionKey = "devtype.updates.lastFoundVersion"
    public static let skippedVersionKey = "devtype.updates.skippedVersion"
    public static let lastFailureDateKey = "devtype.updates.lastFailureDate"
    public static let lastFailureMessageKey = "devtype.updates.lastFailureMessage"
    public static let lastFoundAssetSHA256Key = "devtype.updates.lastFoundAssetSHA256"
    public static let lastFoundRepublishedKey = "devtype.updates.lastFoundRepublished"
    public static let installedAssetSHA256Key = "devtype.updates.installedAssetSHA256"
    public static let installedVersionKey = "devtype.updates.installedVersion"
    public static let skippedAssetSHA256Key = "devtype.updates.skippedAssetSHA256"
    public static let pendingCleanLaunchVersionKey = "devtype.updates.pendingCleanLaunchVersion"
    public static let lastLaunchedVersionKey = "devtype.updates.lastLaunchedVersion"

    /// Minimum spacing between *automatic* checks. A manual check ignores it.
    ///
    /// A day is the shortest interval that is still clearly a background convenience rather than
    /// a polling loop: DevType is a menu-bar agent that can stay running for weeks, and a shorter
    /// window would turn "check for updates" into repeated unrequested traffic to GitHub.
    public static let automaticCheckInterval: TimeInterval = 24 * 60 * 60

    private static var defaults: UserDefaults { .standard }

    // MARK: - Master enable

    /// Whether DevType may check for updates on its own. On by default (opt-out).
    public static var automaticCheckEnabled: Bool {
        get {
            guard defaults.object(forKey: automaticCheckEnabledKey) != nil else { return true }
            return defaults.bool(forKey: automaticCheckEnabledKey)
        }
        set { defaults.set(newValue, forKey: automaticCheckEnabledKey) }
    }

    // MARK: - Check bookkeeping

    /// When a check last *completed successfully*. Never written for a failed check, so a
    /// week of network failures cannot masquerade as a week of clean checks.
    public static var lastSuccessfulCheck: Date? {
        get {
            let seconds = defaults.double(forKey: lastCheckDateKey)
            return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
        }
        set {
            if let newValue {
                defaults.set(newValue.timeIntervalSince1970, forKey: lastCheckDateKey)
            } else {
                defaults.removeObject(forKey: lastCheckDateKey)
            }
        }
    }

    /// The newest version seen by any successful check, so Preferences can show a pending
    /// update without re-hitting the network every time the window opens.
    public static var lastFoundVersion: String? {
        get { defaults.string(forKey: lastFoundVersionKey) }
        set {
            if let newValue {
                defaults.set(newValue, forKey: lastFoundVersionKey)
            } else {
                defaults.removeObject(forKey: lastFoundVersionKey)
            }
        }
    }

    /// Commits the user-visible result metadata as one coherent state, then tells open UI to
    /// refresh. Callers observing the notification never see a new timestamp paired with the
    /// previous release version.
    public static func recordSuccessfulCheck(
        at date: Date = Date(),
        latestVersion: AppVersion,
        assetSHA256: String? = nil,
        isRepublished: Bool = false
    ) {
        lastFoundVersion = latestVersion.rawValue
        lastFoundAssetSHA256 = assetSHA256
        lastFoundRepublished = isRepublished
        lastSuccessfulCheck = date
        lastAutomaticCheckFailureDate = nil
        lastAutomaticCheckFailureMessage = nil
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    // MARK: - Automatic check failure tracking

    /// When the last background automatic check failed. Cleared on the next successful check.
    public static var lastAutomaticCheckFailureDate: Date? {
        get {
            let seconds = defaults.double(forKey: lastFailureDateKey)
            return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
        }
        set {
            if let newValue {
                defaults.set(newValue.timeIntervalSince1970, forKey: lastFailureDateKey)
            } else {
                defaults.removeObject(forKey: lastFailureDateKey)
            }
        }
    }

    /// Short user-safe summary of the last background automatic check failure.
    public static var lastAutomaticCheckFailureMessage: String? {
        get { defaults.string(forKey: lastFailureMessageKey) }
        set {
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue, forKey: lastFailureMessageKey)
            } else {
                defaults.removeObject(forKey: lastFailureMessageKey)
            }
        }
    }

    /// Records a background check failure without altering `lastSuccessfulCheck` or
    /// `lastFoundVersion`, then notifies open UI to refresh its non-intrusive status line.
    public static func recordFailure(at date: Date = Date(), message: String) {
        lastAutomaticCheckFailureDate = date
        lastAutomaticCheckFailureMessage = message
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    // MARK: - Republished & installed asset tracking

    /// SHA-256 digest of the DMG asset seen in the latest successful check, if known.
    public static var lastFoundAssetSHA256: String? {
        get { defaults.string(forKey: lastFoundAssetSHA256Key) }
        set {
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue.lowercased(), forKey: lastFoundAssetSHA256Key)
            } else {
                defaults.removeObject(forKey: lastFoundAssetSHA256Key)
            }
        }
    }

    /// True when the latest found release has the same tag as the running build but different
    /// published bytes or build metadata (a `DEVTYPE_ALLOW_REPUBLISH=1` hotfix).
    public static var lastFoundRepublished: Bool {
        get { defaults.bool(forKey: lastFoundRepublishedKey) }
        set { defaults.set(newValue, forKey: lastFoundRepublishedKey) }
    }

    /// SHA-256 digest of the DMG that installed the currently running build, when installed via
    /// the in-app updater. Used to detect republished tags with different bytes.
    public static var installedAssetSHA256: String? {
        get { defaults.string(forKey: installedAssetSHA256Key) }
        set {
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue.lowercased(), forKey: installedAssetSHA256Key)
            } else {
                defaults.removeObject(forKey: installedAssetSHA256Key)
            }
        }
    }

    /// Version string corresponding to `installedAssetSHA256`.
    public static var installedVersion: String? {
        get { defaults.string(forKey: installedVersionKey) }
        set {
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue, forKey: installedVersionKey)
            } else {
                defaults.removeObject(forKey: installedVersionKey)
            }
        }
    }

    /// SHA-256 digest skipped when the user skips a republished build of the same tag.
    public static var skippedAssetSHA256: String? {
        get { defaults.string(forKey: skippedAssetSHA256Key) }
        set {
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue.lowercased(), forKey: skippedAssetSHA256Key)
            } else {
                defaults.removeObject(forKey: skippedAssetSHA256Key)
            }
        }
    }

    /// Version awaiting confirmation that its first launch after an in-app swap succeeded.
    /// The rollback backup (`UpdateInstaller.previousBackupURL(for:)`) is never removed while this is set.
    public static var pendingCleanLaunchVersion: String? {
        get { defaults.string(forKey: pendingCleanLaunchVersionKey) }
        set {
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue, forKey: pendingCleanLaunchVersionKey)
            } else {
                defaults.removeObject(forKey: pendingCleanLaunchVersionKey)
            }
        }
    }

    /// Records that an in-app update swap completed and is about to relaunch.
    public static func recordInstalledUpdate(version: AppVersion, assetSHA256: String?) {
        installedVersion = version.rawValue
        installedAssetSHA256 = assetSHA256
        pendingCleanLaunchVersion = version.rawValue
        lastFoundRepublished = false
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    /// Marks the currently running build as cleanly launched after an in-app update.
    public static func confirmCleanLaunch(currentVersion: AppVersion? = AppVersion.current()) {
        guard let pending = pendingCleanLaunchVersion else { return }
        if let currentVersion,
           let pendingVersion = AppVersion(pending),
           AppVersion.compare(currentVersion, pendingVersion) == .orderedSame {
            pendingCleanLaunchVersion = nil
            NotificationCenter.default.post(name: didChangeNotification, object: nil)
        }
    }

    // MARK: - Pending update query

    /// Returns the unskipped pending update version from `lastFoundVersion` if it is newer than
    /// `currentVersion` (or a republished hotfix of the same version), or `nil` otherwise.
    public static func pendingUpdateVersion(
        currentVersion: AppVersion? = AppVersion.current()
    ) -> AppVersion? {
        guard let currentVersion,
              let foundRaw = lastFoundVersion,
              let found = AppVersion(foundRaw) else {
            return nil
        }

        let comparison = AppVersion.compare(found, currentVersion)
        if comparison == .orderedDescending {
            guard !isSkipped(found, assetSHA256: lastFoundAssetSHA256) else { return nil }
            return found
        }

        if comparison == .orderedSame, lastFoundRepublished {
            guard !isSkipped(found, assetSHA256: lastFoundAssetSHA256) else { return nil }
            return found
        }

        return nil
    }

    // MARK: - Skip

    /// A version the user dismissed with "Skip This Version".
    public static var skippedVersion: String? {
        get { defaults.string(forKey: skippedVersionKey) }
        set {
            if let newValue {
                defaults.set(newValue, forKey: skippedVersionKey)
            } else {
                defaults.removeObject(forKey: skippedVersionKey)
            }
        }
    }

    /// Whether `version` (and optionally a specific republished `assetSHA256`) was skipped.
    ///
    /// Compares parsed versions, not strings, so skipping `1.3.0` also suppresses a
    /// re-announcement of `v1.3.0`. A *newer* release than the skipped one is always announced —
    /// skipping one version must never silently mute every future release. When a republished
    /// build carries a different SHA-256 digest than the skipped digest, it is announced.
    public static func isSkipped(_ version: AppVersion, assetSHA256: String? = nil) -> Bool {
        guard let skipped = skippedVersion.flatMap(AppVersion.init) else { return false }
        let comparison = AppVersion.compare(version, skipped)
        if comparison == .orderedDescending {
            return false
        }
        if comparison == .orderedSame,
           let assetSHA256, !assetSHA256.isEmpty,
           let skippedDigest = skippedAssetSHA256, !skippedDigest.isEmpty,
           assetSHA256.lowercased() != skippedDigest.lowercased() {
            return false
        }
        return true
    }

    public static func skip(_ version: AppVersion, assetSHA256: String? = nil) {
        skippedVersion = version.rawValue
        skippedAssetSHA256 = assetSHA256
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    /// Whether an automatic check is due. False when the user has opted out.
    public static func isAutomaticCheckDue(now: Date = Date()) -> Bool {
        guard automaticCheckEnabled else { return false }
        guard let last = lastSuccessfulCheck else { return true }
        // A clock moved backwards (timezone edit, NTP correction) leaves `last` in the future.
        // Treat that as due rather than blocking checks until real time catches up.
        if last > now { return true }
        return now.timeIntervalSince(last) >= automaticCheckInterval
    }

    // MARK: - Launch version tracking

    /// The `CFBundleShortVersionString` recorded on the most recent launch.
    public static var lastLaunchedVersion: String? {
        get { defaults.string(forKey: lastLaunchedVersionKey) }
        set {
            if let newValue {
                defaults.set(newValue, forKey: lastLaunchedVersionKey)
            } else {
                defaults.removeObject(forKey: lastLaunchedVersionKey)
            }
        }
    }

    /// Records the current launch's `CFBundleShortVersionString` and returns `true` if a
    /// different version was previously recorded (indicating an upgrade or downgrade).
    ///
    /// First launches (no stored version) and unpackaged builds (`nil` or empty version)
    /// return `false` so fresh installs are not mistaken for upgrades.
    @discardableResult
    public static func recordLaunchedVersion(
        _ currentVersion: String?,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard let trimmed = currentVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return false
        }
        let previous = defaults.string(forKey: lastLaunchedVersionKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(trimmed, forKey: lastLaunchedVersionKey)
        guard let previous, !previous.isEmpty else {
            return false
        }
        return previous != trimmed
    }

    /// Clears all update state. Used by tests and by a Preferences "reset" path.
    public static func reset() {
        defaults.removeObject(forKey: automaticCheckEnabledKey)
        defaults.removeObject(forKey: lastCheckDateKey)
        defaults.removeObject(forKey: lastFoundVersionKey)
        defaults.removeObject(forKey: skippedVersionKey)
        defaults.removeObject(forKey: lastFailureDateKey)
        defaults.removeObject(forKey: lastFailureMessageKey)
        defaults.removeObject(forKey: lastFoundAssetSHA256Key)
        defaults.removeObject(forKey: lastFoundRepublishedKey)
        defaults.removeObject(forKey: installedAssetSHA256Key)
        defaults.removeObject(forKey: installedVersionKey)
        defaults.removeObject(forKey: skippedAssetSHA256Key)
        defaults.removeObject(forKey: pendingCleanLaunchVersionKey)
        defaults.removeObject(forKey: lastLaunchedVersionKey)
    }
}
