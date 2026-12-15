import Foundation
import SQLite3

/// Imports macOS Text Replacements and aText `.plist` exports (both XML and binary)
/// as well as live replacements from the local KeyboardServices SQLite database
/// (`~/Library/KeyboardServices/TextReplacements.db`) and global preferences domain.
///
/// Supported property list shapes:
/// 1. Exported top-level array of dictionaries (`shortcut` + `phrase`, optional `on` flag).
/// 2. Global-preferences dictionary (`NSUserDictionaryReplacementItems` or legacy
///    `NSUserReplacementItems` array of dictionaries with `replace` + `with`, optional `on` flag).
public enum MacOSTextReplacementImporter {

    public static let defaultGroupName = "macOS Text Replacements"
    public static let liveSourceIdentifier = "macOS Text Replacements"

    private static let globalDomainKeys = [
        "NSUserDictionaryReplacementItems",
        "NSUserReplacementItems"
    ]

    private static let sqliteBusyTimeoutMilliseconds: Int32 = 250

    public struct ImportResult: Equatable {
        public var groups: [SnippetGroup]
        public var snippetCount: Int
        public var sourcePath: String
        public var skippedEmptyTrigger: Int
        public var skippedMalformedEntries: Int
        public var skippedOversized: Int
        public var diagnostics: [SnippetImporter.ImportDiagnostic]

        public init(
            groups: [SnippetGroup],
            snippetCount: Int,
            sourcePath: String,
            skippedEmptyTrigger: Int = 0,
            skippedMalformedEntries: Int = 0,
            skippedOversized: Int = 0,
            diagnostics: [SnippetImporter.ImportDiagnostic] = []
        ) {
            self.groups = groups
            self.snippetCount = snippetCount
            self.sourcePath = sourcePath
            self.skippedEmptyTrigger = skippedEmptyTrigger
            self.skippedMalformedEntries = skippedMalformedEntries
            self.skippedOversized = skippedOversized
            self.diagnostics = diagnostics
        }
    }

    // MARK: - Detection

