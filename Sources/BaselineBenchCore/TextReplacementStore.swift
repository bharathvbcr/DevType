import Foundation

/// Pure representation of one macOS `NSUserReplacementItems` entry.
public struct TextReplacementEntry: Equatable, Sendable {
    public var on: Int
    public var replace: String
    public var with: String

    public init(on: Int = 1, replace: String, with: String) {
        self.on = on
        self.replace = replace
        self.with = with
    }

    public func toDictionary() -> [String: Any] {
        ["on": on, "replace": replace, "with": with]
    }

    public static func fromDictionary(_ dict: [String: Any]) -> TextReplacementEntry? {
        guard let replace = dict["replace"] as? String,
              let with = dict["with"] as? String else { return nil }
        let on = (dict["on"] as? NSNumber)?.intValue ?? 1
        return TextReplacementEntry(on: on, replace: replace, with: with)
    }
}

/// Pure plist-data snapshot and mutation helpers for `NSUserReplacementItems`.
///
/// The live executable wraps these with `CFPreferencesCopyAppValue` / `CFPreferencesSetAppValue`
/// so backup and restore can be unit-tested deterministically without touching user defaults.
public enum TextReplacementStore {
    public static let defaultsKey = "NSUserReplacementItems"

    /// Encodes a raw `NSUserReplacementItems` array to binary plist data for exact backup/restore.
    public static func encodeBackup(_ rawItems: [[String: Any]]?) throws -> Data? {
        guard let rawItems else { return nil }
        return try PropertyListSerialization.data(
            fromPropertyList: rawItems,
            format: .binary,
            options: 0
        )
    }

    /// Decodes a previously encoded backup back into the raw array.
    public static func decodeBackup(_ data: Data?) throws -> [[String: Any]]? {
        guard let data else { return nil }
        let object = try PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        )
        return object as? [[String: Any]]
    }

    /// Returns a new array with `entry` inserted or replacing any existing entry with the same `replace` key.
    public static func upserting(
        _ entry: TextReplacementEntry,
        into existing: [[String: Any]]
    ) -> [[String: Any]] {
        var filtered = existing.filter { ($0["replace"] as? String) != entry.replace }
        filtered.append(entry.toDictionary())
        return filtered
    }

    /// Removes any entry matching `trigger` from `existing`.
    public static func removing(
        trigger: String,
        from existing: [[String: Any]]
    ) -> [[String: Any]] {
        existing.filter { ($0["replace"] as? String) != trigger }
    }
}
