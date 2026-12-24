import BenchmarkTestSupport
import XCTest
@testable import ExpanderEngine

final class LinearRegexEngineTests: XCTestCase {

    // MARK: - Core PikeVM Matching & Captures

    func testNamedCapturesPythonAndPCREStyles() throws {
        let pyRegex = try LinearRegex(pattern: #":jira-(?P<proj>[A-Z]+)-(?P<num>\d+)"#)
        let pyMatch = pyRegex.matchSuffix(in: Array("see :jira-DEV-4219"))
        XCTAssertEqual(pyMatch?.matchedText, ":jira-DEV-4219")
        XCTAssertEqual(pyMatch?.captures["proj"], "DEV")
        XCTAssertEqual(pyMatch?.captures["num"], "4219")
        XCTAssertEqual(pyMatch?.captures["1"], "DEV")
        XCTAssertEqual(pyMatch?.captures["2"], "4219")
        XCTAssertEqual(pyRegex.captureGroupNames, ["proj", "num"])

        let pcreRegex = try LinearRegex(pattern: #":pr(?<repo>[a-z]+)#(?<id>\d+)"#)
        let pcreMatch = pcreRegex.matchSuffix(in: Array("open :prdevtype#77"))
        XCTAssertEqual(pcreMatch?.matchedText, ":prdevtype#77")
        XCTAssertEqual(pcreMatch?.captures["repo"], "devtype")
        XCTAssertEqual(pcreMatch?.captures["id"], "77")
    }

    func testAlternationNestedGroupsAndQuantifiers() throws {
        let regex = try LinearRegex(pattern: #":(?P<kind>feat|fix|chore)/(?P<id>\d{1,4})"#)
        let match = regex.matchSuffix(in: Array("commit :fix/128"))
        XCTAssertEqual(match?.matchedText, ":fix/128")
        XCTAssertEqual(match?.captures["kind"], "fix")
        XCTAssertEqual(match?.captures["id"], "128")

        let noMatch = regex.matchSuffix(in: Array("commit :docs/128"))
        XCTAssertNil(noMatch)
    }

    func testCaseInsensitiveAndInlineFlags() throws {
        let insensitive = try LinearRegex(pattern: #":tag-(?P<name>[a-z]+)"#, caseInsensitive: true)
        let m1 = insensitive.matchSuffix(in: Array(":TAG-Release"))
        XCTAssertEqual(m1?.matchedText, ":TAG-Release")
        XCTAssertEqual(m1?.captures["name"], "Release")

        let inline = try LinearRegex(pattern: #"(?i):hello-(?P<who>\w+)"#)
        let m2 = inline.matchSuffix(in: Array(":HELLO-World"))
        XCTAssertEqual(m2?.captures["who"], "World")
    }

    func testCharacterClassesWordBoundariesAndUnicode() throws {
        // `\b` between a space and "€" is not a word boundary (neither side is a word character),
        // as in PCRE, Python and Rust's regex crate, so the currency class is anchored by the
        // preceding space instead.
        let boundaryBeforeSymbol = try LinearRegex(pattern: #"\b(?P<currency>[$€£])(?P<amount>\d+(?:\.\d{2})?)"#)
        XCTAssertNil(boundaryBeforeSymbol.matchSuffix(in: Array("price €19.99")))
        let regex = try LinearRegex(pattern: #" (?P<currency>[$€£])(?P<amount>\d+(?:\.\d{2})?)"#)
        let m1Full = regex.matchSuffix(in: Array("price €19.99"))
        XCTAssertEqual(m1Full?.matchedText, " €19.99")
        let m1 = m1Full
        XCTAssertEqual(m1?.captures["currency"], "€")
        XCTAssertEqual(m1?.captures["amount"], "19.99")

        let emojiRegex = try LinearRegex(pattern: #":🔥(?P<n>\d+)"#)
        let m2 = emojiRegex.matchSuffix(in: Array("hot :🔥42"))
        XCTAssertEqual(m2?.matchedText, ":🔥42")
        XCTAssertEqual(m2?.matchedText.utf16.count, 5)
        XCTAssertEqual(m2?.captures["n"], "42")
    }

    // MARK: - Non-Linear Feature Rejection

    func testRejectsLookaroundsAndBackreferences() {
        let unsupportedPatterns = [
            #":foo(?=bar)"#,
            #":foo(?!bar)"#,
            #"(?<=:)foo"#,
            #"(?<!:)foo"#,
            #"(\w+)-\1"#,
            #"(?P<w>\w+)-(?P=w)"#,
            #"(?<w>\w+)-\k<w>"#,
            #"(?>a+)b"#,
            #"a++b"#,
            #"a*+b"#,
            #"a?+b"#
        ]
        for pattern in unsupportedPatterns {
            XCTAssertThrowsError(try LinearRegex(pattern: pattern), "Expected rejection for \(pattern)") { error in
                guard let regexError = error as? LinearRegexError else {
                    XCTFail("Expected LinearRegexError for \(pattern), got \(error)")
                    return
                }
                XCTAssertTrue(regexError.isUnsupportedLinearFeature, "Expected unsupportedLinearFeature for \(pattern)")
            }
        }
    }

    func testRejectsInvalidSyntaxAndBounds() {
        XCTAssertThrowsError(try LinearRegex(pattern: ""))
        XCTAssertThrowsError(try LinearRegex(pattern: "(abc"))
        XCTAssertThrowsError(try LinearRegex(pattern: "[abc"))
        XCTAssertThrowsError(try LinearRegex(pattern: "*abc"))
        XCTAssertThrowsError(try LinearRegex(pattern: String(repeating: "a", count: LinearRegex.maxPatternLength + 1)))
    }

    // MARK: - ReDoS Immunity

    func testPathologicalBacktrackingPatternsFinishInLinearTime() throws {
        let pathologicalPatterns = [
            #"(a+)+b"#,
            #"(a|aa)+b"#,
            #"(a*)*b"#,
            #"([a-zA-Z]+)*$"#
        ]
        let input64 = Array(String(repeating: "a", count: 63) + "!")
        for pattern in pathologicalPatterns {
            let compiled = try LinearRegex(pattern: pattern)
            var match = compiled.matchSuffix(in: input64)
            let elapsedMs = BenchmarkGate.threadCPUMilliseconds { match = compiled.matchSuffix(in: input64) }
            XCTAssertNil(match)
            XCTAssertLessThan(elapsedMs, 25.0, "Pattern \(pattern) exceeded linear-time budget: \(elapsedMs)ms")
        }
    }

    // MARK: - SnippetModel Backward Compatibility & Secret Guardrail

    func testSnippetModelRegexDecodingAndSecretGuardrail() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "title": "Legacy",
          "triggerKeyword": ":leg",
          "replacementText": "hello"
        }
        """
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decoded.isRegexTrigger)

        let secretRegex = SnippetModel(
            title: "Secret",
            triggerKeyword: #":sec(?P<id>\d+)"#,
            replacementText: "",
            isRegexTrigger: true,
            isSecret: true
        )
        XCTAssertFalse(secretRegex.isRegexTrigger, "Secret snippets must never be eligible for regex triggers")
    }

    // MARK: - AbbreviationMatcher Integration

    func testAbbreviationMatcherLiteralPrecedenceDelimiterAndAppScope() {
        let literal = SnippetModel(
            title: "Exact Ticket",
            triggerKeyword: ":t100",
            replacementText: "EXACT-100",
            requireWordBoundary: false
        )
        let regex = SnippetModel(
            title: "Regex Ticket",
            triggerKeyword: #":t(?P<id>\d+)"#,
            replacementText: "TICKET-{{id}}",
            requireWordBoundary: false,
            includeApps: ["com.apple.TextEdit"],
            isRegexTrigger: true
        )
        let wordRegex = SnippetModel(
            title: "Word Delimited Regex",
            triggerKeyword: #"bug(?P<id>\d+)"#,
            replacementText: "https://bugs.example/{{id}}",
            requireWordBoundary: true,
            delimiterModeOverride: .abandonDelimiter,
            isRegexTrigger: true
        )
        let secretRegex = SnippetModel(
            title: "Secret Regex",
            triggerKeyword: #":s(?P<id>\d+)"#,
            replacementText: "nope",
            isRegexTrigger: true,
            isSecret: true
        )

        let matcher = AbbreviationMatcher(snippets: [literal, regex, wordRegex, secretRegex])
        XCTAssertTrue(matcher.hasRegexTriggers)
        XCTAssertEqual(matcher.compiledRegexCount, 2)

        // 1. Literal trigger takes precedence over regex trigger for ":t100".
        let literalResult = matcher.match(characters: Array(":t100"), bundleID: "com.apple.TextEdit")
        XCTAssertEqual(literalResult?.snippet.id, literal.id)
        XCTAssertEqual(literalResult?.captures, [String: String]())

        // 2. Regex trigger matches in allowed app and extracts named + positional captures.
        let regexResult = matcher.match(characters: Array("see :t42"), bundleID: "com.apple.TextEdit")
        XCTAssertEqual(regexResult?.snippet.id, regex.id)
        XCTAssertEqual(regexResult?.matchedText, ":t42")
        XCTAssertEqual(regexResult?.backspaces, 4)
        XCTAssertEqual(regexResult?.captures["id"], "42")
        XCTAssertEqual(regexResult?.captures["1"], "42")

        // 3. App scope blocks regex trigger in non-matching app.
        let blockedAppResult = matcher.match(characters: Array("see :t42"), bundleID: "com.apple.Safari")
        XCTAssertNil(blockedAppResult)

        // 4. Delimiter mode requires trailing delimiter and left word boundary.
        XCTAssertNil(matcher.match(characters: Array("bug99"), bundleID: "com.apple.TextEdit"))
        XCTAssertNil(matcher.match(characters: Array("xbug99 "), bundleID: "com.apple.TextEdit"))
        let delimited = matcher.match(characters: Array("open bug99 "), bundleID: "com.apple.TextEdit")
        XCTAssertEqual(delimited?.snippet.id, wordRegex.id)
        XCTAssertEqual(delimited?.matchedText, "bug99")
        XCTAssertEqual(delimited?.terminator, " ")
        XCTAssertEqual(delimited?.captures["id"], "99")

        // 5. Custom delimiter set respected for regex triggers.
        var whitespaceOnlyRegex = wordRegex
        whitespaceOnlyRegex.foldedExpansionPolicy = ExpansionPolicy(
            delimiterMode: .abandonDelimiter,
            delimiterSet: .whitespaceOnly
        )
        let customDelimiterMatcher = AbbreviationMatcher(snippets: [whitespaceOnlyRegex])
        XCTAssertNil(customDelimiterMatcher.match(characters: Array("bug99."), bundleID: "com.apple.TextEdit"))
        XCTAssertNotNil(customDelimiterMatcher.match(characters: Array("bug99 "), bundleID: "com.apple.TextEdit"))
    }

    // MARK: - MacroRenderer & DynamicTemplateEngine Capture Propagation

    func testMacroRendererExpandsCapturesWithLiteralProvenance() {
        let context = MacroRenderContext(
            clipboardText: "TOP-SECRET-CLIPBOARD",
            captures: [
                "id": "42",
                "name": "devtype",
                "payload": "{{clipboard}}"
            ]
        )
        let expanded = MacroRenderer.expand(
            content: "Issue #{{id}} ({{upper:{{name}}}}) literal={{payload}}",
            context: context
        )
        XCTAssertEqual(expanded.text, "Issue #42 (DEVTYPE) literal={{clipboard}}")
    }

    // MARK: - EspansoImporter Regex Parity

    func testEspansoImporterImportsLinearRegexAndSkipsLookarounds() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-linear-regex-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let yaml = """
        matches:
          - regex: ":jira-(?P<id>\\\\d+)"
            label: "Jira Link"
            replace: "https://jira.example.com/browse/ENG-{{id}}"
          - regex: ":(re|tk)(?P<sha>[a-f0-9]{7})"
            label: "Commit Ref"
            replace: "commit {{sha}}"
          - regex: ":bad(?=lookahead)"
            label: "Unsupported Lookahead"
            replace: "nope"
        """
        let fileURL = dir.appendingPathComponent("base.yml")
        try yaml.write(to: fileURL, atomically: true, encoding: .utf8)

        let imageStore = ImageAttachmentStore(directory: dir.appendingPathComponent("images", isDirectory: true))
        let result = try EspansoImporter.importFrom(fileURL, imageStore: imageStore)
        let importedSnippets = result.groups.flatMap(\.snippets)
        XCTAssertEqual(importedSnippets.count, 2)
        XCTAssertEqual(result.skippedRegex, 1)
        XCTAssertEqual(result.diagnostics.filter { $0.reason == .regexTrigger }.count, 1)

        // A prefix + one named capture is a structured parameterized trigger (#188 translates it
        // first); the linear engine takes only what that translation cannot express.
        let jira = try XCTUnwrap(importedSnippets.first { $0.isParameterizedTrigger })
        XCTAssertTrue(jira.isParameterizedTrigger)
        XCTAssertFalse(jira.isRegexTrigger)
        XCTAssertEqual(jira.triggerKeyword, ":jira-{id:digits}")
        XCTAssertEqual(jira.replacementText, "https://jira.example.com/browse/ENG-{{id}}")

        let imported = try XCTUnwrap(importedSnippets.first { $0.isRegexTrigger })
        XCTAssertFalse(imported.isParameterizedTrigger)
        XCTAssertEqual(imported.triggerKeyword, #":(re|tk)(?P<sha>[a-f0-9]{7})"#)
        XCTAssertEqual(imported.replacementText, "commit {{sha}}")
    }

    /// A delimiter-mode regex hit whose earliest start breaks the left word boundary must not hide
    /// a later start that respects it. Before the fix the matcher took the leftmost hit, saw it
    /// start mid-word, and gave up on the snippet entirely.
    func testDelimiterModeRegexFindsALaterStartThatRespectsTheLeftBoundary() throws {
        let snippet = SnippetModel(
            title: "Issue",
            triggerKeyword: #"(?:re)?#(?P<n>\d+)"#,
            replacementText: "issue {{n}}",
            delimiterModeOverride: .keepDelimiter,
            isRegexTrigger: true
        )
        let matcher = AbbreviationMatcher(snippets: [snippet])

        let hit = try XCTUnwrap(matcher.match(characters: Array("pre#12 "), bundleID: nil))
        XCTAssertEqual(hit.matchedText, "#12")
        XCTAssertEqual(hit.captures["n"], "12")
        XCTAssertEqual(hit.backspaces, 4)

        // The leftmost start is still preferred when it is admissible.
        let whole = try XCTUnwrap(matcher.match(characters: Array("x re#7 "), bundleID: nil))
        XCTAssertEqual(whole.matchedText, "re#7")

        // A start that only exists mid-word is still refused.
        let wordOnly = SnippetModel(
            title: "Word",
            triggerKeyword: #"t\d+"#,
            replacementText: "t",
            delimiterModeOverride: .keepDelimiter,
            isRegexTrigger: true
        )
        XCTAssertNil(AbbreviationMatcher(snippets: [wordOnly]).match(characters: Array("at42 "), bundleID: nil))
        XCTAssertNotNil(AbbreviationMatcher(snippets: [wordOnly]).match(characters: Array(" t42 "), bundleID: nil))
    }

    /// #179 compiled every regex trigger into the snapshot and ran each on every missed keystroke
    /// on the CGEventTap thread, with no bound, and dropped a pattern that failed to compile
    /// without a word. Both are now bounded and named in the silent-no-expand diagnostics.
    func testRegexTriggersAreBoundedPerSnapshotAndTheRestAreReported() {
        let bound = AbbreviationMatcher.maxCompiledRegexTriggers
        var snippets = [SnippetModel(
            title: "Broken",
            triggerKeyword: ":bad(?=x)",
            replacementText: "never",
            isRegexTrigger: true
        )]
        for index in 0..<(bound + 2) {
            snippets.append(SnippetModel(
                title: "Regex \(index)",
                triggerKeyword: ":r\(index)-(?P<n>[0-9]+)",
                replacementText: "{{n}}",
                delimiterModeOverride: .keepDelimiter,
                isRegexTrigger: true
            ))
        }
        let matcher = AbbreviationMatcher(snippets: snippets)
        XCTAssertEqual(matcher.compiledRegexCount, bound)
        XCTAssertEqual(matcher.uncompilableRegexTriggers, [":bad(?=x)"])
        XCTAssertEqual(matcher.regexTriggersOverBudget, [":r\(bound)-(?P<n>[0-9]+)", ":r\(bound + 1)-(?P<n>[0-9]+)"])
        // Library order decides which ones compile: the first stays live, the overflow never fires.
        XCTAssertNotNil(matcher.match(characters: Array(" :r0-5 "), bundleID: nil))
        XCTAssertNil(matcher.match(characters: Array(" :r\(bound)-5 "), bundleID: nil))

        let engine = EventTapEngine()
        engine.snippets = snippets
        let lines = engine.silentNoExpandDiagnostics(library: snippets)
        XCTAssertTrue(lines.contains { $0.contains("2 regex trigger(s) exceed the \(bound)-per-library regex budget") })
        XCTAssertEqual(lines.filter { $0.contains("reason=regex-trigger-budget") }.count, 2)
        XCTAssertEqual(lines.filter { $0.contains("reason=regex-does-not-compile") }.count, 1)
        XCTAssertFalse(lines.contains { $0.contains(":bad") }, "diagnostics carry hashes, never trigger text")
    }
}
