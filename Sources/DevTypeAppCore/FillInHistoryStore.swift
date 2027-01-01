import ExpanderEngine
import Foundation

/// Local-first store for last submitted values of opted-in (`remember=yes`) fill-in fields.
///
/// Entries are keyed by snippet title and field signature (using `rawDefaultValue` so dynamic
/// defaults remain stable across evaluations). The shared store persists to a device-local JSON
/// file under `SupportDirectory` excluded from cloud backup (`isExcludedFromBackup`), while
/// `init(storageURL:)` defaults to `nil` for in-memory session caches.
/// Secret snippet flows must never read from or write to this store.
final class FillInHistoryStore {
    struct FieldSignature: Hashable, Codable {
        enum KindSignature: Hashable, Codable {
            case text
            case area
            case popup([String])
            case part
            case conditional([String])

            init(_ kind: FillField.Kind) {
                switch kind {
                case .text:
                    self = .text
                case .area:
                    self = .area
                case .popup(let options):
                    self = .popup(options)
                case .part:
                    self = .part
                case .conditional(let options):
                    self = .conditional(options)
                }
            }
        }

        let id: Int
        let name: String
        let kind: KindSignature
        let defaultValue: String

        init(_ field: FillField) {
            self.id = field.id
            self.name = field.name
            self.kind = KindSignature(field.kind)
            self.defaultValue = field.rawDefaultValue
        }
    }

    struct Key: Hashable, Codable {
        let title: String
        let fields: [FieldSignature]

        init(title: String, fields: [FillField]) {
            self.title = title
            self.fields = fields.map(FieldSignature.init)
        }
    }

    private struct PersistedEntry: Codable {
        let key: Key
        let values: [Int: String]
    }

    static let defaultFileName = "fill-in-history.json"

    static var defaultStorageURL: URL {
        SupportDirectory.file(defaultFileName)
    }

    static let shared = FillInHistoryStore(storageURL: defaultStorageURL)

    let storageURL: URL?
    private var entries: [Key: [Int: String]] = [:]

    /// Creates a history store. Pass `nil` (default) for an in-memory session cache,
    /// or a local file URL for on-device persistence excluded from cloud backups.
    init(storageURL: URL? = nil) {
        self.storageURL = storageURL
        loadFromDiskIfNeeded()
    }

    /// Saves only values for fields where `rememberLastValue` is `true`.
    func save(_ values: [Int: String], for key: Key, fields: [FillField]) {
        let allowedIDs = Set(fields.filter(\.rememberLastValue).map(\.id))
        guard !allowedIDs.isEmpty else {
            if entries.removeValue(forKey: key) != nil {
                persistToDiskIfNeeded()
            }
            return
        }

        var filtered: [Int: String] = [:]
        for id in allowedIDs {
            if let value = values[id] {
                filtered[id] = value
            }
        }

        if filtered.isEmpty {
            if entries.removeValue(forKey: key) != nil {
                persistToDiskIfNeeded()
            }
            return
        }

        entries[key] = filtered
        persistToDiskIfNeeded()
    }

    /// Restores remembered values restricted to fields where `rememberLastValue` is `true`.
    func restore(for key: Key, fields: [FillField]) -> [Int: String]? {
        guard let stored = entries[key] else { return nil }
        let allowedIDs = Set(fields.filter(\.rememberLastValue).map(\.id))
        guard !allowedIDs.isEmpty else { return nil }

        var filtered: [Int: String] = [:]
        for id in allowedIDs {
            if let value = stored[id] {
                filtered[id] = value
            }
        }
        return filtered.isEmpty ? nil : filtered
    }

    func clear(for key: Key) {
        guard entries.removeValue(forKey: key) != nil else { return }
        persistToDiskIfNeeded()
    }

    func clearAll() {
        entries.removeAll()
        persistToDiskIfNeeded()
    }

    private func loadFromDiskIfNeeded() {
        guard let storageURL,
              let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([PersistedEntry].self, from: data) else {
            return
        }
        var loaded: [Key: [Int: String]] = [:]
        for item in decoded {
            loaded[item.key] = item.values
        }
        entries = loaded
    }

    private func persistToDiskIfNeeded() {
        guard var storageURL else { return }
        let fileManager = FileManager.default
        if entries.isEmpty {
            try? fileManager.removeItem(at: storageURL)
            return
        }

        let directory = storageURL.deletingLastPathComponent()
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let payload = entries.map { PersistedEntry(key: $0.key, values: $0.value) }
        guard let data = try? JSONEncoder().encode(payload) else { return }
        do {
            // Owner-only before any value is written. Changing the mode afterwards would leave the
            // values readable in between, and for good if that change failed.
            try FilePermissions.atomicWrite(data, to: storageURL)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? storageURL.setResourceValues(values)
        } catch {
            // Local-first best-effort persistence; session cache remains authoritative.
            DevTypeLog.store.error(
                "Fill-in history write failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
        }
    }
}
