import ExpanderEngine
import Foundation

/// In-memory draft cache for unpinned `FillInPanel` sessions.
///
/// Drafts are keyed by snippet title and field signature and expire after a short
/// TTL (5 minutes by default). Nothing is written to disk or persisted across
/// app launches so sensitive form text stays strictly ephemeral.
final class FillInDraftStore {
    struct FieldSignature: Hashable {
        enum KindSignature: Hashable {
            case text
            case area
            case popup([String])
            case date(String)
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
                case .date(let format):
                    self = .date(format)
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

    struct Key: Hashable {
        let title: String
        let fields: [FieldSignature]

        init(title: String, fields: [FillField]) {
            self.title = title
            self.fields = fields.map(FieldSignature.init)
        }
    }

    private struct Entry {
        let values: [Int: String]
        let savedAt: Date
    }

    static let defaultTTL: TimeInterval = 5 * 60
    static let shared = FillInDraftStore()

    private let ttl: TimeInterval
    private let now: () -> Date
    private var entries: [Key: Entry] = [:]

    init(ttl: TimeInterval = FillInDraftStore.defaultTTL, now: @escaping () -> Date = Date.init) {
        self.ttl = ttl
        self.now = now
    }

    func save(_ values: [Int: String], for key: Key) {
        let timestamp = now()
        pruneExpired(at: timestamp)
        entries[key] = Entry(values: values, savedAt: timestamp)
    }

    func restore(for key: Key) -> [Int: String]? {
        guard let entry = entries[key] else { return nil }
        let elapsed = now().timeIntervalSince(entry.savedAt)
        guard elapsed >= 0, elapsed < ttl else {
            entries.removeValue(forKey: key)
            return nil
        }
        return entry.values
    }

    func clear(for key: Key) {
        entries.removeValue(forKey: key)
    }

    func clearAll() {
        entries.removeAll()
    }

    private func pruneExpired(at currentTime: Date) {
        entries = entries.filter { _, entry in
            let elapsed = currentTime.timeIntervalSince(entry.savedAt)
            return elapsed >= 0 && elapsed < ttl
        }
    }
}
