import XCTest
@testable import ExpanderEngine

/// Apple's on-device model has a 4096-token context window shared between the instructions,
/// the prompt and the response. A few minutes of continuous dictation runs straight past it,
/// and an over-long request throws `.exceededContextWindowSize` — the session cannot answer
/// at all, so a long dictation would silently lose cleanup entirely.
///
/// These cases pin the budgeting and chunking that keeps that from happening. They test the
/// pure arithmetic and splitting, which run on every OS; the model call itself needs
/// macOS 26 and Apple Intelligence enabled.
final class ContextWindowBudgetTests: XCTestCase {

    private typealias Corrector = FoundationLanguageModelCorrector

    // MARK: - Estimation

    /// The estimate must never come in *under* the true token count: over-estimating costs
    /// one extra chunk, under-estimating costs the whole correction.
    func testTokenEstimateIsConservative() {
        // English averages roughly four characters per token; the estimate uses three.
        let text = String(repeating: "a", count: 300)
        XCTAssertGreaterThanOrEqual(Corrector.estimatedTokens(text), 100)
        XCTAssertGreaterThan(
            Corrector.estimatedTokens(text), text.count / 4,
            "Estimate fell below a realistic tokeniser count"
        )
    }

    func testTokenEstimateHandlesEmptyAndTinyInput() {
        XCTAssertEqual(Corrector.estimatedTokens(""), 1)
        XCTAssertGreaterThanOrEqual(Corrector.estimatedTokens("a"), 1)
    }

    // MARK: - Budget

    /// The budget must leave room for the response, which for a cleanup task is about as
    /// long as the input.
    func testBudgetReservesRoomForInstructionsAndResponse() {
        let instructions = CorrectionPromptBuilder.systemPrompt(policy: CorrectionPolicy())
        let budget = Corrector.inputTokenBudget(instructions: instructions)

        XCTAssertGreaterThan(budget, 0)
        XCTAssertLessThan(
            budget * 2 + Corrector.estimatedTokens(instructions),
            Corrector.contextWindowTokens,
            "Input + response + instructions must fit the window with headroom"
        )
    }

    /// A huge instruction block must not produce a zero or negative budget.
    func testBudgetHasAFloorForOversizedInstructions() {
        let huge = String(repeating: "instruction ", count: 5000)
        XCTAssertGreaterThan(Corrector.inputTokenBudget(instructions: huge), 0)
    }

    // MARK: - Chunking

    func testShortTranscriptIsNotChunked() {
        let text = "Deploy the gateway at three."
        XCTAssertEqual(Corrector.chunk(text, budgetTokens: 1000), [text])
    }

    /// Every chunk must fit the budget, or the request it is sent in will be refused.
    func testEveryChunkFitsTheBudget() {
        let sentence = "This is a sentence of moderate length that a person might dictate. "
        let text = String(repeating: sentence, count: 200)
        let budget = 128

        let chunks = Corrector.chunk(text, budgetTokens: budget)
        XCTAssertGreaterThan(chunks.count, 1, "A long transcript must be split")

        for chunk in chunks {
            XCTAssertLessThanOrEqual(
                Corrector.estimatedTokens(chunk), budget,
                "Chunk of \(chunk.count) chars exceeds the \(budget)-token budget"
            )
        }
    }

