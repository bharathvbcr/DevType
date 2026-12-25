import Foundation

/// Which version of which secrets a copy holds: IDs and edit dates, never titles or values.
///
/// An export or sync date alone cannot answer that. A secret that syncs in later keeps the edit
/// date from the other Mac, which can be older than the export that never contained it.
public struct SecretVersions: Equatable {
    public let editDates: [UUID: Date]

    public init(_ secrets: [SecretModel] = []) {
        editDates = Dictionary(secrets.map { ($0.id, $0.updatedAt) }, uniquingKeysWith: max)
    }

    init(propertyList: [String: Date]) {
        editDates = Dictionary(uniqueKeysWithValues: propertyList.compactMap { key, date in
            UUID(uuidString: key).map { ($0, date) }
        })
    }

    var propertyList: [String: Date] {
        Dictionary(uniqueKeysWithValues: editDates.map { ($0.key.uuidString, $0.value) })
    }

    /// How many of `secrets` this copy does not hold in their current version. The sync vault
    /// stores whole seconds, so dates less than a second apart are the same version.
    public func missingCount(from secrets: [SecretModel]) -> Int {
        secrets.filter { secret in
            guard let copied = editDates[secret.id] else { return true }
            return abs(copied.timeIntervalSince(secret.updatedAt)) >= 1
        }.count
    }
}

/// Whether the secrets in this Mac's vault could be recovered if its Keychain were lost.
public enum BackupStatus: Equatable {
    /// There are no secrets.
    case notNeeded
    /// Never exported, but the library's encrypted sync vault holds a copy. That is not a backup:
    /// a deletion or a mistake syncs into it too.
    case syncedCopy
    /// Never exported, and this many secrets are not known to have reached the sync vault.
    case unsynced(Int)
    case never
    /// This many secrets are not in the last export in their current version.
    case stale(Int)
    case current(Date)

    /// `synced` is what the library's sync vault is known to hold, or `nil` without a vault.
    public static func evaluate(
        secrets: [SecretModel],
        lastExport: (date: Date, versions: SecretVersions)?,
        synced: SecretVersions?
    ) -> BackupStatus {
        guard !secrets.isEmpty else { return .notNeeded }
        if let lastExport {
            let changed = lastExport.versions.missingCount(from: secrets)
            return changed == 0 ? .current(lastExport.date) : .stale(changed)
        }
        guard let synced else { return .never }
        let unsynced = synced.missingCount(from: secrets)
        return unsynced == 0 ? .syncedCopy : .unsynced(unsynced)
    }

    /// The status of `secrets` in `store`'s library. A vault that holds an unknown set of secrets,
    /// because it was never opened on this Mac, counts as holding none of them.
    public static func evaluate(
        secrets: [SecretModel],
        in store: SnippetStore,
        preferences: SecretBackupPreferences
    ) -> BackupStatus {
        var synced: SecretVersions?
        if let packageURL = store.activePackageURL, SecretSyncVault.hasSyncVault(in: packageURL) {
            synced = SecretBackupPreferences(defaults: store.deviceDefaults).syncedCopy(in: packageURL)
                ?? SecretVersions()
        }
        return evaluate(secrets: secrets, lastExport: preferences.lastExport, synced: synced)
    }

    public var needsAttention: Bool {
        switch self {
        case .never, .stale, .unsynced: return true
        case .notNeeded, .syncedCopy, .current: return false
        }
    }
}

/// When the vault was last exported from this Mac. Device-local, because an export here says
/// nothing about another Mac's vault. Beside the dates it keeps the `SecretVersions` an export or
/// the sync vault holds, so a secret that is in neither can be told apart.
public struct SecretBackupPreferences {
    public static let lastExportDateKey = "devtype.secrets.backup.lastExportDate"
    public static let exportedVersionsKey = "devtype.secrets.backup.exportedVersions"
    public static let nudgeDismissedAtKey = "devtype.secrets.backup.nudgeDismissedAt"
    /// One record, for the library this Mac last synced: `path` and `versions`.
    public static let syncedCopyKey = "devtype.secrets.sync.syncedCopy"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var lastExportDate: Date? {
        defaults.object(forKey: Self.lastExportDateKey) as? Date
    }

    public var lastExport: (date: Date, versions: SecretVersions)? {
        guard let lastExportDate else { return nil }
        let versions = defaults.dictionary(forKey: Self.exportedVersionsKey) as? [String: Date]
        return (lastExportDate, SecretVersions(propertyList: versions ?? [:]))
    }

    public var nudgeDismissedAt: Date? {
        defaults.object(forKey: Self.nudgeDismissedAtKey) as? Date
    }

    /// `secrets` is the library as it was before the export began reading, so an edit made while it
    /// ran counts as changed since.
    public func recordExport(startedAt: Date, secrets: [SecretModel]) {
        defaults.set(startedAt, forKey: Self.lastExportDateKey)
        defaults.set(SecretVersions(secrets).propertyList, forKey: Self.exportedVersionsKey)
    }

    /// What `packageURL`'s sync vault held when this Mac last read or wrote it. Survives a
    /// relaunch, because the vault is locked after every one and cannot be asked again.
    func syncedCopy(in packageURL: URL) -> SecretVersions? {
        guard let record = defaults.dictionary(forKey: Self.syncedCopyKey),
              record["path"] as? String == packageURL.standardizedFileURL.path,
              let versions = record["versions"] as? [String: Date] else { return nil }
        return SecretVersions(propertyList: versions)
    }

    func recordSyncedCopy(_ versions: SecretVersions, in packageURL: URL) {
        guard syncedCopy(in: packageURL) != versions else { return }
        defaults.set(
            ["path": packageURL.standardizedFileURL.path, "versions": versions.propertyList] as [String: Any],
            forKey: Self.syncedCopyKey
        )
    }

    /// Follows a vault that moved with its library.
    func moveSyncedCopy(from oldPackageURL: URL, to newPackageURL: URL) {
        guard let versions = syncedCopy(in: oldPackageURL) else { return }
        recordSyncedCopy(versions, in: newPackageURL)
    }

    func forgetSyncedCopy(in packageURL: URL) {
        guard syncedCopy(in: packageURL) != nil else { return }
        defaults.removeObject(forKey: Self.syncedCopyKey)
    }

    public func dismissNudge(at date: Date = Date()) {
        defaults.set(date, forKey: Self.nudgeDismissedAtKey)
    }

    /// Forgets the export after a vault reset: what is saved next has not been backed up.
    public func clear() {
        defaults.removeObject(forKey: Self.lastExportDateKey)
        defaults.removeObject(forKey: Self.exportedVersionsKey)
        defaults.removeObject(forKey: Self.nudgeDismissedAtKey)
    }

    /// The one-time reminder shows for a vault that was never exported, until it is dismissed.
    public func shouldShowNudge(for status: BackupStatus) -> Bool {
        status == .never && nudgeDismissedAt == nil
    }
}
