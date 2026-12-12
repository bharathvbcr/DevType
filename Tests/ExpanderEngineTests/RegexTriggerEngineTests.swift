import Foundation
import XCTest
@testable import ExpanderEngine

final class RegexTriggerEngineTests: XCTestCase {

    private func validationError(_ pattern: String) -> RegexTriggerValidationError? {
        switch RegexTriggerValidator.validate(pattern) {
        case .success:
            return nil
        case .failure(let error):
            return error
        }
    }

    // MARK: - SnippetModel Backward Compatibility & Secret Guardrail

    func testSnippetModelDefaultsIsRegexTriggerFalseWhenOmittedInJSON() throws {
        let legacyJSON = """
        {
            "id": "11111111-1111-1111-1111-111111111111",
            "title": "Legacy",
            "triggerKeyword": ":eml",
            "replacementText": "user@example.com",
            "isCaseSensitive": false,
            "requireWordBoundary": false,
            "isPlainText": true,
            "enabled": true,
            "createdAt": 0,
            "updatedAt": 0
        }
        """
        let data = try XCTUnwrap(legacyJSON.data(using: .utf8))
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: data)
        XCTAssertFalse(decoded.isRegexTrigger)
    }

    func testSnippetModelRoundTripsIsRegexTriggerAndBlocksSecretRegex() throws {
        let regexSnippet = SnippetModel(
            title: "Jira",
            triggerKeyword: ":jira-(?<num>\\d+)",
            isRegexTrigger: true,
            replacementText: "https://jira.example.com/browse/ENG-{{num}}"
        )
        let encoded = try JSONEncoder().encode(regexSnippet)
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: encoded)
        XCTAssertTrue(decoded.isRegexTrigger)
        XCTAssertEqual(decoded.triggerKeyword, ":jira-(?<num>\\d+)")

        let secretAttempt = SnippetModel(
            title: "Secret",
            triggerKeyword: ":sec-(?<id>\\d+)",
            isRegexTrigger: true,
            replacementText: "",
            isSecret: true
        )
        XCTAssertFalse(secretAttempt.isRegexTrigger)

        // Also enforce invariant when decoding tampered JSON with both isSecret and isRegexTrigger true.
        let tamperedJSON = """
        {
            "id": "22222222-2222-2222-2222-222222222222",
            "title": "Tampered",
            "triggerKeyword": ":sec-(?<id>\\d+)",
            "replacementText": "",
            "isCaseSensitive": false,
            "requireWordBoundary": false,
            "isRegexTrigger": true,
            "isPlainText": true,
            "isSecret": true,
            "enabled": true,
            "createdAt": 0,
            "updatedAt": 0
        }
        """
        let tampered = try JSONDecoder().decode(SnippetModel.self, from: Data(tamperedJSON.utf8))
        XCTAssertTrue(tampered.isSecret)
        XCTAssertFalse(tampered.isRegexTrigger)
    }

    // MARK: - Static ReDoS Guardrails & Pattern Normalization

    func testValidatorAcceptsSafePatternsAndNormalizesPythonNamedGroups() {
        XCTAssertNil(validationError(":jira-(?<num>\\d+)"))
        XCTAssertNil(validationError("(?<env>dev|prod)-(?<id>[a-z0-9]{1,8})"))
        XCTAssertNil(validationError("gh#(\\d{1,6})"))

        let normalized = RegexTriggerValidator.normalizePattern(":gh/(?P<owner>[a-z]+)/(?P<repo>[a-z]+)")
        XCTAssertEqual(normalized, ":gh/(?<owner>[a-z]+)/(?<repo>[a-z]+)")
        XCTAssertEqual(
            RegexTriggerValidator.captureGroupNames(in: normalized),
            Set(["owner", "repo"])
        )
    }

    func testValidatorRejectsReDoSAndUnsafeConstructs() {
        XCTAssertEqual(validationError(""), .emptyPattern)
        XCTAssertEqual(
            validationError(String(repeating: "a", count: RegexTriggerValidator.maxPatternLength + 1)),
            .patternTooLong(limit: RegexTriggerValidator.maxPatternLength)
        )

        // Nested quantifiers
        XCTAssertEqual(validationError("(a+)+"), .nestedQuantifier)
        XCTAssertEqual(validationError("(a*)*"), .nestedQuantifier)
        XCTAssertEqual(validationError("([a-z]+){2,5}"), .nestedQuantifier)
        XCTAssertEqual(validationError("(?:\\d+)+"), .nestedQuantifier)

        // Backreferences
        XCTAssertEqual(validationError("(a)\\1"), .backreferenceNotAllowed)
        XCTAssertEqual(validationError("(?<w>\\w+)-\\k<w>"), .backreferenceNotAllowed)

        // Lookarounds
        XCTAssertEqual(validationError("foo(?=bar)"), .lookaroundNotAllowed)
        XCTAssertEqual(validationError("foo(?!bar)"), .lookaroundNotAllowed)
        XCTAssertEqual(validationError("(?<=foo)bar"), .lookaroundNotAllowed)
        XCTAssertEqual(validationError("(?<!foo)bar"), .lookaroundNotAllowed)

        // Excessive nesting depth
        let deep = String(repeating: "(", count: RegexTriggerValidator.maxGroupNestingDepth + 1)
            + "a"
            + String(repeating: ")", count: RegexTriggerValidator.maxGroupNestingDepth + 1)
        XCTAssertEqual(
            validationError(deep),
            .nestingTooDeep(limit: RegexTriggerValidator.maxGroupNestingDepth)
        )

        // Excessive quantifier bound
        XCTAssertEqual(
            validationError("a{1,100}"),
            .quantifierBoundTooLarge(limit: RegexTriggerValidator.maxQuantifierBound)
        )

        // Invalid syntax
        XCTAssertEqual(validationError("(?<unclosed"), .invalidSyntax)
    }

    // MARK: - AbbreviationMatcher Precompilation, Priority & Captures

    func testLiteralOnlyMatcherHasZeroRegexOverheadFlag() {
        let literal = SnippetModel(
            title: "Email",
            triggerKeyword: ":eml",
            replacementText: "dev@example.com",
            requireWordBoundary: false
        )
        let matcher = AbbreviationMatcher(snippets: [literal])
        XCTAssertFalse(matcher.hasRegexTriggers)
        XCTAssertEqual(matcher.match(characters: Array("hi :eml"))?.snippet.id, literal.id)
    }

    func testRegexMatcherExtractsNamedAndIndexedCapturesWithDelimiterModes() {
        let immediateRegex = SnippetModel(
            title: "Issue",
            triggerKeyword: ":iss-(?<id>\\d{1,5})",
            isRegexTrigger: true,
            replacementText: "https://issues.example.com/{{id}}",
            requireWordBoundary: false,
            delimiterModeOverride: .immediate
        )
        let wordRegex = SnippetModel(
            title: "PR",
            triggerKeyword: "pr(?<num>\\d+)",
            isRegexTrigger: true,
            replacementText: "Pull Request #{{num}} ({{1}})",
            requireWordBoundary: true,
            delimiterModeOverride: .keepDelimiter
        )
        let matcher = AbbreviationMatcher(snippets: [immediateRegex, wordRegex])
        XCTAssertTrue(matcher.hasRegexTriggers)

        // Immediate regex fires without trailing delimiter.
        let m1 = matcher.match(characters: Array("check :iss-42"))
        XCTAssertEqual(m1?.snippet.id, immediateRegex.id)
        XCTAssertEqual(m1?.matchedText, ":iss-42")
        XCTAssertEqual(m1?.triggerLength, 7)
        XCTAssertEqual(m1?.terminator, "")
        XCTAssertEqual(m1?.regexCaptures["id"], "42")
        XCTAssertEqual(m1?.regexCaptures["1"], "42")
        XCTAssertEqual(m1?.regexCaptures["0"], ":iss-42")

        // Required-delimiter regex does not fire mid-word or without trailing delimiter.
        XCTAssertNil(matcher.match(characters: Array("pr123")))
        XCTAssertNil(matcher.match(characters: Array("xpr123 ")))

        // Required-delimiter regex fires after delimiter and preserves terminating delimiter.
        let m2 = matcher.match(characters: Array("see pr123 "))
        XCTAssertEqual(m2?.snippet.id, wordRegex.id)
        XCTAssertEqual(m2?.matchedText, "pr123")
        XCTAssertEqual(m2?.terminator, " ")
        XCTAssertEqual(m2?.regexCaptures["num"], "123")
        XCTAssertEqual(m2?.regexCaptures["1"], "123")
    }

    func testLiteralMatchTakesPriorityOverRegexMatch() {
        let literal = SnippetModel(
            title: "Exact",
            triggerKeyword: ":id-100",
            replacementText: "Special Hundred",
            requireWordBoundary: false,
            delimiterModeOverride: .immediate
        )
        let regex = SnippetModel(
            title: "Generic",
            triggerKeyword: ":id-(?<n>\\d+)",
            isRegexTrigger: true,
            replacementText: "Generic {{n}}",
            requireWordBoundary: false,
            delimiterModeOverride: .immediate
        )
        let matcher = AbbreviationMatcher(snippets: [regex, literal])
        let match = matcher.match(characters: Array(":id-100"))
        XCTAssertEqual(match?.snippet.id, literal.id)
    }

    func testRegexMatcherRespectsAppScopeAndCaseSensitivity() {
        let scoped = SnippetModel(
            title: "Scoped",
            triggerKeyword: ":ENV-(?<name>[A-Z]+)",
            isRegexTrigger: true,
            replacementText: "env={{name}}",
            isCaseSensitive: true,
            requireWordBoundary: false,
            delimiterModeOverride: .immediate,
            includeApps: ["com.apple.Terminal"]
        )
        let matcher = AbbreviationMatcher(snippets: [scoped])
        XCTAssertNil(matcher.match(characters: Array(":env-prod"), bundleID: "com.apple.Terminal"))
        XCTAssertNil(matcher.match(characters: Array(":ENV-PROD"), bundleID: "com.apple.Notes"))
        let hit = matcher.match(characters: Array(":ENV-PROD"), bundleID: "com.apple.Terminal")
        XCTAssertEqual(hit?.regexCaptures["name"], "PROD")
    }

    // MARK: - EventTapEngine EraseCount & MacroRenderer Capture Substitution

    func testEventTapEngineComputesDynamicEraseCountForRegexMatch() {
        let engine = EventTapEngine()
        let regex = SnippetModel(
            title: "Ticket",
            triggerKeyword: ":tk-(?<id>\\d+)",
            isRegexTrigger: true,
            replacementText: "Ticket #{{id}}",
            requireWordBoundary: false,
            delimiterModeOverride: .immediate
        )
        engine.snippets = [regex]

        let shortMatch = engine.findMatch(in: "open :tk-7")
        XCTAssertEqual(shortMatch?.fieldText, ":tk-7")
        XCTAssertEqual(shortMatch?.eraseCount, 5)
        XCTAssertEqual(shortMatch?.regexCaptures["id"], "7")

        let longMatch = engine.findMatch(in: "open :tk-987654")
        XCTAssertEqual(longMatch?.fieldText, ":tk-987654")
        XCTAssertEqual(longMatch?.eraseCount, 10)
        XCTAssertEqual(longMatch?.regexCaptures["id"], "987654")
    }

    func testMacroRendererSubstitutesRegexCapturesAndMarksLiteralRanges() {
        let template = "Link: https://example.com/{{org}}/{{repo}} (#{{1}})"
        let context = MacroRenderContext(
            clipboardText: "",
            regexCaptures: [
                "org": "dev_team",
                "repo": "*bold*",
                "1": "dev_team"
            ]
        )
        let result = MacroRenderer.expand(content: template, context: context)
        XCTAssertEqual(result.text, "Link: https://example.com/dev_team/*bold* (#dev_team)")
        // Captured values must be recorded as literal ranges so Markdown does not interpret them
        // and nested {{...}} syntax in captured text is never re-parsed.
        XCTAssertEqual(result.literalRanges.count, 3)
        XCTAssertEqual((result.text as NSString).substring(with: result.literalRanges[1]), "*bold*")

        let nestedMacroResult = MacroRenderer.expand(
            content: "Val: {{val}}",
            context: MacroRenderContext(clipboardText: "", regexCaptures: ["val": "{{clipboard}}"])
        )
        XCTAssertEqual(nestedMacroResult.text, "Val: {{clipboard}}")
        XCTAssertEqual(nestedMacroResult.literalRanges.count, 1)
    }

    // MARK: - EspansoImporter Regex Import & Safety Filtering

    func testEspansoImporterImportsSafeRegexNormalizesGroupsAndSkipsUnsafe() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("espanso-regex-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let yaml = """
        matches:
          - regex: ":gh/(?P<owner>[a-zA-Z0-9_-]+)/(?P<repo>[a-zA-Z0-9._-]+)"
            replace: "https://github.com/{{owner}}/{{repo}}"
          - regex: "(a+)+$"
            replace: "unsafe"
          - regex: ":sh-(?P<arg>\\w+)"
            replace: "{{out}}"
            vars:
              - name: out
                type: shell
                params:
                  cmd: "echo hi"
        """
        let file = tempDir.appendingPathComponent("regex.yml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(file)
        let snippets = result.groups.flatMap(\.snippets)

        XCTAssertEqual(snippets.count, 1)
        let imported = try XCTUnwrap(snippets.first)
        XCTAssertTrue(imported.isRegexTrigger)
        XCTAssertEqual(imported.triggerKeyword, ":gh/(?<owner>[a-zA-Z0-9_-]+)/(?<repo>[a-zA-Z0-9._-]+)")
        XCTAssertEqual(imported.replacementText, "https://github.com/{{owner}}/{{repo}}")

        // Unsafe nested-quantifier regex was skipped with .regexTrigger diagnostic.
        XCTAssertEqual(result.skippedRegex, 1)
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == "(a+)+$" && $0.severity == .skipped && $0.reason == .regexTrigger
        })

        // Shell variable regex remains skipped with .unsupportedVariable diagnostic.
        XCTAssertEqual(result.skippedVars, 1)
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ":sh-(?P<arg>\\w+)" && $0.severity == .skipped && $0.reason == .unsupportedVariable
        })
    }
}
