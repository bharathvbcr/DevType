import Foundation
import SQLite3
import XCTest
@testable import ExpanderEngine

final class MacOSTextReplacementImporterTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-macos-tr-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func removeTempDir(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    private func writePlist(
        _ object: Any,
        format: PropertyListSerialization.PropertyListFormat,
        to url: URL
    ) throws {
        let data = try PropertyListSerialization.data(
            fromPropertyList: object,
            format: format,
            options: 0
        )
        try data.write(to: url)
    }

    private func writeKeyboardServicesDatabase(
        rows: [(shortcut: String?, phrase: String?, wasDeleted: Int?)],
        to url: URL
    ) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var db: OpaquePointer?
        XCTAssertEqual(
            sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil),
            SQLITE_OK
        )
        defer {
            if let db {
                _ = sqlite3_close(db)
            }
        }
        let handle = try XCTUnwrap(db)

        let createSQL = """
        CREATE TABLE ZTEXTREPLACEMENTENTRY (
            Z_PK INTEGER PRIMARY KEY,
            ZSHORTCUT VARCHAR,
            ZPHRASE VARCHAR,
            ZWASDELETED INTEGER
        );
        """
        XCTAssertEqual(sqlite3_exec(handle, createSQL, nil, nil, nil), SQLITE_OK)

        let insertSQL = "INSERT INTO ZTEXTREPLACEMENTENTRY (ZSHORTCUT, ZPHRASE, ZWASDELETED) VALUES (?, ?, ?);"
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle, insertSQL, -1, &statement, nil), SQLITE_OK)
        defer {
            if let statement {
                _ = sqlite3_finalize(statement)
            }
        }
        let prepared = try XCTUnwrap(statement)
        let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        for row in rows {
            _ = sqlite3_reset(prepared)
            _ = sqlite3_clear_bindings(prepared)

            if let shortcut = row.shortcut {
                XCTAssertEqual(sqlite3_bind_text(prepared, 1, shortcut, -1, sqliteTransient), SQLITE_OK)
            } else {
                XCTAssertEqual(sqlite3_bind_null(prepared, 1), SQLITE_OK)
            }

            if let phrase = row.phrase {
                XCTAssertEqual(sqlite3_bind_text(prepared, 2, phrase, -1, sqliteTransient), SQLITE_OK)
            } else {
                XCTAssertEqual(sqlite3_bind_null(prepared, 2), SQLITE_OK)
            }

            if let wasDeleted = row.wasDeleted {
                XCTAssertEqual(sqlite3_bind_int(prepared, 3, Int32(wasDeleted)), SQLITE_OK)
            } else {
                XCTAssertEqual(sqlite3_bind_null(prepared, 3), SQLITE_OK)
            }

            XCTAssertEqual(sqlite3_step(prepared), SQLITE_DONE)
        }
    }

    // MARK: - XML and Binary Export Arrays

    func testXMLPlistArrayImportPreservesFlagsAndDefaults() throws {
        let dir = try makeTempDir("xml-array")
        defer { removeTempDir(dir) }

        let entries: [[String: Any]] = [
            ["shortcut": "omw", "phrase": "On my way!"],
            ["shortcut": ";sig", "phrase": "Best regards,\nAlex", "on": 1],
            ["shortcut": ";old", "phrase": "Legacy signature", "on": 0],
            ["shortcut": ";booloff", "phrase": "Disabled bool", "on": false]
        ]
        let url = dir.appendingPathComponent("Text Substitutions.plist")
        try writePlist(entries, format: .xml, to: url)

        XCTAssertEqual(SnippetImporter.detectKind(at: url), .macOSTextReplacement)

        let plan = try SnippetImporter.prepareImport(from: url)
        XCTAssertEqual(plan.kind, .macOSTextReplacement)
        XCTAssertEqual(plan.kind.rawValue, "macOS Text Replacements")
        XCTAssertEqual(plan.snippetCount, 4)
        XCTAssertTrue(plan.notes.isEmpty)
        XCTAssertTrue(plan.diagnostics.isEmpty)

        let group = try XCTUnwrap(plan.groups.first)
        XCTAssertEqual(group.name, "Text Substitutions")

        let omw = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == "omw" })
        XCTAssertEqual(omw.replacementText, "On my way!")
        XCTAssertTrue(omw.isPlainText)
        XCTAssertTrue(omw.requireWordBoundary)
        XCTAssertFalse(omw.isCaseSensitive)
        XCTAssertTrue(omw.enabled)

        let sig = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == ";sig" })
        XCTAssertTrue(sig.enabled)

        let old = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == ";old" })
        XCTAssertFalse(old.enabled)

        let boolOff = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == ";booloff" })
        XCTAssertFalse(boolOff.enabled)
    }

    func testBinaryPlistArrayImportDecodesCleanly() throws {
        let dir = try makeTempDir("binary-array")
        defer { removeTempDir(dir) }

        let entries: [[String: Any]] = [
            ["shortcut": ";addr", "phrase": "42 Infinite Loop", "on": true],
            ["shortcut": ";brb", "phrase": "Be right back", "on": 0]
        ]
        let url = dir.appendingPathComponent("property list.plist")
        try writePlist(entries, format: .binary, to: url)

        XCTAssertEqual(SnippetImporter.detectKind(at: url), .macOSTextReplacement)

        let plan = try SnippetImporter.prepareImport(from: url)
        XCTAssertEqual(plan.kind, .macOSTextReplacement)
        XCTAssertEqual(plan.snippetCount, 2)

        let group = try XCTUnwrap(plan.groups.first)
        XCTAssertEqual(group.name, "property list")
        XCTAssertEqual(group.snippets.first { $0.triggerKeyword == ";addr" }?.enabled, true)
        XCTAssertEqual(group.snippets.first { $0.triggerKeyword == ";brb" }?.enabled, false)
    }

    // MARK: - Global Preferences Dictionaries

    func testGlobalPreferencesDictionarySupportsModernAndLegacyKeys() throws {
        let dir = try makeTempDir("global-prefs")
        defer { removeTempDir(dir) }

        let modernDict: [String: Any] = [
            "AppleLanguages": ["en-US"],
            "NSUserDictionaryReplacementItems": [
                ["replace": "tyvm", "with": "Thank you very much!", "on": 1],
                ["replace": "np", "with": "No problem", "on": 0]
            ]
        ]
        let modernURL = dir.appendingPathComponent(".GlobalPreferences.plist")
        try writePlist(modernDict, format: .binary, to: modernURL)

        XCTAssertEqual(SnippetImporter.detectKind(at: modernURL), .macOSTextReplacement)
        let modernPlan = try SnippetImporter.prepareImport(from: modernURL)
        XCTAssertEqual(modernPlan.kind, .macOSTextReplacement)
        XCTAssertEqual(modernPlan.groups.first?.name, MacOSTextReplacementImporter.defaultGroupName)
        XCTAssertEqual(modernPlan.snippetCount, 2)
        XCTAssertEqual(modernPlan.groups.first?.snippets.first { $0.triggerKeyword == "tyvm" }?.enabled, true)
        XCTAssertEqual(modernPlan.groups.first?.snippets.first { $0.triggerKeyword == "np" }?.enabled, false)

        let legacyDict: [String: Any] = [
            "NSUserReplacementItems": [
                ["replace": "shrug", "with": "¯\\_(ツ)_/¯"]
            ]
        ]
        let legacyURL = dir.appendingPathComponent("LegacyPrefs.plist")
        try writePlist(legacyDict, format: .xml, to: legacyURL)

        XCTAssertEqual(SnippetImporter.detectKind(at: legacyURL), .macOSTextReplacement)
        let legacyPlan = try SnippetImporter.prepareImport(from: legacyURL)
        XCTAssertEqual(legacyPlan.snippetCount, 1)
        XCTAssertEqual(legacyPlan.groups.first?.snippets.first?.replacementText, "¯\\_(ツ)_/¯")
    }

    // MARK: - Unrelated and Malformed Plists

    func testUnrelatedAndCorruptPlistsAreRejectedAppropriately() throws {
        let dir = try makeTempDir("reject")
        defer { removeTempDir(dir) }

        let infoPlist: [String: Any] = [
            "CFBundleIdentifier": "com.example.App",
            "CFBundleName": "ExampleApp",
            "CFBundleShortVersionString": "1.0"
        ]
        let infoURL = dir.appendingPathComponent("Info.plist")
        try writePlist(infoPlist, format: .xml, to: infoURL)

        XCTAssertNil(SnippetImporter.detectKind(at: infoURL))
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: infoURL)) { error in
            guard case SnippetImporter.ImportError.unrecognizedSource = error else {
                return XCTFail("Expected unrecognizedSource, got \(error)")
            }
        }

        let corruptURL = dir.appendingPathComponent("corrupt.plist")
        try Data("not a valid plist <<<".utf8).write(to: corruptURL)

        XCTAssertNil(SnippetImporter.detectKind(at: corruptURL))
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: corruptURL)) { error in
            guard case SnippetImporter.ImportError.malformedSource = error else {
                return XCTFail("Expected malformedSource, got \(error)")
            }
        }
    }

    // MARK: - Diagnostics, Skipping, and Resource Limits

    func testMissingTriggersAndOversizedEntriesAreSkippedWithNotesAndDiagnostics() throws {
        let dir = try makeTempDir("diagnostics")
        defer { removeTempDir(dir) }

        let hugeTrigger = String(repeating: "a", count: SnippetImporter.SnippetImportLimits.maxTriggerCharacters + 10)
        let hugePhrase = String(repeating: "b", count: SnippetImporter.SnippetImportLimits.maxReplacementCharacters + 10)

        let entries: [[String: Any]] = [
            ["shortcut": "ok", "phrase": "Valid replacement"],
            ["shortcut": "   ", "phrase": "Blank trigger"],
            ["phrase": "Missing shortcut key"],
            ["shortcut": hugeTrigger, "phrase": "Oversized trigger"],
            ["shortcut": "hugebody", "phrase": hugePhrase]
        ]
        let url = dir.appendingPathComponent("Mixed.plist")
        try writePlist(entries, format: .xml, to: url)

        let plan = try SnippetImporter.prepareImport(from: url)
        XCTAssertEqual(plan.snippetCount, 1)
        XCTAssertEqual(plan.skippedOversized, 2)
        XCTAssertTrue(plan.notes.contains(.missingAbbreviationSkipped(2)))
        XCTAssertTrue(plan.notes.contains(.oversizedItemSkipped(2)))

        let missingDiags = plan.diagnostics.filter { $0.reason == .missingTrigger }
        let oversizedDiags = plan.diagnostics.filter { $0.reason == .oversizedItem }
        XCTAssertEqual(missingDiags.count, 2)
        XCTAssertEqual(oversizedDiags.count, 2)
        XCTAssertTrue(plan.diagnostics.allSatisfy { $0.severity == .skipped })

        let report = SnippetImporter.formatMigrationReport(for: plan)
        XCTAssertTrue(report.contains("macOS Text Replacements"))
        XCTAssertFalse(report.contains(dir.path))
        XCTAssertFalse(report.contains(url.path))
    }

    func testResourceLimitsRejectExcessiveSnippetsAndBytes() throws {
        let dir = try makeTempDir("limits")
        defer { removeTempDir(dir) }

        let entries: [[String: Any]] = (0..<5).map { idx in
            ["shortcut": "t\(idx)", "phrase": "Replacement \(idx)"]
        }
        let url = dir.appendingPathComponent("Many.plist")
        try writePlist(entries, format: .xml, to: url)

        let snippetCap = SnippetImporter.ResourceLimits(
            maxFileCount: 10,
            maxAggregateBytes: 1_000_000,
            maxSnippetCount: 3
        )
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: url, limits: snippetCap)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.snippetCount))
        }

        let byteCap = SnippetImporter.ResourceLimits(
            maxFileCount: 10,
            maxAggregateBytes: 16,
            maxSnippetCount: 100
        )
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: url, limits: byteCap)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.aggregateBytes))
        }
    }

    // MARK: - Live Import and Store Commit Modes

    func testLiveImportReadsActiveKeyboardServicesSQLiteRowsAndFiltersDeleted() throws {
        let dir = try makeTempDir("live-sqlite")
        defer { removeTempDir(dir) }

        let dbURL = MacOSTextReplacementImporter.keyboardServicesDatabaseURL(homeDirectory: dir)
        try writeKeyboardServicesDatabase(
            rows: [
                (shortcut: "omw", phrase: "On my way!", wasDeleted: 0),
                (shortcut: ";sig", phrase: "Best regards,\nAlex", wasDeleted: nil),
                (shortcut: ";deleted", phrase: "Should not import", wasDeleted: 1)
            ],
            to: dbURL
        )

        let detected = MacOSTextReplacementImporter.detectKeyboardServicesDatabaseURL(homeDirectory: dir)
        XCTAssertEqual(detected, dbURL)

        let fallbackDomain: [String: Any] = [
            "NSUserDictionaryReplacementItems": [
                ["replace": "legacy", "with": "From NSGlobalDomain", "on": 1]
            ]
        ]

        let plan = try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: dbURL,
            domainProvider: { fallbackDomain }
        )
        XCTAssertEqual(plan.kind, .macOSTextReplacement)
        XCTAssertEqual(plan.snippetCount, 2)
        XCTAssertEqual(plan.sourcePath, MacOSTextReplacementImporter.liveSourceIdentifier)

        let group = try XCTUnwrap(plan.groups.first)
        XCTAssertEqual(group.name, MacOSTextReplacementImporter.defaultGroupName)
        XCTAssertEqual(group.snippets.first { $0.triggerKeyword == "omw" }?.replacementText, "On my way!")
        XCTAssertEqual(group.snippets.first { $0.triggerKeyword == ";sig" }?.replacementText, "Best regards,\nAlex")
        XCTAssertNil(group.snippets.first { $0.triggerKeyword == ";deleted" })
        XCTAssertNil(group.snippets.first { $0.triggerKeyword == "legacy" })
        XCTAssertTrue(group.snippets.allSatisfy(\.enabled))
    }

    func testLiveImportFallsBackToGlobalDomainWhenKeyboardServicesDatabaseIsUnavailable() throws {
        let dir = try makeTempDir("live-sqlite-fallback")
        defer { removeTempDir(dir) }

        let fallbackDomain: [String: Any] = [
            "NSUserDictionaryReplacementItems": [
                ["replace": "omw", "with": "On my way!", "on": 1]
            ]
        ]

        // 1. Missing database file.
        let missingDBURL = dir.appendingPathComponent("missing/TextReplacements.db")
        let missingPlan = try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: missingDBURL,
            domainProvider: { fallbackDomain }
        )
        XCTAssertEqual(missingPlan.snippetCount, 1)
        XCTAssertEqual(missingPlan.groups.first?.snippets.first?.triggerKeyword, "omw")

        // 2. Database with only soft-deleted rows.
        let deletedHome = dir.appendingPathComponent("deleted-home", isDirectory: true)
        let deletedDBURL = MacOSTextReplacementImporter.keyboardServicesDatabaseURL(homeDirectory: deletedHome)
        try writeKeyboardServicesDatabase(
            rows: [
                (shortcut: ";gone", phrase: "Deleted", wasDeleted: 1)
            ],
            to: deletedDBURL
        )
        XCTAssertNil(MacOSTextReplacementImporter.detectKeyboardServicesDatabaseURL(homeDirectory: deletedHome))
        let deletedFallbackPlan = try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: deletedDBURL,
            domainProvider: { fallbackDomain }
        )
        XCTAssertEqual(deletedFallbackPlan.snippetCount, 1)
        XCTAssertEqual(deletedFallbackPlan.groups.first?.snippets.first?.triggerKeyword, "omw")

        // 3. Corrupt (non-SQLite) database file.
        let corruptHome = dir.appendingPathComponent("corrupt-home", isDirectory: true)
        let corruptDBURL = MacOSTextReplacementImporter.keyboardServicesDatabaseURL(homeDirectory: corruptHome)
        try FileManager.default.createDirectory(
            at: corruptDBURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("not a sqlite database".utf8).write(to: corruptDBURL)
        XCTAssertNil(MacOSTextReplacementImporter.detectKeyboardServicesDatabaseURL(homeDirectory: corruptHome))
        let corruptFallbackPlan = try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: corruptDBURL,
            domainProvider: { fallbackDomain }
        )
        XCTAssertEqual(corruptFallbackPlan.snippetCount, 1)
        XCTAssertEqual(corruptFallbackPlan.groups.first?.snippets.first?.triggerKeyword, "omw")

        // 4. Valid SQLite database with unexpected schema.
        let unexpectedHome = dir.appendingPathComponent("unexpected-home", isDirectory: true)
        let unexpectedDBURL = MacOSTextReplacementImporter.keyboardServicesDatabaseURL(homeDirectory: unexpectedHome)
        try FileManager.default.createDirectory(
            at: unexpectedDBURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var unexpectedDB: OpaquePointer?
        XCTAssertEqual(
            sqlite3_open_v2(unexpectedDBURL.path, &unexpectedDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil),
            SQLITE_OK
        )
        if let unexpectedDB {
            XCTAssertEqual(sqlite3_exec(unexpectedDB, "CREATE TABLE OTHER (ID INTEGER PRIMARY KEY);", nil, nil, nil), SQLITE_OK)
            _ = sqlite3_close(unexpectedDB)
        }
        XCTAssertNil(MacOSTextReplacementImporter.detectKeyboardServicesDatabaseURL(homeDirectory: unexpectedHome))
        let unexpectedFallbackPlan = try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: unexpectedDBURL,
            domainProvider: { fallbackDomain }
        )
        XCTAssertEqual(unexpectedFallbackPlan.snippetCount, 1)
        XCTAssertEqual(unexpectedFallbackPlan.groups.first?.snippets.first?.triggerKeyword, "omw")
    }

    func testLiveImportKeyboardServicesEnforcesDiagnosticsAndResourceLimits() throws {
        let dir = try makeTempDir("live-sqlite-limits")
        defer { removeTempDir(dir) }

        let hugePhrase = String(
            repeating: "x",
            count: SnippetImporter.SnippetImportLimits.maxReplacementCharacters + 10
        )
        let dbURL = dir.appendingPathComponent("TextReplacements.db")
        try writeKeyboardServicesDatabase(
            rows: [
                (shortcut: "ok1", phrase: "First valid", wasDeleted: 0),
                (shortcut: "ok2", phrase: "Second valid", wasDeleted: 0),
                (shortcut: "   ", phrase: "Blank trigger", wasDeleted: 0),
                (shortcut: "nophrase", phrase: nil, wasDeleted: 0),
                (shortcut: "huge", phrase: hugePhrase, wasDeleted: 0)
            ],
            to: dbURL
        )

        let plan = try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: dbURL,
            domainProvider: { nil }
        )
        XCTAssertEqual(plan.snippetCount, 2)
        XCTAssertEqual(plan.skippedOversized, 1)
        XCTAssertTrue(plan.notes.contains(.missingAbbreviationSkipped(1)))
        XCTAssertTrue(plan.notes.contains(.unsupportedMatchSkipped(1)))
        XCTAssertTrue(plan.notes.contains(.oversizedItemSkipped(1)))

        let snippetCap = SnippetImporter.ResourceLimits(
            maxFileCount: 10,
            maxAggregateBytes: 1_000_000,
            maxSnippetCount: 1
        )
        XCTAssertThrowsError(try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: dbURL,
            domainProvider: { nil },
            limits: snippetCap
        )) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.snippetCount))
        }

        let byteCap = SnippetImporter.ResourceLimits(
            maxFileCount: 10,
            maxAggregateBytes: 8,
            maxSnippetCount: 100
        )
        XCTAssertThrowsError(try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: dbURL,
            domainProvider: { nil },
            limits: byteCap
        )) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.aggregateBytes))
        }
    }

    func testLiveImportReadsGlobalDomainAndFallsBackToGlobalPreferencesFile() throws {
        let dir = try makeTempDir("live")
        defer { removeTempDir(dir) }
        let missingDBURL = dir.appendingPathComponent("missing-TextReplacements.db")

        let domain: [String: Any] = [
            "NSUserDictionaryReplacementItems": [
                ["replace": "omw", "with": "On my way!", "on": 1],
                ["replace": "ttyl", "with": "Talk to you later", "on": 0]
            ]
        ]

        let detected = MacOSTextReplacementImporter.detectGlobalPreferencesURL(
            domainProvider: { domain },
            homeDirectory: dir
        )
        XCTAssertEqual(detected, MacOSTextReplacementImporter.globalPreferencesURL(homeDirectory: dir))

        let livePlan = try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: missingDBURL,
            domainProvider: { domain }
        )
        XCTAssertEqual(livePlan.kind, .macOSTextReplacement)
        XCTAssertEqual(livePlan.snippetCount, 2)
        XCTAssertEqual(livePlan.sourcePath, MacOSTextReplacementImporter.liveSourceIdentifier)

        // Fallback to .GlobalPreferences.plist when persistent domain is empty.
        let fallbackURL = MacOSTextReplacementImporter.globalPreferencesURL(homeDirectory: dir)
        try FileManager.default.createDirectory(
            at: fallbackURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try writePlist(domain, format: .binary, to: fallbackURL)

        let fallbackPlan = try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: missingDBURL,
            domainProvider: { nil },
            globalPreferencesURL: fallbackURL
        )
        XCTAssertEqual(fallbackPlan.kind, .macOSTextReplacement)
        XCTAssertEqual(fallbackPlan.snippetCount, 2)
        XCTAssertEqual(fallbackPlan.sourcePath, MacOSTextReplacementImporter.liveSourceIdentifier)
    }

    func testLiveImportValidatesNestedSnippetReferencesAgainstTheExistingLibrary() throws {
        let dir = try makeTempDir("live-nested")
        defer { removeTempDir(dir) }
        let missingDBURL = dir.appendingPathComponent("missing-TextReplacements.db")

        let domain: [String: Any] = [
            "NSUserDictionaryReplacementItems": [
                ["replace": ";hi", "with": "Hello {{snippet:;sig}}", "on": 1]
            ]
        ]

        // The referenced trigger exists only in the user's library, not in the batch.
        let library = [
            SnippetGroup(name: "Mine", snippets: [
                SnippetModel(title: "Sig", triggerKeyword: ";sig", replacementText: "Alex")
            ])
        ]
        let resolved = try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: missingDBURL,
            domainProvider: { domain },
            existingGroups: library
        )
        XCTAssertFalse(
            resolved.diagnostics.contains { $0.reason == .brokenSnippetReference },
            "A reference that resolves in the existing library is not broken."
        )

        let unresolved = try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: missingDBURL,
            domainProvider: { domain },
            existingGroups: []
        )
        let broken = unresolved.diagnostics.filter { $0.reason == .brokenSnippetReference }
        XCTAssertEqual(broken.count, 1, "The live path must run the same nested-reference pass as file imports.")
        XCTAssertEqual(broken.first?.trigger, ";hi")
        XCTAssertEqual(broken.first?.sourceToken, "{{snippet:;sig}}")
    }

    func testNotesAreDerivedFromDiagnostics() throws {
        let dir = try makeTempDir("live-notes")
        defer { removeTempDir(dir) }
        let missingDBURL = dir.appendingPathComponent("missing-TextReplacements.db")

        let domain: [String: Any] = [
            "NSUserDictionaryReplacementItems": [
                ["replace": "", "with": "no trigger"],
                ["replace": ";nophrase"],
                "not a dictionary",
                ["replace": ";ok", "with": "fine"]
            ] as [Any]
        ]
        let plan = try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: missingDBURL,
            domainProvider: { domain }
        )
        XCTAssertEqual(plan.snippetCount, 1)
        XCTAssertEqual(plan.notes, SnippetImporter.warningNotes(from: plan.diagnostics))
        XCTAssertTrue(plan.notes.contains(.missingAbbreviationSkipped(1)))
        XCTAssertTrue(plan.notes.contains(.unsupportedMatchSkipped(2)))
        XCTAssertEqual(
            SnippetImporter.warningNoteItemCount(in: plan.notes),
            SnippetImporter.warningNoteDiagnosticCount(in: plan.diagnostics)
        )
    }

    func testLiveImportWithNoReplacementsReportsTheLiveEmptyState() throws {
        let dir = try makeTempDir("live-empty")
        defer { removeTempDir(dir) }
        let missingDBURL = dir.appendingPathComponent("missing-TextReplacements.db")
        // A global-preferences file that exists but carries no replacements array.
        let prefsURL = dir.appendingPathComponent(".GlobalPreferences.plist")
        try writePlist(["AppleLanguages": ["en"]], format: .binary, to: prefsURL)

        for provider in [{ nil }, { [:] }] as [() -> [String: Any]?] {
            XCTAssertThrowsError(try SnippetImporter.prepareLiveMacOSTextReplacementImport(
                keyboardServicesDatabaseURL: missingDBURL,
                domainProvider: provider,
                globalPreferencesURL: prefsURL
            )) { error in
                XCTAssertEqual(
                    error as? SnippetImporter.ImportError,
                    .noImportableSnippets(MacOSTextReplacementImporter.liveSourceIdentifier)
                )
            }
        }
    }

    func testPreparedPlanCommitsCleanlyInAllThreeImportModes() throws {
        let dir = try makeTempDir("commit-modes")
        defer { removeTempDir(dir) }

        let entries: [[String: Any]] = [
            ["shortcut": "omw", "phrase": "On my way! (updated)"],
            ["shortcut": "ty", "phrase": "Thank you!"]
        ]
        let url = dir.appendingPathComponent("macOS Text Replacements.plist")
        try writePlist(entries, format: .xml, to: url)

        let plan = try SnippetImporter.prepareImport(from: url)
        let baseline = [
            SnippetGroup(name: "macOS Text Replacements", snippets: [
                SnippetModel(title: "Existing", triggerKeyword: "omw", replacementText: "On my way!")
            ])
        ]

        for mode in [SnippetStore.ImportMode.merge, .skipConflicts, .intoNewGroup] {
            let store = SnippetStore(fileURL: dir.appendingPathComponent("store-\(mode).json"))
            XCTAssertEqual(store.saveGroups(baseline), .saved)

            let (result, summary) = store.commitImport(plan, mode: mode)
            XCTAssertEqual(result.kind, .macOSTextReplacement)
            XCTAssertEqual(summary.outcome, .saved)

            switch mode {
            case .merge:
                XCTAssertEqual(summary.snippetsAdded, 1)
                XCTAssertEqual(summary.snippetsUpdated, 1)
            case .skipConflicts:
                XCTAssertEqual(summary.snippetsAdded, 1)
                XCTAssertEqual(summary.snippetsUpdated, 0)
            case .intoNewGroup:
                XCTAssertEqual(summary.snippetsAdded, 2)
                XCTAssertEqual(store.loadGroups().count, 2)
            case .replaceGroup:
                break
            }
        }
    }

    /// The import panel calls `detectedSources()` on the main thread and opens at the first
    /// source's folder. #305 listed the KeyboardServices database there, which meant a SQLite open
    /// on the main thread and a panel opened at a `.db` the panel cannot import.
    func testImportPanelDetectionNeverOpensOrListsTheKeyboardServicesDatabase() throws {
        let dir = try makeTempDir("panel-detection")
        defer { removeTempDir(dir) }
        let dbURL = MacOSTextReplacementImporter.keyboardServicesDatabaseURL(homeDirectory: dir)
        try writeKeyboardServicesDatabase(
            rows: [(shortcut: "omw", phrase: "On my way!", wasDeleted: 0)],
            to: dbURL
        )
        XCTAssertEqual(MacOSTextReplacementImporter.detectKeyboardServicesDatabaseURL(homeDirectory: dir), dbURL)

        let sources = SnippetImporter.detectedSources(homeDirectory: dir)
        XCTAssertFalse(sources.contains { $0.url.lastPathComponent == dbURL.lastPathComponent }, "\(sources)")
        XCTAssertFalse(sources.contains { $0.url.path.contains("/KeyboardServices") }, "\(sources)")
    }

    /// #305 read every KeyboardServices row into memory before the import budget was charged.
    /// The read is now capped by the remaining snippet budget (one extra row proves it is
    /// exceeded) and by the remaining byte budget, so rows that parsing would skip still count.
    func testLiveKeyboardServicesReadIsBoundedByTheImportBudget() throws {
        let dir = try makeTempDir("live-sqlite-bounds")
        defer { removeTempDir(dir) }
        let dbURL = MacOSTextReplacementImporter.keyboardServicesDatabaseURL(homeDirectory: dir)
        let noFallback: () -> [String: Any]? = { nil }
        let missingPrefs = dir.appendingPathComponent("missing.plist")

        // Four rows that parsing would skip (no shortcut) plus one valid row: over a three-row cap.
        try writeKeyboardServicesDatabase(
            rows: (0..<4).map { (shortcut: Optional(""), phrase: Optional("skip \($0)"), wasDeleted: Optional(0)) }
                + [(shortcut: "ok", phrase: "Fine", wasDeleted: 0)],
            to: dbURL
        )
        let threeSnippets = SnippetImporter.ResourceLimits(maxFileCount: 10, maxAggregateBytes: 1_000_000, maxSnippetCount: 3)
        XCTAssertThrowsError(try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: dbURL,
            domainProvider: noFallback,
            globalPreferencesURL: missingPrefs,
            limits: threeSnippets
        )) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.snippetCount))
        }

        // Within the snippet cap the same rows import.
        let fiveSnippets = SnippetImporter.ResourceLimits(maxFileCount: 10, maxAggregateBytes: 1_000_000, maxSnippetCount: 5)
        let plan = try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: dbURL,
            domainProvider: noFallback,
            globalPreferencesURL: missingPrefs,
            limits: fiveSnippets
        )
        XCTAssertEqual(plan.snippetCount, 1)

        // Row text beyond the byte budget is refused while reading.
        try FileManager.default.removeItem(at: dbURL)
        try writeKeyboardServicesDatabase(
            rows: [(shortcut: "big", phrase: String(repeating: "x", count: 4_096), wasDeleted: 0)],
            to: dbURL
        )
        let smallBytes = SnippetImporter.ResourceLimits(maxFileCount: 10, maxAggregateBytes: 256, maxSnippetCount: 100)
        XCTAssertThrowsError(try SnippetImporter.prepareLiveMacOSTextReplacementImport(
            keyboardServicesDatabaseURL: dbURL,
            domainProvider: noFallback,
            globalPreferencesURL: missingPrefs,
            limits: smallBytes
        )) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.aggregateBytes))
        }
    }
}
