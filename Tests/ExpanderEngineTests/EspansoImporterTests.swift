import XCTest
@testable import ExpanderEngine

final class EspansoImporterTests: XCTestCase {

    private var fixtureRoot: URL {
        Bundle.module.resourceURL!
            .appendingPathComponent("Fixtures/espanso", isDirectory: true)
    }

    private var matchDir: URL {
        fixtureRoot.appendingPathComponent("match", isDirectory: true)
    }

    func testImportStaticMultilineWordTriggersAndCursor() throws {
        let result = try EspansoImporter.importFrom(matchDir)

        let base = try XCTUnwrap(result.groups.first { $0.name == "base" })
        let byTrigger = Dictionary(uniqueKeysWithValues: base.snippets.map { ($0.triggerKeyword, $0) })

        let hello = try XCTUnwrap(byTrigger[":hello"])
        XCTAssertEqual(hello.replacementText, "Hello World")
        XCTAssertEqual(hello.label, "Greeting")
        XCTAssertEqual(hello.title, "Greeting")
        XCTAssertFalse(hello.requireWordBoundary)

        let multi = try XCTUnwrap(byTrigger[":multi"])
        XCTAssertEqual(multi.replacementText, "Line one\nLine two\n")

        let word = try XCTUnwrap(byTrigger["ther"])
        XCTAssertEqual(word.replacementText, "there")
        XCTAssertTrue(word.requireWordBoundary)

        let sig = try XCTUnwrap(byTrigger[":sig"])
        XCTAssertNil(byTrigger[":signature"])
        XCTAssertEqual(sig.triggerAliases, [":signature"])
        XCTAssertEqual(sig.allTriggers, [":sig", ":signature"])
        XCTAssertEqual(sig.replacementText, "Best regards")

        let cursor = try XCTUnwrap(byTrigger[":cursor"])
        XCTAssertEqual(cursor.replacementText, "code({{cursor}});")
    }

