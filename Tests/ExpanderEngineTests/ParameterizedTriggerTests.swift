import XCTest
@testable import ExpanderEngine

final class ParameterizedTriggerTests: XCTestCase {

    // MARK: - Grammar & Parser

    func testParserAcceptsValidOneAndTwoSlotTemplates() throws {
        let single = try ParameterizedTriggerParser.parse(":pr{num:digits}").get()
        XCTAssertEqual(single.prefix, ":pr")
        XCTAssertEqual(single.slots, [ParameterizedSlot(name: "num", kind: .digits)])
        XCTAssertTrue(single.separator.isEmpty)
        XCTAssertTrue(single.trailingLiteral.isEmpty)

        let dual = try ParameterizedTriggerParser.parse(":gh{org:word}/{num:digits}").get()
        XCTAssertEqual(dual.prefix, ":gh")
        XCTAssertEqual(dual.slots, [
            ParameterizedSlot(name: "org", kind: .word),
            ParameterizedSlot(name: "num", kind: .digits)
        ])
        XCTAssertEqual(dual.separator, "/")
        XCTAssertTrue(dual.trailingLiteral.isEmpty)

        let alnum = try ParameterizedTriggerParser.parse(":tk{key:alnum}-{slug:any}").get()
        XCTAssertEqual(alnum.slots[0].kind, .alnum)
        XCTAssertEqual(alnum.slots[1].kind, .any)
        XCTAssertEqual(alnum.separator, "-")
    }

    func testParserRejectsInvalidPlaceholderSyntax() {
        XCTAssertEqual(
            ParameterizedTriggerParser.parse(":{num:digits}"),
            .failure(.missingPrefix)
        )
        XCTAssertEqual(
            ParameterizedTriggerParser.parse("{num:digits}"),
            .failure(.missingPrefix)
        )
        XCTAssertEqual(
            ParameterizedTriggerParser.parse(":pr{num:unknown}"),
            .failure(.unknownSlotKind("unknown"))
        )
        XCTAssertEqual(
            ParameterizedTriggerParser.parse(":pr{num:digits"),
            .failure(.unbalancedBraces)
        )
        XCTAssertEqual(
            ParameterizedTriggerParser.parse(":pr}num:digits{"),
            .failure(.unbalancedBraces)
        )
        XCTAssertEqual(
            ParameterizedTriggerParser.parse(":pr{num}"),
            .failure(.malformedPlaceholder("num"))
        )
        XCTAssertEqual(
            ParameterizedTriggerParser.parse(":pr{a:digits}-{a:word}"),
            .failure(.duplicateSlotName("a"))
        )
        XCTAssertEqual(
            ParameterizedTriggerParser.parse(":pr{a:digits}{b:word}"),
            .failure(.adjacentSlots)
        )
        XCTAssertEqual(
            ParameterizedTriggerParser.parse(":pr{a:digits}-{b:word}-{c:alnum}"),
            .failure(.tooManySlots(max: 2))
        )
        XCTAssertEqual(
            ParameterizedTriggerParser.parse(":pr"),
            .failure(.missingSlot)
        )
    }

    // MARK: - SnippetModel Codable & Secret Guardrail

