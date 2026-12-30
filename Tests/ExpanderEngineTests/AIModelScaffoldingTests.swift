import XCTest
@testable import ExpanderEngine

/// Text that is not a transform of the selection must not reach the preview or the document:
/// model reasoning, chat control tokens, and DevType's own per-request prompt sections.
final class AIModelScaffoldingTests: XCTestCase {

    // MARK: - Reasoning

    func testLeadingReasoningIsRemoved() {
        for (open, close) in [("<think>", "</think>"), ("<Thinking>", "</Thinking>"), ("[THINK]", "[/THINK]")] {
            XCTAssertEqual(
                AIModelScaffolding.stripped("\n\(open)\nThe user wants…\n\(close)\n\nHello world.", input: "helo world", kind: .rewrite),
                "Hello world."
            )
        }
    }

    func testUnclosedReasoningLeavesNothing() {
        XCTAssertEqual(AIModelScaffolding.stripped("<think>Okay, the user", input: "hi", kind: .rewrite), "")
    }

    func testOrphanCloseDropsTheReasoningBeforeIt() {
        XCTAssertEqual(
            AIModelScaffolding.stripped("Let me fix this.\n</think>\nHello.", input: "helo", kind: .rewrite),
            "Hello."
        )
    }

    func testReasoningTagsInTheSelectionAreContent() {
        let text = "<think>Keep me</think> please."
        XCTAssertEqual(AIModelScaffolding.stripped(text, input: "<think>kep me</think> please", kind: .rewrite), text)
    }

    // MARK: - Control tokens

    func testControlTokensEndTheAnswer() {
        XCTAssertEqual(
            AIModelScaffolding.stripped(
                "<|im_start|>assistant\nHello.<|im_end|>\n<|im_start|>user\nmore",
                input: "helo",
                kind: .rewrite
            ),
            "Hello."
        )
        XCTAssertEqual(AIModelScaffolding.stripped("Hello.<|eot_id|>", input: "helo", kind: .rewrite), "Hello.")
    }

    func testReasoningAfterATurnHeaderIsRemoved() {
        let raw = "<|im_start|>assistant\n<think>plan</think>Hello."
        XCTAssertEqual(AIModelScaffolding.stripped(raw, input: "helo", kind: .proofread), "Hello.")
        let partials = shown(raw, kind: .proofread, input: "helo")
        XCTAssertEqual(partials.last, "Hello.")
        XCTAssertFalse(partials.contains { $0.contains("<") || $0.contains("plan") || $0.contains("assistant") })
    }

    func testControlTokensInTheSelectionAreContent() {
        let text = "Use <|im_end|> to stop."
        XCTAssertEqual(AIModelScaffolding.stripped(text, input: "use <|im_end|> to stop", kind: .rewrite), text)
    }

    func testOrdinaryMarkupIsUntouched() {
        let text = "a < b and <strong>c</strong> [link] x <- y <e"
        XCTAssertEqual(AIModelScaffolding.stripped(text, input: "x", kind: .rewrite), text)
    }

    // MARK: - Prompt sections

    func testStyleSectionLinesAreRemoved() {
        XCTAssertEqual(
            AIModelScaffolding.stripped("Preferred terms: DevType, Priya.\nHello.", input: "helo", kind: .rewrite),
            "Hello."
        )
    }

    /// A translation gets no style section, so such a line can only be the user's own heading.
    func testTranslatedHeadingThatLooksLikeAStyleSectionIsKept() {
        let answer = "Preferred terms: Hello.\nMy name is Ravi."
        XCTAssertEqual(
            AIModelScaffolding.stripped(answer, input: "Pasandida shabd: Namaste.", kind: .translate),
            answer
        )
    }

    /// Text from earlier results, other fields, or the page must never be in the prompt:
    /// what is not there cannot be copied into the answer.
    func testPromptCarriesNoSurroundingTextOrPage() {
        let context = AIWritingContext(
            preCaretText: "PREVIOUS-PARAGRAPH",
            postCaretText: "NEXT-PARAGRAPH",
            browserURL: "https://example.com/private-page",
            appBundleID: "com.example.app"
        )
        for kind in AITransformKind.allCases {
            let prompt = AITransformPipeline.resolvedInstructions(
                kind: kind,
                customInstructions: "Be brief",
                writingContext: context
            )
            for leaked in ["PREVIOUS-PARAGRAPH", "NEXT-PARAGRAPH", "example.com", "com.example.app"] {
                XCTAssertFalse(prompt.contains(leaked), "\(kind.rawValue) prompt carries \(leaked)")
            }
        }
    }

    func testFaithfulKindsGetNoStyleSummary() {
        let style = "Preferred terms: DevType."
        for kind in [AITransformKind.proofread, .translate, .fixCode, .toJson, .toTable] {
            XCTAssertFalse(
                AITransformPipeline.resolvedInstructions(kind: kind, customInstructions: nil, styleContext: style)
                    .contains("DevType")
            )
        }
        XCTAssertTrue(
            AITransformPipeline.resolvedInstructions(kind: .rewrite, customInstructions: nil, styleContext: style)
                .contains("DevType")
        )
    }