    /// Nothing may be dropped — the user said all of it.
    func testChunkingPreservesEveryWord() {
        let text = (0..<400).map { "word\($0)" }.joined(separator: " ") + "."
        let chunks = Corrector.chunk(text, budgetTokens: 64)

        let originalWords = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let chunkedWords = chunks.flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) }

        XCTAssertEqual(chunkedWords, originalWords, "Chunking lost or reordered words")
    }

    /// Dictation without punctuation is one enormous "sentence". It must still split.
    func testUnpunctuatedDictationStillSplits() {
        let text = (0..<600).map { "word\($0)" }.joined(separator: " ")
        XCTAssertFalse(text.contains("."))

        let budget = 64
        let chunks = Corrector.chunk(text, budgetTokens: budget)

        XCTAssertGreaterThan(chunks.count, 1, "An unpunctuated transcript was never split")
        for chunk in chunks {
            XCTAssertLessThanOrEqual(Corrector.estimatedTokens(chunk), budget)
        }

        let rejoined = chunks.joined(separator: " ").split(whereSeparator: \.isWhitespace).map(String.init)
        XCTAssertEqual(rejoined, text.split(whereSeparator: \.isWhitespace).map(String.init))
    }

    func testUnbrokenUnicodeTranscriptSplitsWithoutLosingGraphemes() {
        let text = String(repeating: "界", count: 300)
        let chunks = Corrector.chunk(text, budgetTokens: 16)

        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertEqual(chunks.joined(), text)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(Corrector.estimatedTokens(chunk), 16)
        }
    }

    func testNonPositiveChunkBudgetIsClampedAndTerminates() {
        let text = "abcdefghij"
        let chunks = Corrector.chunk(text, budgetTokens: 0)

        XCTAssertEqual(chunks.joined(), text)
        XCTAssertTrue(chunks.allSatisfy { !$0.isEmpty })
    }

    /// Chunks should land on sentence boundaries where they exist — the model needs a whole
    /// sentence to punctuate it correctly.
    func testChunksPreferSentenceBoundaries() {
        let text = String(repeating: "Alpha beta gamma delta. ", count: 60)
        let chunks = Corrector.chunk(text, budgetTokens: 64)

        XCTAssertGreaterThan(chunks.count, 1)
        for chunk in chunks.dropLast() {
            XCTAssertTrue(
                chunk.hasSuffix("."),
                "Chunk did not end on a sentence boundary: …\(chunk.suffix(30))"
            )
        }
    }

    func testChunkingIsStableForRealisticDictationLength() {
        // Roughly five minutes of speech at 150 wpm.
        let words = (0..<750).map { "word\($0)" }.joined(separator: " ")
        let instructions = CorrectionPromptBuilder.systemPrompt(policy: CorrectionPolicy())
        let budget = Corrector.inputTokenBudget(instructions: instructions)

        let chunks = Corrector.chunk(words, budgetTokens: budget)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(Corrector.estimatedTokens(chunk), budget)
        }
        XCTAssertEqual(
            chunks.joined(separator: " ").split(whereSeparator: \.isWhitespace).count,
            750
        )
    }

    // MARK: - Fuzz

    /// Whatever the transcript, chunking never loses a word and never exceeds the budget.
    func testChunkingFuzz() {
        var rng = SplitMix64(seed: 0xB0DE)
        let fragments = ["hello", "world.", "a", "supercalifragilistic", "!", "?", "  ", "🚀", "end."]

        for _ in 0..<400 {
            let count = Int(rng.next() % 200)
            let text = (0..<count)
                .map { _ in fragments[Int(rng.next() % UInt64(fragments.count))] }
                .joined(separator: " ")
            let budget = Int(rng.next() % 120) + 16

            let chunks = Corrector.chunk(text, budgetTokens: budget)

            let before = text.split(whereSeparator: \.isWhitespace).map(String.init)
            let after = chunks.flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
            XCTAssertEqual(after, before, "Fuzz lost words for: \(text.prefix(60))…")

            // A single indivisible token can exceed the budget; nothing else may.
            for chunk in chunks where chunk.split(whereSeparator: \.isWhitespace).count > 1 {
                XCTAssertLessThanOrEqual(
                    Corrector.estimatedTokens(chunk), budget,
                    "Multi-word chunk exceeded budget"
                )
            }
        }
    }

    // MARK: - Telemetry & Chunk Fallback Seam

    private func makeCorrectionRequest(
        transcript: String,
        policy: CorrectionPolicy = CorrectionPolicy(),
        deadline: Date = Date().addingTimeInterval(5)
    ) -> CorrectionRequest {
        CorrectionRequest(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1),
            rawTranscript: transcript,
            locale: Locale(identifier: "en_US"),
            policy: policy,
            deadline: deadline,
            privacyRoute: .onDeviceOnly
        )
    }

    func testDelayedStubResponderMeasuresNonZeroLatencyAndPropagatesToValidator() async throws {
        let corrector = Corrector(
            chunkResponder: { _, chunk, _ in
                try? await Task.sleep(nanoseconds: 15_000_000)
                return chunk.prefix(1).uppercased() + chunk.dropFirst()
            }
        )
        let rawText = "deploy the release build at three."
        let request = makeCorrectionRequest(transcript: rawText)
        let candidate = try await corrector.correct(request)

        XCTAssertEqual(candidate.providerID, corrector.descriptor.id)
        XCTAssertGreaterThan(candidate.latencyMs, 0, "Real elapsed latency must be measured")
        XCTAssertEqual(candidate.totalChunks, 1)
        XCTAssertEqual(candidate.fallbackChunks, 0)
        XCTAssertEqual(candidate.degradedChunks, 0)
        XCTAssertFalse(candidate.isDegraded)

        let raw = RawTranscript(
            text: rawText,
            localeIdentifier: "en_US",
            providerID: "test",
            modelVersion: "1"
        )
        let outcome = CorrectionValidator.validate(
            candidate: candidate,
            raw: raw,
            policy: request.policy,
            protectedSpans: []
        )
        guard case .accepted(let metrics) = outcome else {
            return XCTFail("Expected accepted outcome, got \(outcome)")
        }
        XCTAssertEqual(metrics["latencyMs"], candidate.latencyMs)
        XCTAssertEqual(metrics["totalChunks"], 1)
        XCTAssertEqual(metrics["fallbackChunks"], 0)
        XCTAssertEqual(metrics["degradedChunks"], 0)
    }

    func testFailingChunkRecordsExactFallbackCountAndPropagatesToValidator() async throws {
        let counter = ChunkCallCounter()
        let corrector = Corrector(
            chunkResponder: { _, chunk, _ in
                let index = counter.next()
                if index == 1 {
                    return nil
                }
                return chunk
            },
            chunkBudgetOverride: 10
        )

        let transcript = "First sentence here. Second sentence here. Third sentence here."
        let expectedChunks = Corrector.chunk(transcript, budgetTokens: 10)
        XCTAssertGreaterThanOrEqual(expectedChunks.count, 3)

        let request = makeCorrectionRequest(transcript: transcript)
        let candidate = try await corrector.correct(request)

        XCTAssertEqual(candidate.totalChunks, expectedChunks.count)
        XCTAssertEqual(candidate.fallbackChunks, 1)
        XCTAssertEqual(candidate.degradedChunks, 1)
        XCTAssertTrue(candidate.isDegraded)

        let raw = RawTranscript(
            text: transcript,
            localeIdentifier: "en_US",
            providerID: "test",
            modelVersion: "1"
        )
        let outcome = CorrectionValidator.validate(
            candidate: candidate,
            raw: raw,
            policy: request.policy,
            protectedSpans: []
        )
        guard case .accepted(let metrics) = outcome else {
            return XCTFail("Expected accepted outcome, got \(outcome)")
        }
        XCTAssertEqual(metrics["totalChunks"], Double(expectedChunks.count))
        XCTAssertEqual(metrics["fallbackChunks"], 1)
        XCTAssertEqual(metrics["degradedChunks"], 1)
    }

    /// Naming every chunk's terms in every prompt made models reproduce earlier text in later
    /// chunks.
    func testEachChunkIsGivenOnlyItsOwnProtectedTerms() async throws {
        let transcript = "Deploy AlphaGateway first today. Then restart BetaWorker right after."
        let expectedChunks = Corrector.chunk(transcript, budgetTokens: 12)
        XCTAssertEqual(expectedChunks.count, 2)
        let spans = ["AlphaGateway", "BetaWorker"].map {
            ProtectedSpan(
                kind: .codeIdentifier, originalText: $0, canonicalForm: $0,
                utf16RangeStart: 0, utf16RangeLength: $0.utf16.count
            )
        }

        let corrector = Corrector(
            chunkResponder: { instructions, chunk, _ in
                let ownTerm = chunk.contains("AlphaGateway") ? "AlphaGateway" : "BetaWorker"
                let otherTerm = ownTerm == "AlphaGateway" ? "BetaWorker" : "AlphaGateway"
                guard instructions.contains(ownTerm), !instructions.contains(otherTerm) else { return "wrong prompt" }
                // The second answer repeats the first chunk's term, so that chunk stays raw.
                return ownTerm == "BetaWorker" ? "AlphaGateway " + chunk : chunk
            },
            chunkBudgetOverride: 12
        )
        let base = makeCorrectionRequest(transcript: transcript)
        let candidate = try await corrector.correct(CorrectionRequest(
            sessionID: base.sessionID,
            generation: base.generation,
            rawTranscript: transcript,
            locale: base.locale,
            policy: base.policy,
            protectedSpans: spans,
            deadline: base.deadline,
            privacyRoute: base.privacyRoute
        ))

        XCTAssertEqual(candidate.text, transcript)
        XCTAssertEqual(candidate.totalChunks, 2)
        XCTAssertEqual(candidate.fallbackChunks, 1)
    }

    func testExpiredDeadlineRecordsFallbackCountsForSkippedChunks() async throws {
        let counter = ChunkCallCounter()
        let corrector = Corrector(
            chunkResponder: { _, chunk, _ in
                _ = counter.next()
                try? await Task.sleep(nanoseconds: 150_000_000)
                return chunk
            },
            chunkBudgetOverride: 10
        )

        let transcript = "First sentence here. Second sentence here. Third sentence here."
        let expectedChunks = Corrector.chunk(transcript, budgetTokens: 10)
        XCTAssertGreaterThanOrEqual(expectedChunks.count, 3)

        // First chunk starts while > 0.2s remain, sleeps 150ms, leaving <= 0.2s for remaining chunks.
        let request = makeCorrectionRequest(
            transcript: transcript,
            deadline: Date().addingTimeInterval(0.30)
        )
        let candidate = try await corrector.correct(request)

        XCTAssertEqual(counter.count, 1, "Only the first chunk should have reached the responder")
        XCTAssertEqual(candidate.totalChunks, expectedChunks.count)
        XCTAssertEqual(candidate.fallbackChunks, expectedChunks.count - 1)
        XCTAssertGreaterThan(candidate.latencyMs, 0)
        XCTAssertEqual(candidate.text, expectedChunks.joined(separator: " "))
    }

    func testCorrectionCandidateCodableBackwardCompatibility() throws {
        let legacyJSON = """
        {
            "text": "Hello world.",
            "providerID": "apple.foundation-models",
            "modelVersion": "system-language-model",
            "edits": [],
            "latencyMs": 42.5,
            "promptVersion": "2.0",
            "refusalDetected": false
        }
        """
        let decodedLegacy = try JSONDecoder().decode(
            CorrectionCandidate.self,
            from: Data(legacyJSON.utf8)
        )
        XCTAssertEqual(decodedLegacy.totalChunks, 1)
        XCTAssertEqual(decodedLegacy.fallbackChunks, 0)
        XCTAssertFalse(decodedLegacy.isDegraded)

        let degraded = CorrectionCandidate(
            text: "Hello world.",
            providerID: "apple.foundation-models",
            modelVersion: "system-language-model",
            latencyMs: 85.2,
            totalChunks: 4,
            fallbackChunks: 2
        )
        let roundTripped = try JSONDecoder().decode(
            CorrectionCandidate.self,
            from: try JSONEncoder().encode(degraded)
        )
        XCTAssertEqual(roundTripped, degraded)
        XCTAssertEqual(roundTripped.totalChunks, 4)
        XCTAssertEqual(roundTripped.fallbackChunks, 2)
        XCTAssertTrue(roundTripped.isDegraded)
    }

    private final class ChunkCallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0

        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            let current = calls
            calls += 1
            return current
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return calls
        }
    }
}
