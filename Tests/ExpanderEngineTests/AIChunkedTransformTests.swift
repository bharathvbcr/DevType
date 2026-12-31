import XCTest
@testable import ExpanderEngine

/// Long text runs in pieces. The pieces must come back as the author's document: same breaks,
/// nothing added at the seams, and nothing asked of the model where there is nothing to change.
final class AIChunkedTransformTests: XCTestCase {

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func append(_ input: String) { lock.lock(); stored.append(input); lock.unlock() }
        var inputs: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    private func run(
        _ input: String,
        kind: AITransformKind = .proofread,
        contextSize: Int,
        model: @escaping @Sendable (String) -> String
    ) async -> (result: Result<String, AITransformError>, inputs: [String]) {
        let calls = Calls()
        let result = await AITransformPipeline.execute(
            kind: kind,
            input: input,
            customInstructions: nil,
            contextSize: contextSize,
            attempt: 0,
            streamPartials: false,
            onPartial: nil
        ) { request, _ in
            let body = String(request.userPrompt.dropFirst(kind.framing.count))
            calls.append(body)
            return model(body)
        }
        return (result, calls.inputs)
    }

    /// Fits a paragraph or two, but not the documents below.
    private var smallContext: Int {
        AITokenBudget.estimateTokensHeuristic(AITransformKind.proofread.instructions) + 330
    }

    private func paragraph(_ seed: Int) -> String {
        (0..<4).map { "Line \($0) of paragraph \(seed) keeps its own words here." }.joined(separator: "\n")
    }

    func testChunkWhitespaceDoesNotAddToTheAuthorsSeparators() async {
        let document = (0..<6).map(paragraph).joined(separator: "\n\n\n")
        let run = await run(document, contextSize: smallContext) { "\n" + $0 + "\n\n" }
        XCTAssertGreaterThan(run.inputs.count, 2)
        XCTAssertEqual(run.result, .success(document))
    }

    func testAFlattenedChunkIsRepairedLineByLine() async {
        let document = (0..<6).map(paragraph).joined(separator: "\n\n")
        let run = await run(document, contextSize: smallContext) {
            $0.replacingOccurrences(of: "\n", with: " ")
        }
        XCTAssertEqual(run.result, .success(document))
    }

    func testChunksWithNothingToCorrectNeverReachTheModel() async {
        let document = ["First line here", "---", "2026", "•", "🎉", "Last line here"].joined(separator: "\n")
        let run = await run(document, contextSize: 4_096) { body in
            body.contains(where: \.isLetter)
                ? body.replacingOccurrences(of: "\n", with: " ")
                : "There is nothing to correct."
        }
        XCTAssertEqual(run.result, .success(document))
        XCTAssertEqual(Array(run.inputs.dropFirst()), ["First line here", "Last line here"])
    }

    func testATrailingNewlineIsNotALostLineStructure() async {
        let run = await run("one two\nthree four", contextSize: 4_096) { $0 + "\n" }
        XCTAssertEqual(run.result, .success("one two\nthree four"))
        XCTAssertEqual(run.inputs.count, 1, "No line-by-line repair for whitespace after the answer.")
    }

    // MARK: - Splitting

    private func split(_ body: String) throws -> (first: AITransformText.Segment, second: AITransformText.Segment) {
        let segment = AITransformText.Segment(body: body, separator: "\n")
        let parts = try XCTUnwrap(AITransformText.splitForChunking(segment))
        XCTAssertEqual(
            AITransformText.joined([parts.first, parts.second], bodies: [parts.first.body, parts.second.body]),
            body + "\n"
        )
        return parts
    }

    func testLongParagraphsSplitBetweenSentences() throws {
        let english = try split("We left early. The rain had stopped by then. Nobody minded at all, really.")
        XCTAssertEqual(english.first.body, "We left early. The rain had stopped by then.")
        XCTAssertEqual(english.first.separator, " ")
        let japanese = try split("今日は会議があります。明日も会議があります。")
        XCTAssertEqual(japanese.first.body, "今日は会議があります。")
        XCTAssertEqual(japanese.first.separator, "")
        XCTAssertEqual(try split("version 1.25 of app.example.com/a?b=c is out").first.separator, " ")
    }

    /// Whatever the text, splitting and rejoining gives it back exactly.
    func testRandomTextSurvivesSplitting() {
        let pieces = ["a", "word", " ", "  ", "\n", ". ", ".", "。", "！", "నమస్తే", "👩‍👩‍👧", "\r\n", "?", "界"]
        for seed in UInt64(0)..<2_000 {
            var rng = SplitMix64(seed: seed)
            let body = (0..<Int.random(in: 1...30, using: &rng)).map { _ in pieces.randomElement(using: &rng)! }.joined()
            let segment = AITransformText.Segment(body: body, separator: "\n\n")
            guard let parts = AITransformText.splitForChunking(segment) else { continue }
            XCTAssertFalse(parts.first.body.isEmpty || parts.second.body.isEmpty, "seed \(seed)")
            XCTAssertEqual(
                parts.first.body + parts.first.separator + parts.second.body + parts.second.separator,
                body + "\n\n",
                "seed \(seed)"
            )
        }
    }

    // MARK: - Response limit

    private func limit(_ kind: AITransformKind, _ input: String, budgeted: Int = 32, contextSize: Int = 4_096) -> Int {
        AITokenBudget.responseLimit(
            budgeted: budgeted, kind: kind, input: input, instructions: kind.instructions, contextSize: contextSize
        )
    }

    /// Foundation Models cuts at the limit silently, so a short input must not mean a short limit.
    func testShortInputDoesNotCutAnOpenEndedAnswer() {
        XCTAssertEqual(limit(.explainRegex, "[0-9]+"), 2_048)
        XCTAssertEqual(limit(.sqlQuery, "all users"), 2_048)
        // Three tokens a scalar still fits a full-length correction.
        XCTAssertGreaterThanOrEqual(limit(.proofread, String(repeating: "నమ", count: 200)), 1_200)
    }

    func testResponseLimitStaysInTheContextAndNeverDropsBelowTheBudget() {
        XCTAssertEqual(limit(.proofread, "what is it?"), 256, "A correction that runs away is rejected anyway.")
        let long = String(repeating: "word ", count: 1_800)
        XCTAssertLessThan(limit(.rewrite, long), 4_096 - 1_800)
        XCTAssertEqual(limit(.rewrite, long, budgeted: 900, contextSize: 3_000), 900)
    }
}
