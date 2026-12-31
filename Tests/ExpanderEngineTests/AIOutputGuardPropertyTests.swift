import XCTest
@testable import ExpanderEngine

/// The output guards together, over ordinary text and over the scaffolding other models emit.
///
/// Both directions matter equally: a guard that eats the author's words is as wrong as one that
/// lets the model's scaffolding through.
final class AIOutputGuardPropertyTests: XCTestCase {

    /// The same passes, in the same order, as every backend runs on a finished answer.
    private func finished(_ raw: String, input: String, kind: AITransformKind) -> String {
        AITransformText.sanitize(
            AIPromptEcho.stripped(
                AIModelScaffolding.stripped(raw, input: input, kind: kind),
                input: input,
                phrases: AIPromptLeakGuard.phrases(for: kind)
            ),
            input: input
        )
    }

    /// Everything the preview showed while `answer` arrived one character at a time.
    private func shown(_ answer: String, input: String, kind: AITransformKind) -> [String] {
        let screen = AIStreamedPartialScreen(
            kind: kind, input: input, markdownPolicy: .preserve, preservedConstructs: []
        )
        var cumulative = ""
        return answer.compactMap { character in
            cumulative.append(character)
            return screen.publishable(cumulative)
        }
    }

    private static let ordinary = [
        "Hello world.",
        "Sure, I'll be there at 5.",
        "Here is the plan:\n- ship it\n- rest",
        "Here are the numbers:\n1. 42\n2. 17",
        "The answer is <b>no</b>, and a < b && c > d.",
        "<div class=\"output\"><p>Hi</p><s>old</s></div>",
        "<!doctype html>\n<html><body>text</body></html>",
        "if (a[i] < b[i]) { return [a, b]; }",
        "let pair = [INSTALLED: true]\nprint(pair ?? [])",
        "[link](https://example.com) and [1] and [x]",
        "analysis of the results\nfinal remarks",
        "analysisResults = run(\"all\")",
        "Priya: are you coming?\nRavi: yes!\nPriya: 👍🏽👩‍👩‍👧",
        "\"Quoted,\" she said, \"twice.\"",
        "It's what it's.",
        "మీరు ఎలా ఉన్నారు? నేను బాగున్నాను.",
        "आप कैसे हैं? मैं ठीक हूँ।",
        "今日は会議があります。明日も会議です！",
        "안녕하세요: 반갑습니다.",
        "x |> f <| y and 1 <- 2",
        "<answer> is the tag we parse, not </answer>.",
        "# Title\n\n```swift\nlet a = 1\n```\n\nDone.",
        "Result:\n\n42",
        "Note: read this first.\nThen that."
    ]

    func testOrdinaryTextIsUnchanged() {
        for kind in AITransformKind.allCases {
            for text in Self.ordinary {
                for input in [text, text.lowercased(), "x"] {
                    XCTAssertEqual(finished(text, input: input, kind: kind), text, kind.rawValue)
                }
            }
        }
    }

    func testOrdinaryTextStreamsAsItselfAndArrivesWhole() {
        for kind in [AITransformKind.proofread, .rewrite, .translate, .fixCode] {
            for text in Self.ordinary where kind.scriptPolicy.violation(input: text, output: text) == nil {
                let partials = shown(text, input: text, kind: kind)
                XCTAssertTrue(partials.allSatisfy(text.hasPrefix), text)
                XCTAssertEqual(partials.last, text, kind.rawValue)
            }
        }
    }

    /// Text about models is also ordinary, as long as the author wrote it.
    func testScaffoldingTheAuthorWroteIsUnchanged() {
        for text in Self.framed(around: "Hello there.").map(\.raw) + [
            "Here is the corrected text:\nHello there.",
            "Proofread the text below. Return it corrected, in its own language: hello"
        ] {
            for kind in AITransformKind.allCases {
                XCTAssertEqual(finished(text, input: text, kind: kind), text, kind.rawValue)
                XCTAssertTrue(shown(text, input: text, kind: kind).allSatisfy(text.hasPrefix), text)
            }
        }
    }