    /// Default path to the local user's KeyboardServices Text Replacements SQLite database.
    public static func keyboardServicesDatabaseURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("KeyboardServices", isDirectory: true)
            .appendingPathComponent("TextReplacements.db", isDirectory: false)
    }

    /// Returns the KeyboardServices SQLite database URL if it exists and contains at least
    /// one active (non-deleted) macOS Text Replacement row.
    public static func detectKeyboardServicesDatabaseURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        let dbURL = keyboardServicesDatabaseURL(homeDirectory: homeDirectory)
        guard let items = try? readKeyboardServicesItems(at: dbURL, rowLimit: 1), !items.isEmpty else {
            return nil
        }
        return dbURL
    }

    /// Default path to the local user's global preferences property list.
    public static func globalPreferencesURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Preferences", isDirectory: true)
            .appendingPathComponent(".GlobalPreferences.plist", isDirectory: false)
    }

    /// Returns the global preferences URL if live macOS Text Replacements are present
    /// in the local global preferences domain or `.GlobalPreferences.plist`.
    public static func detectGlobalPreferencesURL(
        domainProvider: () -> [String: Any]? = {
            UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        },
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        let prefsURL = globalPreferencesURL(homeDirectory: homeDirectory)
        if let domain = domainProvider(),
           let items = extractGlobalDomainItems(from: domain),
           !items.isEmpty {
            return prefsURL
        }
        guard let data = try? SnippetImporter.SnippetImportLimits.boundedSourceData(at: prefsURL),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil
              ),
              let dict = plist as? [String: Any],
              let items = extractGlobalDomainItems(from: dict),
              !items.isEmpty else {
            return nil
        }
        return prefsURL
    }

    /// Returns `true` iff a decoded property list matches a recognized macOS Text Replacement
    /// export array or global-preferences dictionary. Unrelated plists (such as `Info.plist`)
    /// return `false`.
    public static func canImport(propertyList: Any) -> Bool {
        if let dict = propertyList as? [String: Any] {
            return extractGlobalDomainItems(from: dict) != nil
        }
        if let array = propertyList as? [Any] {
            return array.contains { element in
                guard let item = element as? [String: Any] else { return false }
                let hasExportPair = item["shortcut"] != nil && item["phrase"] != nil
                let hasGlobalPair = item["replace"] != nil && item["with"] != nil
                return hasExportPair || hasGlobalPair
            }
        }
        return false
    }

    // MARK: - File Import

    public static func importFile(
        _ url: URL,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> ImportResult {
        try importFile(url, budget: SnippetImporter.ResourceBudget(limits: limits))
    }

    internal static func importFile(
        _ url: URL,
        budget: SnippetImporter.ResourceBudget
    ) throws -> ImportResult {
        try budget.registerFile(url)
        guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
            throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
        }
        try budget.consumeBytes(data.count, from: url)

        let parsed: Any
        do {
            parsed = try PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            )
        } catch {
            throw SnippetImporter.ImportError.malformedSource(url.path)
        }

        guard let rawItems = extractRawItems(from: parsed) else {
            throw SnippetImporter.ImportError.unrecognizedSource(url.path)
        }

        let groupName = groupNameForFile(url)
        return try parseItems(
            rawItems,
            groupName: groupName,
            sourcePath: url.path,
            budget: budget,
            chargeItemBytes: false
        )
    }

    // MARK: - Live Import

    /// Reads live macOS Text Replacements from `~/Library/KeyboardServices/TextReplacements.db`,
    /// falling back to the local global preferences domain and
    /// `~/Library/Preferences/.GlobalPreferences.plist`.
    public static func importLive(
        keyboardServicesDatabaseURL: URL? = nil,
        domainProvider: () -> [String: Any]? = {
            UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        },
        globalPreferencesURL: URL? = nil,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> ImportResult {
        try importLive(
            keyboardServicesDatabaseURL: keyboardServicesDatabaseURL,
            domainProvider: domainProvider,
            globalPreferencesURL: globalPreferencesURL,
            budget: SnippetImporter.ResourceBudget(limits: limits)
        )
    }

    internal static func importLive(
        keyboardServicesDatabaseURL: URL? = nil,
        domainProvider: () -> [String: Any]? = {
            UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        },
        globalPreferencesURL: URL? = nil,
        budget: SnippetImporter.ResourceBudget
    ) throws -> ImportResult {
        let dbURL = keyboardServicesDatabaseURL ?? Self.keyboardServicesDatabaseURL()
        // Bound the read by the import budget before any row is materialized: one row past the
        // remaining snippet budget proves the database is over it, and row text counts against
        // the remaining byte budget while it is read.
        let remainingSnippets = max(0, budget.limits.maxSnippetCount - budget.snippetCount)
        let remainingBytes = max(0, budget.limits.maxAggregateBytes - budget.aggregateBytes)
        if let rows = try readKeyboardServicesItems(
            at: dbURL,
            rowLimit: remainingSnippets + 1,
            maxTextBytes: remainingBytes
        ), !rows.isEmpty {
            guard rows.count <= remainingSnippets else {
                throw SnippetImporter.ImportError.resourceLimitExceeded(.snippetCount)
            }
            try budget.registerVirtualEntry("macos-text-replacements:keyboard-services")
            let sqliteResult = try parseItems(
                rows,
                groupName: defaultGroupName,
                sourcePath: liveSourceIdentifier,
                budget: budget,
                chargeItemBytes: true
            )
            if sqliteResult.snippetCount > 0 {
                return sqliteResult
            }
        }

        if let domain = domainProvider(),
           let items = extractGlobalDomainItems(from: domain),
           !items.isEmpty {
            try budget.registerVirtualEntry("macos-text-replacements:global-domain")
            return try parseItems(
                items,
                groupName: defaultGroupName,
                sourcePath: liveSourceIdentifier,
                budget: budget,
                chargeItemBytes: true
            )
        }

        let prefsURL = globalPreferencesURL ?? Self.globalPreferencesURL()
        guard FileManager.default.fileExists(atPath: prefsURL.path) else {
            throw SnippetImporter.ImportError.noImportableSnippets(liveSourceIdentifier)
        }

        // A global-preferences file without a replacements array is "nothing to import" for
        // the live path, not an unsupported file the user picked.
        let fileResult: ImportResult
        do {
            fileResult = try importFile(prefsURL, budget: budget)
        } catch SnippetImporter.ImportError.unrecognizedSource {
            throw SnippetImporter.ImportError.noImportableSnippets(liveSourceIdentifier)
        }
        return ImportResult(
            groups: fileResult.groups,
            snippetCount: fileResult.snippetCount,
            sourcePath: liveSourceIdentifier,
            skippedEmptyTrigger: fileResult.skippedEmptyTrigger,
            skippedMalformedEntries: fileResult.skippedMalformedEntries,
            skippedOversized: fileResult.skippedOversized,
            diagnostics: fileResult.diagnostics
        )
    }

    // MARK: - KeyboardServices SQLite Reader

    /// Reads active rows, at most `rowLimit`. Returns `nil` when the database is absent or
    /// unreadable; throws `resourceLimitExceeded(.aggregateBytes)` once the shortcut and phrase
    /// text read so far exceeds `maxTextBytes`.
    private static func readKeyboardServicesItems(
        at url: URL,
        rowLimit: Int,
        maxTextBytes: Int = Int.max
    ) throws -> [[String: Any]]? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }

        var db: OpaquePointer?
        let openResult = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        defer {
            if let db {
                _ = sqlite3_close(db)
            }
        }
        guard openResult == SQLITE_OK, let db else {
            return nil
        }

        _ = sqlite3_busy_timeout(db, sqliteBusyTimeoutMilliseconds)

        let baseSQL = "SELECT ZSHORTCUT, ZPHRASE FROM ZTEXTREPLACEMENTENTRY WHERE COALESCE(ZWASDELETED, 0) = 0"
        let sql = "\(baseSQL) LIMIT \(max(0, rowLimit))"

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            return nil
        }
        defer {
            _ = sqlite3_finalize(statement)
        }

        var rows: [[String: Any]] = []
        var textBytes = 0
        while true {
            let stepResult = sqlite3_step(statement)
            if stepResult == SQLITE_ROW {
                // sqlite3_column_bytes is the stored length, so an oversized row is refused
                // before its text is copied into a Swift string.
                let rowBytes = Int(sqlite3_column_bytes(statement, 0)) + Int(sqlite3_column_bytes(statement, 1))
                guard rowBytes <= maxTextBytes - textBytes else {
                    throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
                }
                textBytes += rowBytes
                var entry: [String: Any] = [:]
                if let shortcut = sqliteColumnText(statement, column: 0) {
                    entry["shortcut"] = shortcut
                }
                if let phrase = sqliteColumnText(statement, column: 1) {
                    entry["phrase"] = phrase
                }
                rows.append(entry)
            } else if stepResult == SQLITE_DONE {
                break
            } else {
                return nil
            }
        }
        return rows
    }

    private static func sqliteColumnText(
        _ statement: OpaquePointer,
        column: Int32
    ) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL,
              let cString = sqlite3_column_text(statement, column) else {
            return nil
        }
        return String(cString: cString)
    }

    // MARK: - Parsing Helpers

    private static func extractRawItems(from propertyList: Any) -> [Any]? {
        if let dict = propertyList as? [String: Any] {
            return extractGlobalDomainItems(from: dict)
        }
        if let array = propertyList as? [Any] {
            return canImport(propertyList: array) ? array : nil
        }
        return nil
    }

    private static func extractGlobalDomainItems(from dict: [String: Any]) -> [Any]? {
        var fallbackEmpty: [Any]?
        for key in globalDomainKeys {
            guard let items = dict[key] as? [Any] else { continue }
            if !items.isEmpty {
                return items
            }
            if fallbackEmpty == nil {
                fallbackEmpty = items
            }
        }
        return fallbackEmpty
    }

    private static func groupNameForFile(_ url: URL) -> String {
        let filename = url.lastPathComponent
        if filename.caseInsensitiveCompare(".GlobalPreferences.plist") == .orderedSame {
            return defaultGroupName
        }
        let stem = url.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? defaultGroupName : stem
    }

    private static func parseItems(
        _ rawItems: [Any],
        groupName: String,
        sourcePath: String,
        budget: SnippetImporter.ResourceBudget,
        chargeItemBytes: Bool
    ) throws -> ImportResult {
        var skippedEmptyTrigger = 0
        var skippedMalformedEntries = 0
        var skippedOversized = 0
        var diagnostics: [SnippetImporter.ImportDiagnostic] = []
        var snippets: [SnippetModel] = []

        for rawItem in rawItems {
            guard let entry = rawItem as? [String: Any] else {
                skippedMalformedEntries += 1
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: "",
                    groupName: groupName,
                    severity: .skipped,
                    reason: .unsupportedMatch
                ))
                continue
            }

            let rawTrigger = (entry["shortcut"] as? String) ?? (entry["replace"] as? String)
            let trigger = (rawTrigger ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trigger.isEmpty else {
                skippedEmptyTrigger += 1
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: "",
                    groupName: groupName,
                    severity: .skipped,
                    reason: .missingTrigger
                ))
                continue
            }

            guard let phrase = (entry["phrase"] as? String) ?? (entry["with"] as? String) else {
                skippedMalformedEntries += 1
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: String(trigger.prefix(64)),
                    title: "",
                    groupName: groupName,
                    severity: .skipped,
                    reason: .unsupportedMatch
                ))
                continue
            }

            if SnippetImporter.SnippetImportLimits.isOversized(trigger: trigger, replacement: phrase) {
                skippedOversized += 1
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: String(trigger.prefix(64)),
                    title: "",
                    groupName: groupName,
                    severity: .skipped,
                    reason: .oversizedItem
                ))
                continue
            }

            if chargeItemBytes {
                try budget.consumeAdditionalBytes(trigger.utf8.count + phrase.utf8.count)
            }
            try budget.consumeSnippets(1)

            let enabled = parseEnabledFlag(entry["on"])
            snippets.append(SnippetModel(
                title: trigger,
                triggerKeyword: trigger,
                replacementText: phrase,
                isCaseSensitive: false,
                requireWordBoundary: true,
                isPlainText: true,
                enabled: enabled
            ))
        }

        let groups = snippets.isEmpty ? [] : [SnippetGroup(name: groupName, snippets: snippets)]
        return ImportResult(
            groups: groups,
            snippetCount: snippets.count,
            sourcePath: sourcePath,
            skippedEmptyTrigger: skippedEmptyTrigger,
            skippedMalformedEntries: skippedMalformedEntries,
            skippedOversized: skippedOversized,
            diagnostics: diagnostics
        )
    }

    private static func parseEnabledFlag(_ rawValue: Any?) -> Bool {
        guard let rawValue else { return true }
        if let number = rawValue as? NSNumber {
            return number.boolValue
        }
        if let boolValue = rawValue as? Bool {
            return boolValue
        }
        if let intValue = rawValue as? Int {
            return intValue != 0
        }
        if let stringValue = rawValue as? String {
            switch stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "0", "false", "no":
                return false
            case "1", "true", "yes":
                return true
            default:
                return true
            }
        }
        return true
    }
}