    func testSnippetModelDecodesLegacyJSONWithDefaultFalse() throws {
        let json = """
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "title": "PR",
          "triggerKeyword": ":pr",
          "replacementText": "Pull Request"
        }
        """
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: Data(json.utf8))
        XCTAssertFalse(decoded.isParameterizedTrigger)
    }

    func testSnippetModelRoundTripsParameterizedFlagAndBlocksSecrets() throws {
        let snippet = SnippetModel(
            title: "PR Link",
            triggerKeyword: ":pr{num:digits}",
            replacementText: "PR #{{num}}",
            isParameterizedTrigger: true
        )
        XCTAssertTrue(snippet.isParameterizedTrigger)
        XCTAssertEqual(snippet.resolvedDelimiterMode, .keepDelimiter)

        let data = try JSONEncoder().encode(snippet)
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: data)
        XCTAssertTrue(decoded.isParameterizedTrigger)
        XCTAssertEqual(decoded, snippet)

        let secret = SnippetModel(
            title: "Secret",
            triggerKeyword: ":pw{id:digits}",
            replacementText: "topsecret",
            isSecret: true,
            isParameterizedTrigger: true
        )
        XCTAssertFalse(secret.isParameterizedTrigger)

        let smuggledSecretJSON = """
        {
          "id": "00000000-0000-0000-0000-000000000002",
          "title": "Secret",
          "triggerKeyword": ":pw{id:digits}",
          "replacementText": "",
          "isSecret": true,
          "isParameterizedTrigger": true
        }
        """
        let decodedSecret = try JSONDecoder().decode(SnippetModel.self, from: Data(smuggledSecretJSON.utf8))
        XCTAssertFalse(decodedSecret.isParameterizedTrigger)
    }

    // MARK: - Matching, Delimiters, App Scope & Capture Rendering

    func testParameterizedTriggerMatchesAndRendersCapturedValues() throws {
        let snippet = SnippetModel(
            title: "PR",
            triggerKeyword: ":pr{num:digits}",
            replacementText: "PR #{{num}}",
            isParameterizedTrigger: true
        )
        let snapshot = SnippetMatchSnapshot(snippets: [snippet])
        let engine = EventTapEngine()

        var ring = CharacterRingBuffer(capacity: 64)
        ring.append(contentsOf: "check :pr99 ")

        let match = try XCTUnwrap(engine.findMatch(
            characters: ring.makeArray(),
            snapshot: snapshot,
            bundleID: "com.apple.TextEdit"
        ))
        XCTAssertEqual(match.snippet.id, snippet.id)
        XCTAssertEqual(match.fieldText, ":pr99")
        XCTAssertEqual(match.terminator, " ")
        XCTAssertEqual(match.eraseCount, ":pr99".utf16.count)
        XCTAssertEqual(match.captures, ["num": "99"])

        let renderContext = MacroRenderContext(clipboardText: "", captures: match.captures)
        let rendered = MacroRenderer.expand(
            content: match.snippet.replacementText,
            context: renderContext,
            caseShape: match.caseShape
        )
        XCTAssertEqual(rendered.text + match.terminator, "PR #99 ")
    }

    func testTwoSlotParameterizedTriggerWithSeparator() throws {
        let snippet = SnippetModel(
            title: "GitHub PR",
            triggerKeyword: ":gh{org:word}/{num:digits}",
            replacementText: "https://github.com/{{org}}/repo/pull/{{num}}",
            isParameterizedTrigger: true
        )
        let matcher = AbbreviationMatcher(snippets: [snippet])
        let match = try XCTUnwrap(matcher.match(buffer: ":ghapple/42 "))
        XCTAssertEqual(match.matchedText, ":ghapple/42")
        XCTAssertEqual(match.captures, ["org": "apple", "num": "42"])

        let rendered = MacroRenderer.expand(
            content: snippet.replacementText,
            captures: match.captures
        )
        XCTAssertEqual(rendered.text, "https://github.com/apple/repo/pull/42")

        // Non-digits in second slot must not match.
        XCTAssertNil(matcher.match(buffer: ":ghapple/abc "))
    }

    func testParameterizedMatcherIsEmptyTracksCompiledTriggerCount() {
        XCTAssertTrue(ParameterizedTriggerMatcher.empty.isEmpty)
        let snippet = SnippetModel(
            title: "GitHub PR",
            triggerKeyword: ":gh{org:word}/{num:digits}",
            replacementText: "https://github.com/{{org}}/repo/pull/{{num}}",
            isParameterizedTrigger: true
        )
        let matcher = ParameterizedTriggerMatcher(snippets: [snippet])
        XCTAssertEqual(matcher.count, 1)
        XCTAssertFalse(matcher.isEmpty)
    }

    func testParameterizedTriggerHonorsDelimiterSetAndAppScopeAndImmediateGuardrail() {
        var whitespaceSnippet = SnippetModel(
            title: "Ticket",
            triggerKeyword: ":tk{id:alnum}",
            replacementText: "JIRA-{{id}}",
            includeApps: ["com.tinyspeck.slackmacgap"],
            isParameterizedTrigger: true
        )
        whitespaceSnippet.foldedExpansionPolicy = ExpansionPolicy(
            delimiterMode: .keepDelimiter,
            delimiterSet: .whitespaceOnly
        )

        let immediateSnippet = SnippetModel(
            title: "Invalid Immediate",
            triggerKeyword: ":im{num:digits}",
            replacementText: "#{{num}}",
            delimiterModeOverride: .immediate,
            isParameterizedTrigger: true
        )

        let matcher = AbbreviationMatcher(snippets: [whitespaceSnippet, immediateSnippet])

        // Immediate mode parameterized triggers never fire.
        XCTAssertNil(matcher.match(buffer: ":im12 "))
        XCTAssertNil(matcher.match(buffer: ":im12"))

        // Wrong app bundle is skipped.
        XCTAssertNil(matcher.match(buffer: ":tkABC123 ", bundleID: "com.apple.Safari"))

        // Punctuation delimiter is ignored under .whitespaceOnly.
        XCTAssertNil(matcher.match(buffer: ":tkABC123.", bundleID: "com.tinyspeck.slackmacgap"))

        // Whitespace delimiter in allowed app matches.
        let hit = matcher.match(buffer: ":tkABC123 ", bundleID: "com.tinyspeck.slackmacgap")
        XCTAssertEqual(hit?.captures, ["id": "ABC123"])
    }

    func testCapturedValuesHaveLiteralProvenanceAndDoNotReevaluateMacros() {
        let rendered = MacroRenderer.expand(
            content: "Value: {{val}}",
            clipboardText: "SECRET_CLIPBOARD",
            captures: ["val": "{{clipboard}}"]
        )
        XCTAssertEqual(rendered.text, "Value: {{clipboard}}")
    }

    // MARK: - Espanso Importer Translation

    func testEspansoImporterTranslatesSimpleRegexAndSkipsComplexRegex() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("espanso-param-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let yaml = """
        matches:
          - regex: ":pr(?P<num>\\\\d+)"
            label: "GitHub PR"
            replace: "https://github.com/org/repo/pull/{{num}}"
          - regex: ":tk(?P<id>[a-zA-Z0-9_-]+)"
            replace: "Ticket {{id}}"
          - regex: ":(foo|bar)(?P<id>[a-f0-9]{7})"
            label: "Complex Regex"
            replace: "Commit {{id}}"
          - regex: ":nope(?=x)(?P<id>[0-9]+)"
            label: "Lookahead Regex"
            replace: "never {{id}}"
        """
        let file = dir.appendingPathComponent("match.yml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(file)
        let snippets = result.groups.flatMap(\.snippets)
        // The alternation is beyond the parameterized grammar but compiles on #179's linear
        // engine, so it imports as a regex trigger; only the lookahead is skipped.
        XCTAssertEqual(snippets.count, 3)
        XCTAssertEqual(result.skippedRegex, 1)
        let complex = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":(foo|bar)(?P<id>[a-f0-9]{7})" })
        XCTAssertTrue(complex.isRegexTrigger)
        XCTAssertFalse(complex.isParameterizedTrigger)

        let pr = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":pr{num:digits}" })
        XCTAssertTrue(pr.isParameterizedTrigger)
        XCTAssertEqual(pr.replacementText, "https://github.com/org/repo/pull/{{num}}")
        XCTAssertEqual(pr.resolvedDelimiterMode, .keepDelimiter)

        let tk = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":tk{id:any}" })
        XCTAssertTrue(tk.isParameterizedTrigger)
        XCTAssertEqual(tk.replacementText, "Ticket {{id}}")

        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ":pr{num:digits}"
                && $0.severity == .translated
                && $0.reason == .regexTriggerTranslated
        })
        XCTAssertTrue(result.diagnostics.contains {
            $0.severity == .skipped && $0.reason == .regexTrigger
        })
    }

    // MARK: - Trigger kind exclusivity

    /// A snippet is literal, parameterized or regex — never two at once — whichever way the flags
    /// arrive: initializer, decoded library, or later mutation. Regex is the explicit choice and
    /// wins when both arrive together.
    func testRegexAndParameterizedFlagsAreMutuallyExclusive() throws {
        let both = SnippetModel(
            title: "Both",
            triggerKeyword: ":pr{num:digits}",
            replacementText: "x",
            isRegexTrigger: true,
            isParameterizedTrigger: true
        )
        XCTAssertTrue(both.isRegexTrigger)
        XCTAssertFalse(both.isParameterizedTrigger)
        XCTAssertFalse(both.isLiteralTrigger)

        let secret = SnippetModel(
            title: "Secret",
            triggerKeyword: ":pw{n:digits}",
            replacementText: "",
            isRegexTrigger: true,
            isSecret: true,
            isParameterizedTrigger: true
        )
        XCTAssertFalse(secret.isRegexTrigger)
        XCTAssertFalse(secret.isParameterizedTrigger)

        var encoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(both)) as? [String: Any]
        )
        encoded["isRegexTrigger"] = true
        encoded["isParameterizedTrigger"] = true
        let decoded = try JSONDecoder().decode(
            SnippetModel.self,
            from: JSONSerialization.data(withJSONObject: encoded)
        )
        XCTAssertTrue(decoded.isRegexTrigger)
        XCTAssertFalse(decoded.isParameterizedTrigger)

        var mutated = SnippetModel(title: "M", triggerKeyword: ":pr{num:digits}", replacementText: "x")
        mutated.isParameterizedTrigger = true
        XCTAssertFalse(mutated.isRegexTrigger)
        mutated.isRegexTrigger = true
        XCTAssertFalse(mutated.isParameterizedTrigger)
        mutated.isParameterizedTrigger = true
        XCTAssertFalse(mutated.isRegexTrigger)
        XCTAssertTrue(SnippetModel(title: "L", triggerKeyword: ":lit", replacementText: "x").isLiteralTrigger)
    }

    // MARK: - Snapshot compile budget & diagnostics

    func testParameterizedTriggersAreBoundedPerSnapshotAndTheRestAreReported() {
        let bound = ParameterizedTriggerMatcher.maxCompiledParameterizedTriggers
        var snippets: [SnippetModel] = [
            // Invalid syntax, disabled, and immediate-mode triggers must not consume compile budget.
            SnippetModel(
                title: "Broken",
                triggerKeyword: ":bad",
                replacementText: "never",
                isParameterizedTrigger: true
            ),
            SnippetModel(
                title: "Disabled",
                triggerKeyword: ":dis{num:digits}",
                replacementText: "{{num}}",
                enabled: false,
                isParameterizedTrigger: true
            ),
            SnippetModel(
                title: "Immediate",
                triggerKeyword: ":im{num:digits}",
                replacementText: "{{num}}",
                delimiterModeOverride: .immediate,
                isParameterizedTrigger: true
            )
        ]
        for index in 0..<(bound + 2) {
            snippets.append(SnippetModel(
                title: "Param \(index)",
                triggerKeyword: ":p\(index)-{num:digits}",
                replacementText: "#{{num}}",
                isParameterizedTrigger: true
            ))
        }

        let matcher = AbbreviationMatcher(snippets: snippets)
        XCTAssertEqual(matcher.parameterizedMatcher.count, bound)
        XCTAssertEqual(
            matcher.parameterizedMatcher.parameterizedTriggersOverBudget,
            [":p\(bound)-{num:digits}", ":p\(bound + 1)-{num:digits}"]
        )

        // Library order decides which ones compile: entries within the cap fire, overflow never fires.
        XCTAssertNotNil(matcher.match(characters: Array(" :p0-5 "), bundleID: nil))
        XCTAssertNotNil(matcher.match(characters: Array(" :p\(bound - 1)-5 "), bundleID: nil))
        XCTAssertNil(matcher.match(characters: Array(" :p\(bound)-5 "), bundleID: nil))
        XCTAssertNil(matcher.match(characters: Array(" :p\(bound + 1)-5 "), bundleID: nil))

        let engine = EventTapEngine()
        engine.snippets = snippets
        let lines = engine.silentNoExpandDiagnostics(library: snippets)
        XCTAssertTrue(lines.contains {
            $0.contains("2 parameterized trigger(s) exceed the \(bound)-per-library parameterized budget")
        })
        XCTAssertEqual(lines.filter { $0.contains("reason=parameterized-trigger-budget") }.count, 2)
        XCTAssertFalse(
            lines.contains { $0.contains(":p\(bound)") },
            "diagnostics carry hashes, never trigger text"
        )
    }

    func testInvalidTriggersPastTheBudgetAreSkippedAsInvalidNotReportedAsOverBudget() {
        let bound = ParameterizedTriggerMatcher.maxCompiledParameterizedTriggers
        var snippets: [SnippetModel] = (0..<bound).map { index in
            SnippetModel(
                title: "Param \(index)",
                triggerKeyword: ":p\(index)-{num:digits}",
                replacementText: "#{{num}}",
                isParameterizedTrigger: true
            )
        }
        // After the cap: an unparsable trigger and a one-character prefix trigger are invalid,
        // not over budget, so diagnostics must not blame the budget for them.
        snippets.append(SnippetModel(
            title: "Broken",
            triggerKeyword: ":bad",
            replacementText: "never",
            isParameterizedTrigger: true
        ))
        snippets.append(SnippetModel(
            title: "Short prefix",
            triggerKeyword: "x{num:digits}",
            replacementText: "never",
            isParameterizedTrigger: true
        ))
        snippets.append(SnippetModel(
            title: "Valid overflow",
            triggerKeyword: ":over-{num:digits}",
            replacementText: "never",
            isParameterizedTrigger: true
        ))

        let matcher = AbbreviationMatcher(snippets: snippets)
        XCTAssertEqual(matcher.parameterizedMatcher.count, bound)
        XCTAssertEqual(matcher.parameterizedMatcher.parameterizedTriggersOverBudget, [":over-{num:digits}"])
    }
}