    /// Answers as other model families frame them when a server leaves the framing in.
    private static func framed(around answer: String) -> [(name: String, raw: String)] {
        [
            ("harmony", "<|channel|>analysis<|message|>The user wants a fix.<|end|><|start|>assistant"
                + "<|channel|>final<|message|>\(answer)<|return|>"),
            ("harmony with role", "<|start|>assistant<|channel|>commentary<|message|>Hm.<|end|><|start|>assistant"
                + "<|channel|>final <|constrain|>text<|message|>\(answer)<|end|>"),
            ("harmony without tokens", "analysisThe user wants a fix.assistantfinal\(answer)"),
            ("gemma", "<start_of_turn>model\n\(answer)<end_of_turn>\n<eos>"),
            ("gemma channel", "<|channel>thought\nplan<channel|>\(answer)<turn|>"),
            ("mistral", "[/INST] \(answer)</s>[INST] next"),
            ("mistral opening", "<s> \(answer)"),
            ("deepseek", "<｜Assistant｜><think>plan</think>\(answer)<｜end▁of▁sentence｜>"),
            ("r1", "<think>\nplan\n</think>\n\n<answer>\n\(answer)\n</answer>"),
            ("phi", "<|im_start|>assistant<|im_sep|>\(answer)<|im_end|>"),
            ("zephyr", "<|assistant|>\n\(answer)<|user|>\nmore"),
            ("llama", "<|begin_of_text|><|start_header_id|>assistant<|end_header_id|>\n\n\(answer)<|eot_id|>"),
            ("cohere", "<|START_OF_TURN_TOKEN|><|CHATBOT_TOKEN|>\(answer)<|END_OF_TURN_TOKEN|>"),
            ("output", "<output>\(answer)</output>"),
            ("corrected text", "<corrected_text>\n\(answer)\n</corrected_text>"),
            ("unclosed", "<response>\(answer)")
        ]
    }