    // MARK: - Echo corpus

    /// Hard-wrapped prompt lines used to register "stays as it is" as prompt text, and the
    /// strip then cut it off the end of a correct translation.
    func testOrdinaryWordsThatMatchAPromptLineWrapSurvive() {
        let answer = "Everything stays as it is."
        XCTAssertEqual(
            AIPromptEcho.stripped(answer, input: "anni alage untayi", phrases: AIPromptLeakGuard.phrases(for: .translate)),
            answer
        )
        XCTAssertTrue(
            AIPromptLeakGuard.injectionVerdict(payload: "Take both lists and combine them.", exempting: "x").isClean
        )
    }

    func testEveryKindKeepsAnInstructionPhrase() {
        for kind in AITransformKind.allCases {
            let framing = Set(AIPromptEcho.phrases(framing: kind.framing))
            XCTAssertTrue(
                AIPromptLeakGuard.phrases(for: kind).contains { !framing.contains($0) },
                kind.rawValue
            )
        }
    }

    /// The output is compared in a different form from the phrases; both must still agree.
    func testEveryPromptPhraseIsRecognisedInItsOwnPrompt() {
        for kind in AITransformKind.allCases {
            let prompt = kind.framing + "\n\n" + kind.instructions
            for phrase in AIPromptEcho.phrases(framing: prompt) {
                XCTAssertTrue(
                    AIPromptEcho.contaminated(output: prompt, input: "x", phrases: [phrase]),
                    "\(kind.rawValue): \(phrase)"
                )
            }
        }
    }

    func testEchoMatchesWholeWordsOnly() {
        XCTAssertFalse(AIPromptEcho.contaminated(
            output: "We retransform this text daily.",
            input: "x",
            phrases: ["transform this text"]
        ))
        for separator in [": ", ":", ".", "; ", "!"] {
            XCTAssertTrue(
                AIPromptEcho.contaminated(
                    output: "Fixed. Transform this text\(separator)Hello.",
                    input: "x",
                    phrases: ["transform this text"]
                ),
                separator
            )
        }
        XCTAssertFalse(
            AIPromptLeakGuard.injectionVerdict(payload: "Fixed. Transform this text:Hello.", exempting: "x").isClean
        )
        XCTAssertNil(AIPromptEcho.stripLeadingPhrase("Transform this textbook", phrase: "transform this text"))
    }

    // MARK: - Streamed partials

    private func screen(_ kind: AITransformKind, input: String) -> AIStreamedPartialScreen {
        AIStreamedPartialScreen(kind: kind, input: input, markdownPolicy: .preserve, preservedConstructs: [])
    }

    /// Feeds an answer one character at a time and returns everything the preview showed.
    private func shown(_ answer: String, kind: AITransformKind, input: String) -> [String] {
        let screen = screen(kind, input: input)
        var cumulative = ""
        return answer.compactMap { character in
            cumulative.append(character)
            return screen.publishable(cumulative)
        }
    }

    func testCleanAnswerStreamsThrough() {
        XCTAssertEqual(shown("Hello world.", kind: .proofread, input: "helo wrld").last, "Hello world.")
    }

    func testReasoningNeverShowsWhileStreaming() {
        let partials = shown("<think>secret plan</think>Hello.", kind: .proofread, input: "helo")
        XCTAssertEqual(partials.last, "Hello.")
        XCTAssertFalse(partials.contains { $0.contains("<") || $0.contains("secret") })
    }

    func testControlTokenNeverFlashes() {
        let partials = shown("Hello.<|im_end|>", kind: .proofread, input: "helo")
        XCTAssertEqual(partials.last, "Hello.")
        XCTAssertFalse(partials.contains { $0.contains("<|") })
    }

    func testLeadingEchoIsNotShown() {
        let framing = AITransformKind.proofread.framing
        let partials = shown(framing + "Hello.", kind: .proofread, input: "helo")
        XCTAssertEqual(partials.last, "Hello.")
        XCTAssertFalse(partials.contains { $0.localizedCaseInsensitiveContains("proofread the text") })
    }

    func testRejectedPartialsStayRejected() {
        let echo = shown(
            "Hello. Transform this text: and then some more words",
            kind: .rewrite,
            input: "helo"
        )
        XCTAssertFalse(echo.contains { $0.localizedCaseInsensitiveContains("transform this text") })

        let runaway = shown(String(repeating: "word ", count: 60), kind: .proofread, input: "what is it?")
        XCTAssertTrue(runaway.allSatisfy { $0.count <= AILengthPolicy.floorCharacters })

        let drift = shown("नमस्ते", kind: .proofread, input: "hello")
        XCTAssertTrue(drift.isEmpty)
    }

    func testInvalidatedErrorsAreExactlyTheRejectedOutputs() {
        for error in [AITransformError.refusal, .promptEcho, .languageDrift, .unexpectedRewrite, .responseTruncated] {
            XCTAssertTrue(error.invalidatesPartial)
        }
        for error in [AITransformError.decodingFailure, .guardrailViolation, .rateLimited, .busy] {
            XCTAssertFalse(error.invalidatesPartial)
        }
    }
}
