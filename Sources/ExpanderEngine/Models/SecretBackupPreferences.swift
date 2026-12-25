import Foundation

/// Whether the secrets in this Mac's vault could be recovered if its Keychain were lost.
public enum BackupStatus: Equatable {
    /// There are no secrets.
    case notNeeded
    /// Never exported, but the library's encrypted sync vault holds a copy. That is not a backup:
    /// a deletion or a mistake syncs into it too.
    case syncedCopy
    case never
    /// This many secrets were added or edited after the last export.
    case stale(Int)
    case current(Date)

    public static func evaluate(
        secretUpdatedAt: [Date],
        lastExportDate: Date?,
        hasSyncVault: Bool
    ) -> BackupStatus {
        guard !secretUpdatedAt.isEmpty else { return .notNeeded }
        guard let lastExportDate else { return hasSyncVault ? .syncedCopy : .never }
        let changed = secretUpdatedAt.filter { $0 > lastExportDate }.count
        return changed == 0 ? .current(lastExportDate) : .stale(changed)
    }

    public var needsAttention: Bool {
        switch self {
        case .never, .stale: return true
        case .notNeeded, .syncedCopy, .current: return false
        }
    }
}

/// When the vault was last exported from this Mac. Device-local, because an export here says
/// nothing about another Mac's vault. Stores dates only, never which secrets were exported.
public struct SecretBackupPreferences {
    public static let lastExportDateKey = "devtype.secrets.backup.lastExportDate"
    public static let nudgeDismissedAtKey = "devtype.secrets.backup.nudgeDismissedAt"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var lastExportDate: Date? {
        defaults.object(forKey: Self.lastExportDateKey) as? Date
    }

    public var nudgeDismissedAt: Date? {
        defaults.object(forKey: Self.nudgeDismissedAtKey) as? Date
    }

    /// `startedAt` is when the export began reading, so an edit made while it ran counts as
    /// changed since.
    public func recordExport(startedAt: Date) {
        defaults.set(startedAt, forKey: Self.lastExportDateKey)
    }

    public func dismissNudge(at date: Date = Date()) {
        defaults.set(date, forKey: Self.nudgeDismissedAtKey)
    }

    /// Forgets the export after a vault reset: what is saved next has not been backed up.
    public func clear() {
        defaults.removeObject(forKey: Self.lastExportDateKey)
        defaults.removeObject(forKey: Self.nudgeDismissedAtKey)
    }

    /// The one-time reminder shows for a vault that was never exported, until it is dismissed.
    public func shouldShowNudge(for status: BackupStatus) -> Bool {
        status == .never && nudgeDismissedAt == nil
    }
}
