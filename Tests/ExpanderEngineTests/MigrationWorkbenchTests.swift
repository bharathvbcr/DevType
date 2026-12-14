import XCTest
@testable import ExpanderEngine

final class MigrationWorkbenchTests: XCTestCase {

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-migration-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - Requirement 1: Espanso form: and local vars:

    func testEspansoFormAndFormFieldsTranslateToNativeFillInTokens() throws {
        let dir = try makeTempDir("espanso-form")
        let yaml = """
        matches:
          - trigger: ":greet"
            label: "Client Greeting Form"
            form: |
              Hello [[name]],
              Notes: [[notes]]
              Team: [[team]]
            form_fields:
              name:
                default: "World"
              notes:
                multiline: true
                default: "50% off"
              team:
                type: choice
                values:
                  - Engineering
                  - Design
                default: Engineering
        """
        try yaml.write(to: dir.appendingPathComponent("work.yml"), atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(dir)
        let snippet = try XCTUnwrap(result.groups.flatMap(\.snippets).first { $0.triggerKeyword == ":greet" })
        XCTAssertEqual(snippet.title, "Client Greeting Form")
        XCTAssertTrue(snippet.replacementText.contains("%filltext:name=name:default=World%"))
        XCTAssertTrue(snippet.replacementText.contains("%fillarea:name=notes:default=50%% off%"))
        XCTAssertTrue(snippet.replacementText.contains("%fillpopup:name=team:Engineering:Design:default=Engineering%"))

        // Verify MacroParser parses the translated tokens natively.
        let tokens = MacroParser.parse(snippet.replacementText)
        XCTAssertTrue(tokens.contains(.fillText(name: "name", defaultValue: "World")))
        XCTAssertTrue(tokens.contains(.fillArea(name: "notes", defaultValue: "50% off")))
        XCTAssertTrue(tokens.contains(.fillPopup(name: "team", options: ["Engineering", "Design"], defaultValue: "Engineering")))

        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ":greet"
                && $0.groupName == "\(dir.lastPathComponent)/work"
                && $0.severity == .translated
                && $0.reason == .formTranslated
        })
    }

    func testEspansoLocalBuiltInVarsTranslateToDevTypeMacros() throws {
        let dir = try makeTempDir("espanso-local-vars")
        let yaml = """
        matches:
          - trigger: ":iso"
            replace: "Date: {{d}} Tomorrow: {{tom}}"
            vars:
              - name: d
                type: date
                params:
                  format: "%Y-%m-%d"
              - name: tom
                type: date
                params:
                  format: "%Y-%m-%d"
                  offset: 86400
          - trigger: ":clip"
            replace: "Paste: {{c}}"
            vars:
              - name: c
                type: clipboard
          - trigger: ":rand"
            replace: "Pick: {{r}}"
            vars:
              - name: r
                type: random
                params:
                  choices:
                    - "alpha"
                    - "beta"
          - trigger: ":choose"
            replace: "Env: {{env}}"
            vars:
              - name: env
                type: choice
                params:
                  values:
                    - label: "Production"
                      id: "prod"
                    - "staging"
          - trigger: ":echo"
            replace: "Say: {{msg}}"
            vars:
              - name: msg
                type: echo
                params:
                  echo: "Hello from echo"
        """
        try yaml.write(to: dir.appendingPathComponent("base.yml"), atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(dir)
        let byTrigger = Dictionary(uniqueKeysWithValues: result.groups.flatMap(\.snippets).map { ($0.triggerKeyword, $0) })

        XCTAssertEqual(byTrigger[":iso"]?.replacementText, "Date: {{date:yyyy-MM-dd}} Tomorrow: {{date:yyyy-MM-dd:+1d}}")
        XCTAssertEqual(byTrigger[":clip"]?.replacementText, "Paste: {{clipboard}}")
        XCTAssertEqual(byTrigger[":rand"]?.replacementText, "Pick: {{random:alpha|beta}}")
        XCTAssertEqual(byTrigger[":choose"]?.replacementText, "Env: %fillpopup:name=env:prod:staging%")
        XCTAssertEqual(byTrigger[":echo"]?.replacementText, "Say: Hello from echo")

        // Verify DynamicTemplateEngine resolves the translated clipboard and random macros.
        let engine = DynamicTemplateEngine()
        XCTAssertEqual(
            engine.resolve(byTrigger[":clip"]!.replacementText, clipboardText: "copied").text,
            "Paste: copied"
        )
        let randRendered = engine.resolve(byTrigger[":rand"]!.replacementText).text
        XCTAssertTrue(randRendered == "Pick: alpha" || randRendered == "Pick: beta")
    }

    // MARK: - Requirement 2: Cross-file global_vars:, type: match, and cycle detection

    func testEspansoCrossFileGlobalVarsAndMatchReferences() throws {
        let dir = try makeTempDir("espanso-global-vars")
        let matchDir = dir.appendingPathComponent("match", isDirectory: true)
        try FileManager.default.createDirectory(at: matchDir, withIntermediateDirectories: true)

        try """
        global_vars:
          - name: company
            type: echo
            params:
              echo: "DevType Labs"
          - name: today
            type: date
            params:
              format: "%Y-%m-%d"
          - name: sig_ref
            type: match
            params:
              trigger: ":sig"
        matches:
          - trigger: ":sig"
            replace: "Best, {{company}}"
        """.write(to: matchDir.appendingPathComponent("globals.yml"), atomically: true, encoding: .utf8)

        try """
        matches:
          - trigger: ":letter"
            replace: "Date: {{today}}\\n{{sig_ref}}"
        """.write(to: matchDir.appendingPathComponent("letters.yml"), atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(dir)
        let byTrigger = Dictionary(uniqueKeysWithValues: result.groups.flatMap(\.snippets).map { ($0.triggerKeyword, $0) })

        XCTAssertEqual(byTrigger[":sig"]?.replacementText, "Best, DevType Labs")
        XCTAssertEqual(byTrigger[":letter"]?.replacementText, "Date: {{date:yyyy-MM-dd}}\n%snippet::sig%")

        // Verify MacroParser.resolveNested expands the nested %snippet: reference.
        let expanded = MacroParser.resolveNested(byTrigger[":letter"]!.replacementText) { abbr in
            byTrigger[abbr]?.replacementText
        }
        XCTAssertEqual(expanded, "Date: {{date:yyyy-MM-dd}}\nBest, DevType Labs")
    }

    func testEspansoCircularVarAndMatchReferencesFailSafely() throws {
        let dir = try makeTempDir("espanso-cycles")
        let yaml = """
        global_vars:
          - name: loopA
            type: echo
            params:
              echo: "{{loopB}}"
          - name: loopB
            type: echo
            params:
              echo: "{{loopA}}"
        matches:
          - trigger: ":ok"
            replace: "Safe"
          - trigger: ":varcycle"
            replace: "{{loopA}}"
          - trigger: ":selfmatch"
            replace: "{{self}}"
            vars:
              - name: self
                type: match
                params:
                  trigger: ":selfmatch"
          - trigger: ":ping"
            replace: "{{to_pong}}"
            vars:
              - name: to_pong
                type: match
                params:
                  trigger: ":pong"
          - trigger: ":pong"
            replace: "{{to_ping}}"
            vars:
              - name: to_ping
                type: match
                params:
                  trigger: ":ping"
        """
        try yaml.write(to: dir.appendingPathComponent("base.yml"), atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(dir)
        let importedTriggers = Set(result.groups.flatMap(\.snippets).map(\.triggerKeyword))
        XCTAssertEqual(importedTriggers, [":ok"])

        for circularTrigger in [":varcycle", ":selfmatch", ":ping", ":pong"] {
            XCTAssertTrue(
                result.diagnostics.contains {
                    $0.trigger == circularTrigger
                        && $0.severity == .skipped
                        && $0.reason == .circularVariableReference
                },
                "Expected circularVariableReference diagnostic for \(circularTrigger)"
            )
        }
    }

    func testEspansoShellAndScriptVarsNeverExecuteAndEmitSpecificDiagnostics() throws {
        let dir = try makeTempDir("espanso-shell")
        let markerFile = dir.appendingPathComponent("pwned.txt")
        let yaml = """
        matches:
          - trigger: ":safe"
            replace: "Hello"
          - trigger: ":deploy"
            label: "Deploy Script"
            replace: "{{out}}"
            vars:
              - name: out
                type: shell
                params:
                  cmd: "touch '\(markerFile.path)'"
          - trigger: ":py"
            label: "Python Script"
            replace: "{{pyout}}"
            vars:
              - name: pyout
                type: script
                params:
                  args:
                    - python3
                    - -c
                    - "open('\(markerFile.path)', 'w').write('x')"
        """
        try yaml.write(to: dir.appendingPathComponent("devops.yml"), atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerFile.path), "Shell/script vars must never execute")
        let triggers = Set(result.groups.flatMap(\.snippets).map(\.triggerKeyword))
        XCTAssertEqual(triggers, [":safe", ":deploy", ":py"])
        let byTrigger = Dictionary(uniqueKeysWithValues: result.groups.flatMap(\.snippets).map { ($0.triggerKeyword, $0) })
        XCTAssertTrue(ScriptMacroExtractor.containsExecutableMacros(byTrigger[":deploy"]?.replacementText ?? ""))
        XCTAssertTrue(ScriptMacroExtractor.containsExecutableMacros(byTrigger[":py"]?.replacementText ?? ""))
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ":deploy" && $0.title == "Deploy Script" && $0.groupName == "\(dir.lastPathComponent)/devops"
                && $0.severity == .needsReview && $0.reason == .executableRequiresApproval
        })
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ":py" && $0.title == "Python Script" && $0.groupName == "\(dir.lastPathComponent)/devops"
                && $0.severity == .needsReview && $0.reason == .executableRequiresApproval
        })
    }

    // MARK: - Requirement 3: TextExpander adaptToCase -> propagateCase & diagnostics

    func testTextExpanderAdaptToCaseAndDiagnostics() throws {
        let dir = try makeTempDir("te-adapt-case")
        let plist: [String: Any] = [
            "uuidString": UUID().uuidString,
            "name": "Mixed TE Group",
            "snippetPlists": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": "alh",
                    "plainText": "although",
                    "label": "Adapt Case",
                    "snippetType": 0,
                    "abbreviationMode": 1,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";exact",
                    "plainText": "Exact",
                    "label": "Case Sensitive",
                    "snippetType": 0,
                    "abbreviationMode": 0,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";rich",
                    "plainText": "Rich fallback",
                    "label": "Rich Snippet",
                    "snippetType": 1,
                    "abbreviationMode": 2,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";as",
                    "plainText": "tell application \"Finder\" to beep",
                    "label": "AppleScript",
                    "snippetType": 3,
                    "abbreviationMode": 0,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ]
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: dir.appendingPathComponent("group_1.xml"))

        let result = try TEImporter.importFolder(dir)
        let byTrigger = Dictionary(uniqueKeysWithValues: result.groups.flatMap(\.snippets).map { ($0.triggerKeyword, $0) })

        let adapt = try XCTUnwrap(byTrigger["alh"])
        XCTAssertTrue(adapt.propagateCase)
        XCTAssertFalse(adapt.isCaseSensitive)

        let exact = try XCTUnwrap(byTrigger[";exact"])
        XCTAssertFalse(exact.propagateCase)
        XCTAssertTrue(exact.isCaseSensitive)

        let rich = try XCTUnwrap(byTrigger[";rich"])
        XCTAssertFalse(rich.propagateCase)
        XCTAssertFalse(rich.isCaseSensitive)

        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ";rich" && $0.groupName == "Mixed TE Group"
                && $0.severity == .downgraded && $0.reason == .richTextDowngraded
        })
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ";as" && $0.groupName == "Mixed TE Group"
                && $0.severity == .needsReview && $0.reason == .executableRequiresApproval
        })
        let appleScript = try XCTUnwrap(byTrigger[";as"])
        XCTAssertTrue(ScriptMacroExtractor.containsExecutableMacros(appleScript.replacementText))
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == "alh" && $0.groupName == "Mixed TE Group"
                && $0.severity == .translated && $0.reason == .caseAdaptationPreserved
        })
    }

    // MARK: - Requirement 4 & 6: Preview diagnostics, report sanitization, and cancel safety

    func testMigrationReportSanitizesPathsAndPreviewCancelLeavesStoresUnchanged() throws {
        let dir = try makeTempDir("private-user-secret-path")
        let yaml = """
        imports:
          - "../../etc/passwd.yml"
        matches:
          - trigger: ":ok"
            replace: "Good"
          - trigger: ":sh"
            label: "Shell Cmd"
            replace: "{{s}}"
            vars:
              - name: s
                type: shell
                params:
                  cmd: "echo hi"
          - regex: ":re(?=foo)"
            label: "Lookahead Regex"
            replace: "Ticket"
        """
        try yaml.write(to: dir.appendingPathComponent("team.yml"), atomically: true, encoding: .utf8)

        let storeDir = try makeTempDir("store-cancel")
        let store = SnippetStore(fileURL: storeDir.appendingPathComponent("snippets.json"))
        let imageStore = ImageAttachmentStore(directory: storeDir.appendingPathComponent("images", isDirectory: true))
        let initialGroups = store.loadGroups()

        let plan = try SnippetImporter.prepareImport(from: dir, imageStore: imageStore)
        let preview = store.previewImport(plan)

        XCTAssertEqual(preview.items.count, 2)
        XCTAssertEqual(preview.skippedDiagnosticCount, 2)
        XCTAssertEqual(preview.needsReviewDiagnosticCount, 1)
        XCTAssertTrue(preview.diagnostics.contains {
            $0.trigger == ":sh" && $0.severity == .needsReview && $0.reason == .executableRequiresApproval
        })
        XCTAssertTrue(preview.diagnostics.contains { $0.reason == .regexTrigger })
        XCTAssertTrue(preview.diagnostics.contains { $0.reason == .unsafeImportPath })

        let report = SnippetImporter.formatMigrationReport(for: preview.plan, loc: LocalizationManager())
        XCTAssertTrue(report.contains(":sh"))
        XCTAssertTrue(report.contains("Shell Cmd"))
        // A loose file's group is "<parent>/<file>" (EspansoImporter.makeGroupName), so the
        // parent directory's own name is part of the group name the report is allowed to show.
        let groupName = "\(dir.lastPathComponent)/team"
        XCTAssertTrue(report.contains(groupName))
        XCTAssertFalse(report.contains(dir.path), "Report must never leak private filesystem paths")
        XCTAssertFalse(
            report.replacingOccurrences(of: groupName, with: "").contains("private-user-secret-path"),
            "The directory name may appear only inside the group name"
        )
        XCTAssertFalse(report.contains("/etc/passwd"))

        // Without calling commitImport (equivalent to Cancel or Export Report), stores stay unchanged.
        XCTAssertEqual(store.loadGroups(), initialGroups)
        let imageFiles = (try? FileManager.default.contentsOfDirectory(atPath: imageStore.imagesDirectory.path)) ?? []
        XCTAssertTrue(imageFiles.isEmpty)
    }

    func testFormatMigrationReportAppendsLocalizedNotesWhenDiagnosticsAreEmpty() {
        let savedLanguage = UserDefaults.standard.string(forKey: LocalizationManager.deviceKey)
        defer {
            if let savedLanguage {
                UserDefaults.standard.set(savedLanguage, forKey: LocalizationManager.deviceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LocalizationManager.deviceKey)
            }
        }

        let loc = LocalizationManager()
        loc.language = .en
        let result = SnippetImporter.ImportResult(
            kind: .espanso,
            groups: [SnippetGroup(name: "Work", snippets: [
                SnippetModel(title: "Hello", triggerKeyword: ":hi", replacementText: "Hello")
            ])],
            snippetCount: 1,
            imageCount: 1,
            sourcePath: "/Users/private/secret-folder/espanso",
            notes: [.imageMatchImported(1), .appScopePreserved(2)],
            diagnostics: [],
            skippedOversized: 0
        )

        let report = SnippetImporter.formatMigrationReport(for: result, loc: loc)
        XCTAssertTrue(report.contains(SnippetImporter.ImportNote.imageMatchImported(1).localizedDescription(using: loc)))
        XCTAssertTrue(report.contains(SnippetImporter.ImportNote.appScopePreserved(2).localizedDescription(using: loc)))
        XCTAssertFalse(report.contains(loc.s("import.report.empty")))
        XCTAssertFalse(report.contains("/Users/private"))
        XCTAssertFalse(report.contains("secret-folder"))
    }
}