    func testSkipsVarsAndUntranslatedMustache() throws {
        let result = try EspansoImporter.importFrom(matchDir)
        let base = try XCTUnwrap(result.groups.first { $0.name == "base" })
        let byTrigger = Dictionary(uniqueKeysWithValues: base.snippets.map { ($0.triggerKeyword, $0) })

        let now = try XCTUnwrap(byTrigger[":now"])
        XCTAssertEqual(now.replacementText, "It's {{date:HH:mm}}")
        XCTAssertNil(byTrigger[":barevar"])
        XCTAssertGreaterThanOrEqual(result.skippedVars, 1)
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ":barevar" && $0.severity == .skipped && $0.reason == .unsupportedVariable
        })
    }

    func testUnderscoreFileSkippedUnlessImported() throws {
        let result = try EspansoImporter.importFrom(matchDir)
        let allTriggers = Set(result.groups.flatMap(\.snippets).map(\.triggerKeyword))

        // Reached via with_import.yml → imports: ./_private.yml
        XCTAssertTrue(allTriggers.contains(":secret"))
        XCTAssertTrue(allTriggers.contains(":public"))

        // No standalone group named "_private" from auto-load of underscore file alone
        // (matches live under the imported file's stem group).
        let privateGroup = result.groups.first { $0.name == "_private" }
        XCTAssertNotNil(privateGroup)
        XCTAssertEqual(privateGroup?.snippets.map(\.triggerKeyword), [":secret"])
    }

    func testImportSingleYAMLFile() throws {
        let file = matchDir.appendingPathComponent("base.yml")
        let result = try EspansoImporter.importFrom(file)
        XCTAssertEqual(result.groups.count, 1)
        XCTAssertEqual(result.groups[0].name, "base")
        XCTAssertGreaterThan(result.snippetCount, 0)
        XCTAssertTrue(result.groups[0].snippets.contains {
            $0.triggerKeyword == ":now" && $0.replacementText == "It's {{date:HH:mm}}"
        })
        XCTAssertFalse(result.groups[0].snippets.contains { $0.triggerKeyword == ":barevar" })
    }

    func testImportPackageUsesManifestTitle() throws {
        let pkg = fixtureRoot.appendingPathComponent("packages/sample-pkg", isDirectory: true)
        let result = try EspansoImporter.importFrom(pkg)
        XCTAssertEqual(result.groups.count, 1)
        XCTAssertEqual(result.groups[0].name, "Sample Package")
        XCTAssertEqual(result.groups[0].snippets.map(\.triggerKeyword), [":pkg"])
        XCTAssertEqual(result.snippetCount, 1)
    }

    func testImportCycleGuard() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("espanso-cycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let a = dir.appendingPathComponent("a.yml")
        let b = dir.appendingPathComponent("b.yml")
        try """
        imports:
          - "./b.yml"
        matches:
          - trigger: ":a"
            replace: "A"
        """.write(to: a, atomically: true, encoding: .utf8)
        try """
        imports:
          - "./a.yml"
        matches:
          - trigger: ":b"
            replace: "B"
        """.write(to: b, atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(dir)
        let triggers = Set(result.groups.flatMap(\.snippets).map(\.triggerKeyword))
        XCTAssertEqual(triggers, [":a", ":b"])
    }

    func testRunningAppCheckIsEspanso() {
        XCTAssertTrue(RunningAppCheck.isEspanso(bundleID: "com.federicoterzi.espanso", name: nil))
        XCTAssertTrue(RunningAppCheck.isEspanso(bundleID: nil, name: "Espanso"))
        XCTAssertFalse(RunningAppCheck.isEspanso(bundleID: "com.apple.TextEdit", name: "TextEdit"))
    }

    func testImportDateVarPreservesLocaleAndRoundTrips() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("espanso-date-locale-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("dates.yml")
        try """
        matches:
          - trigger: ":frdate"
            replace: "{{mydate}}"
            vars:
              - name: mydate
                type: date
                params:
                  format: "%A %d %B %Y"
                  locale: "fr-FR"
          - trigger: ":froffset"
            replace: "{{tomorrow}}"
            vars:
              - name: tomorrow
                type: date
                params:
                  format: "%A"
                  offset: 86400
                  locale: "fr_FR"
          - trigger: ":deonly"
            replace: "{{dedate}}"
            vars:
              - name: dedate
                type: date
                params:
                  locale: "de-DE"
          - trigger: ":emptylocale"
            replace: "{{plain}}"
            vars:
              - name: plain
                type: date
                params:
                  format: "%Y-%m-%d"
                  locale: "   "
        """.write(to: file, atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(file)
        let group = try XCTUnwrap(result.groups.first)
        let byTrigger = Dictionary(uniqueKeysWithValues: group.snippets.map { ($0.triggerKeyword, $0) })

        let frDate = try XCTUnwrap(byTrigger[":frdate"])
        XCTAssertEqual(frDate.replacementText, "{{date:EEEE dd MMMM yyyy:locale=fr-FR}}")

        let frOffset = try XCTUnwrap(byTrigger[":froffset"])
        XCTAssertEqual(frOffset.replacementText, "{{date:EEEE:+1d:locale=fr_FR}}")

        let deOnly = try XCTUnwrap(byTrigger[":deonly"])
        XCTAssertEqual(deOnly.replacementText, "{{date:locale=de-DE}}")

        let emptyLocale = try XCTUnwrap(byTrigger[":emptylocale"])
        XCTAssertEqual(emptyLocale.replacementText, "{{date:yyyy-MM-dd}}")

        // Round-trip through DynamicTemplateEngine: 2026-08-02 is Sunday ("dimanche" in fr-FR).
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(identifier: "GMT")
        components.year = 2_026
        components.month = 8
        components.day = 2
        components.hour = 15
        components.minute = 4
        components.second = 5
        let fixedNow = components.date!
        let env = MacroEnvironment(locale: Locale(identifier: "en_US_POSIX"), timeZone: TimeZone(identifier: "GMT")!)

        let expandedFr = DynamicTemplateEngine.shared.resolve(
            frDate.replacementText,
            currentDate: fixedNow,
            environment: env
        )
        XCTAssertEqual(expandedFr.text, "dimanche 02 août 2026")

        let expandedTomorrow = DynamicTemplateEngine.shared.resolve(
            frOffset.replacementText,
            currentDate: fixedNow,
            environment: env
        )
        XCTAssertEqual(expandedTomorrow.text, "lundi")
    }

    func testImportDateVarDropsAnUnresolvableOrHostileLocale() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("espanso-date-hostile-locale-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("dates.yml")
        try """
        matches:
          - trigger: ":unknown"
            replace: "{{d1}}"
            vars:
              - name: d1
                type: date
                params:
                  format: "%Y-%m-%d"
                  locale: "zz-Nowhere"
          - trigger: ":inject"
            replace: "{{d2}}"
            vars:
              - name: d2
                type: date
                params:
                  format: "%Y-%m-%d"
                  locale: "fr}}{{clipboard}}"
          - trigger: ":colon"
            replace: "{{d3}}"
            vars:
              - name: d3
                type: date
                params:
                  format: "%Y-%m-%d"
                  locale: "fr_FR:tz=Asia/Tokyo"
        """.write(to: file, atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(file)
        let group = try XCTUnwrap(result.groups.first)
        let byTrigger = Dictionary(uniqueKeysWithValues: group.snippets.map { ($0.triggerKeyword, $0) })
        for trigger in [":unknown", ":inject", ":colon"] {
            let snippet = try XCTUnwrap(byTrigger[trigger], trigger)
            XCTAssertEqual(snippet.replacementText, "{{date:yyyy-MM-dd}}", trigger)
        }
    }
}