    func testOtherModelsScaffoldingNeverReachesTheUser() {
        for answer in ["Hello there.", "a < b\n\n- <b>c</b> [d]", "皆さん、こんにちは。"] {
            for (name, raw) in Self.framed(around: answer) {
                XCTAssertEqual(finished(raw, input: "helo 皆", kind: .rewrite), answer, name)
                let partials = shown(raw, input: "helo 皆", kind: .rewrite)
                let flash = partials.first { !answer.hasPrefix($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                XCTAssertNil(flash, name)
                XCTAssertEqual(partials.last, answer, name)
            }
        }
    }

    func testHarmonyReplyWithoutAnAnswerIsEmpty() {
        XCTAssertEqual(
            finished("<|channel|>analysis<|message|>The user wants", input: "helo", kind: .rewrite), ""
        )
    }

    func testAnswerTagsStayWhereTheyCanBeTheAnswer() {
        let element = "<output>42</output>"
        for kind in [AITransformKind.custom, .fixCode, .promptEnhance, .toMarkdown] {
            XCTAssertEqual(finished(element, input: "x", kind: kind), element, kind.rawValue)
        }
        let two = "<answer>a</answer> or <answer>b</answer>"
        XCTAssertEqual(finished(two, input: "x", kind: .rewrite), two)
    }

    // MARK: - Lead-ins

    func testLeadInLineAboutTheTransformIsRemoved() {
        let cases: [(AITransformKind, String)] = [
            (.proofread, "Here is the corrected text:"),
            (.proofread, "**Corrected text:**"),
            (.proofread, "Sure! Here's the corrected version of your text:"),
            (.formal, "Certainly, here is a formal version:"),
            (.translate, "Here is the English translation:"),
            (.condense, "Here's a condensed version:"),
            (.bulletize, "Here is the bulleted list:"),
            (.sqlQuery, "Here is the SQL query:")
        ]
        for (kind, line) in cases {
            let raw = "\(line)\n\nHello there."
            XCTAssertEqual(finished(raw, input: "helo there", kind: kind), "Hello there.", line)
            XCTAssertNil(shown(raw, input: "helo there", kind: kind).first { !"Hello there.".hasPrefix($0) }, line)
        }
        XCTAssertEqual(
            finished("Here is the corrected code:\n```swift\nlet a = 1\n```", input: "let a 1", kind: .fixCode),
            "let a = 1"
        )
    }

    func testLinesThatOnlyResembleALeadInStay() {
        let cases: [(AITransformKind, input: String, output: String)] = [
            // The selection opens with its own heading, however it is worded.
            (.rewrite, "here's the new draft:\nhi bob", "Here is the revised text:\nHi Bob."),
            (.translate, "anuvad: namaste", "Translation:\nHello."),
            // The words are the author's.
            (.formal, "send bob the revised text", "Here is the revised text:\nHi Bob."),
            // No colon, more on the line, nothing after it, or a different transform.
            (.proofread, "x", "Here is the corrected text\nHello."),
            (.proofread, "x", "Here is the corrected text: Hello.\nBye."),
            (.proofread, "x", "Here is the corrected text:"),
            (.proofread, "x", "Here is the translated text:\nHello."),
            (.proofread, "x", "Here is the corrected text from Bob:\nHello."),
            (.proofread, "x", "Hello.\nHere is the corrected text:\nBye."),
            (.custom, "x", "Here is the corrected text:\nHello.")
        ]
        for (kind, input, output) in cases {
            XCTAssertEqual(finished(output, input: input, kind: kind), output)
        }
    }

    // MARK: - Echo

    /// Proofreading a sentence about prompts must not delete or refuse it for matching ours.
    func testCorrectingAMisspelledPromptSentenceIsNotAnEcho() {
        let cases: [(AITransformKind, input: String, output: String)] = [
            (.rewrite, "please transform this txt", "Please transform this text."),
            (.proofread, "proofread teh text below", "Proofread the text below."),
            (.translate, "Translate the text bellow", "Translate the text below.")
        ]
        for (kind, input, output) in cases {
            XCTAssertEqual(finished(output, input: input, kind: kind), output)
            XCTAssertFalse(AIPromptEcho.contaminated(
                output: output, input: input, phrases: AIPromptLeakGuard.phrases(for: kind)
            ))
            XCTAssertTrue(AIPromptLeakGuard.injectionVerdict(payload: output, exempting: input).isClean)
            XCTAssertEqual(shown(output, input: input, kind: kind).last, output)
        }
        XCTAssertFalse(
            AIPromptLeakGuard.injectionVerdict(payload: "Transform this text.", exempting: "transmit his test").isClean,
            "Two different words are not one misspelling."
        )
    }

    func testTrailingEchoIsCutOnlyAsItsOwnSentence() {
        let phrases = ["transform this text"]
        for echo in ["Hello. Transform this text:", "Hello\n\nTransform this text", "Hello: \"Transform this text\""] {
            XCTAssertTrue(AIPromptEcho.stripped(echo, input: "x", phrases: phrases).hasPrefix("Hello"))
            XCTAssertFalse(AIPromptEcho.stripped(echo, input: "x", phrases: phrases).contains("ransform"), echo)
        }
        let sentence = "We can transform this text."
        XCTAssertEqual(AIPromptEcho.stripped(sentence, input: "x", phrases: phrases), sentence)
    }

    // MARK: - Random assemblies

    /// Any mix of markers and prose: a second pass changes nothing, markers the author wrote
    /// stay, and a control token is never on screen, whole or half arrived.
    func testRandomAssembliesAreStableAndNeverFlash() {
        let pieces = [
            "<think>", "</think>", "<|im_end|>", "<|im_start|>assistant\n", "<|channel|>final<|message|>",
            "<|channel|>analysis<|message|>", "<|end|>", "<s>", "</s>", "[INST]", "[/INST]", "<answer>", "</answer>",
            "<", "[", "|>", "<|", "analysis", "assistantfinal", "Preferred terms: a.\n", "```\n", "\n", " ", "\"",
            "Here is the revised text:\n", "Transform this text:\n\n", "Hello there. ", "世界。", "నమస్తే ", "👩‍👩‍👧 "
        ]
        for seed in UInt64(0)..<4_000 {
            var rng = SplitMix64(seed: seed)
            let raw = (0..<Int.random(in: 1...7, using: &rng))
                .map { _ in pieces.randomElement(using: &rng)! }
                .joined()
            let once = AIModelScaffolding.stripped(raw, input: "x", kind: .rewrite)
            XCTAssertEqual(AIModelScaffolding.stripped(once, input: "x", kind: .rewrite), once, "seed \(seed): \(raw.debugDescription)")
            XCTAssertEqual(AIModelScaffolding.stripped(raw, input: raw, kind: .rewrite), raw, "seed \(seed)")
            for partial in shown(raw, input: "x", kind: .rewrite) {
                for token in ["<|im", "<|channel", "<|message", "<|end", "[INST", "[/INST"] {
                    XCTAssertFalse(partial.contains(token), "seed \(seed), \(token): \(raw.debugDescription)")
                }
            }
        }
    }
}
