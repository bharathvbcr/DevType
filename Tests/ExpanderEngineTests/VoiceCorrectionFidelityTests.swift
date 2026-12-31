import XCTest
@testable import ExpanderEngine

/// A correction pass may only polish what was said: it must not answer it, and it must not eat
/// or invent words.
final class VoiceCorrectionFidelityTests: XCTestCase {

    private func raw(_ text: String) -> RawTranscript {
        RawTranscript(text: text, localeIdentifier: "en_US", providerID: "test", modelVersion: "1")
    }

    private func isAccepted(_ candidate: String, for spoken: String, providerID: String = "ollama") -> Bool {
        let outcome = CorrectionValidator.validate(
            candidate: CorrectionCandidate(text: candidate, providerID: providerID, modelVersion: "m"),
            raw: raw(spoken),
            policy: CorrectionPolicy(),
            protectedSpans: []
        )
        if case .accepted = outcome { return true }
        return false
    }

    private func correct(_ text: String) async throws -> String {
        let request = CorrectionRequest(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1),
            rawTranscript: text,
            deadline: Date().addingTimeInterval(60),
            privacyRoute: .onDeviceOnly
        )
        return try await DeterministicCorrector().correct(request).text
    }

    // MARK: - Replies

    func testAnAnswerToTheSpeechIsRefused() {
        for (spoken, reply) in [
            ("what is the capital of france", "The capital of France is Paris."),
            ("how many days are in a leap year", "There are 366 days in a leap year."),
            ("write me a short poem about the sea", "Waves whisper softly under silver moonlight."),
            ("can you hear me", "Yes, I can hear you."),
            ("is it ready", "Yes, it is ready."),
            ("can you help me with the report", "Absolutely! Share your draft whenever ready.")
        ] {
            XCTAssertFalse(isAccepted(reply, for: spoken), reply)
        }
    }

    func testOrdinaryCleanupIsAccepted() {
        for (spoken, cleaned) in [
            ("what is the capital of france", "What is the capital of France?"),
            ("whats the plan for tomorrow", "What's the plan for tomorrow?"),
            ("what is the plan", "What's the plan?"),
            ("um so i think we should uh ship it on friday", "So I think we should ship it on Friday."),
            ("we need twenty five of them by three pm", "We need 25 of them by 3 PM."),
            ("their going home", "They're going home."),
            ("i seen him yesterday at the office", "I saw him yesterday at the office."),
            ("every one of the servers are down", "Everyone of the servers is down."),
            ("what a great day", "What a great day!"),
            ("when you get back call me", "When you get back, call me."),
            ("teh quikc brown fox jumps", "The quick brown fox jumps."),
            ("yes", "Yes."),
            ("do not send it tomorow", "Do not send it tomorrow."),
            ("is that a yes or no", "Is that a yes or no?"),
            ("내일 회의 는 세시 에 시작 합니다", "내일 회의는 세 시에 시작합니다."),
            ("왜 안 돼", "왜 안 돼?")
        ] {
            XCTAssertTrue(isAccepted(cleaned, for: spoken), cleaned)
        }
    }

    /// Rewriting is what the user asked a transform for.
    func testATransformMayReword() {
        XCTAssertTrue(isAccepted(
            "Kindly forward the quarterly figures.", for: "hey send me those numbers please",
            providerID: "apple.transform.proofread"
        ))
    }

    func testUnspacedScriptIsMeasuredInCharacters() {
        let spoken = "えーと明日の会議は午後三時に始まりますので資料を準備してください"
        XCTAssertTrue(isAccepted("明日の会議は午後3時に始まりますので、資料を準備してください。", for: spoken))
        XCTAssertTrue(isAccepted("今日は会議です。", for: "きょうはかいぎです"), "Kana written as kanji is a cleanup")
        XCTAssertFalse(isAccepted("明日の会議", for: spoken), "Most of the sentence is gone")
        let reply = spoken + "承知しました。資料の準備を進めておきますので、他に必要なものがあればお知らせください。"
        XCTAssertFalse(isAccepted(reply, for: spoken), "The model added a reply")
    }

    // MARK: - Silence

    func testABlankTranscriptIsNeverSentToAModel() async {
        for text in ["", " \n "] {
            let final = await CorrectionPipeline.execute(
                rawTranscript: raw(text),
                corrector: StubCorrector(behavior: .returns("Please share the transcript.")),
                policy: CorrectionPolicy(),
                vocabulary: VocabularySnapshot(),
                deadline: Date().addingTimeInterval(60),
                privacyRoute: .onDeviceOnly,
                sessionID: VoiceSessionID(),
                generation: SessionGeneration(rawValue: 1),
                validator: { candidate, _, _, _ in
                    XCTFail("The model was asked and said \(candidate.text)")
                    return .accepted(metrics: [:])
                }
            )
            XCTAssertEqual(final.text, text)
        }
        XCTAssertFalse(isAccepted("Please share the transcript.", for: " "))
    }

    // MARK: - Fixed rules

    func testMarkersThatOpenAClauseKeepTheWordBeforeThem() async throws {
        for text in [
            "I can't make it, sorry.",
            "Thanks, sorry for the delay.",
            "I can't today, sorry to bother you.",
            "I missed it, sorry guys.",
            "I can't come, sorry, I'm ill.",
            "It is late, I mean it.",
            "She left early, I mean, she was tired.",
            "Forget the first draft, scratch that."
        ] {
            let result = try await correct(text)
            let opening = text.prefix(while: { $0 != "," })
            XCTAssertTrue(result.hasPrefix(opening), "\(text) became \(result)")
        }
    }

    func testRealRetractionsStillApply() async throws {
        let sorry = try await correct("the meeting is on Tuesday, sorry, Thursday")
        XCTAssertFalse(sorry.contains("Tuesday"))
        XCTAssertTrue(sorry.contains("Thursday"))
        let scratch = try await correct("send it to Bob, scratch that, Alice")
        XCTAssertFalse(scratch.contains("Bob"))
        let noWait = try await correct("we need ten, no wait eleven")
        XCTAssertFalse(noWait.contains("ten,"))
        XCTAssertTrue(noWait.contains("eleven"))
        let oneComma = try await correct("let's meet Tuesday, I mean Thursday")
        XCTAssertTrue(oneComma.hasPrefix("Let's meet Thursday"), oneComma)
        let sorryOneComma = try await correct("meet on Tuesday, sorry Thursday")
        XCTAssertTrue(sorryOneComma.hasPrefix("Meet on Thursday"), sorryOneComma)
    }

    func testPunctuationNamesUsedAsWordsStay() async throws {
        for (text, word) in [
            ("Add a comma after the name", "comma"),
            ("The period of notice is a month", "period"),
            ("In that period of time we grew", "period"),
            ("Put the question mark at the end", "question mark")
        ] {
            let result = try await correct(text)
            XCTAssertTrue(result.contains(word), "\(text) became \(result)")
        }
        let spoken = try await correct("hello world period is it ready question mark")
        XCTAssertFalse(spoken.contains("period"))
        XCTAssertFalse(spoken.contains("question mark"))
        let nextSentence = try await correct("I finished the report period of course we can talk")
        XCTAssertTrue(nextSentence.hasPrefix("I finished the report."), nextSentence)
        let option = try await correct("we chose option A period")
        XCTAssertEqual(option, "We chose option A.")
    }

    func testHesitationSoundsInsideWordsStay() async throws {
        for text in ["음악을 들었어요", "다음 회의는 언제예요", "처음 뵙겠습니다", "The gap is 10 mm wide", "Uh-huh, that works"] {
            let result = try await correct(text)
            XCTAssertTrue(result.hasPrefix(text), "\(text) became \(result)")
        }
        let korean = try await correct("음, 내일 만나요")
        XCTAssertFalse(korean.contains("음"))
        let english = try await correct("we should um ship it uh today")
        XCTAssertTrue(english.hasPrefix("We should ship it today"), english)
        let time = try await correct("Meet me at 3 um tomorrow")
        XCTAssertTrue(time.hasPrefix("Meet me at 3 tomorrow"), time)
        let count = try await correct("I bought 2 uh tickets")
        XCTAssertTrue(count.hasPrefix("I bought 2 tickets"), count)
    }

    // MARK: - Sanitizer

    func testDictatedHeadingAndQuotesSurvive() {
        XCTAssertEqual(
            CorrectionOutputSanitizer.sanitize("Result: shipped on time.", original: "result colon shipped on time"),
            "Result: shipped on time."
        )
        XCTAssertEqual(
            CorrectionOutputSanitizer.sanitize("\"Ship it.\"", original: "open quote ship it close quote"),
            "\"Ship it.\""
        )
        XCTAssertEqual(
            CorrectionOutputSanitizer.sanitize("\"Ship it.\"", original: "\"ship it\""), "\"Ship it.\""
        )
    }

    func testModelLabelAndWrapperStillGo() {
        XCTAssertEqual(
            CorrectionOutputSanitizer.sanitize(
                "Result: The result of testing was positive.", original: "result of testing was positive"
            ),
            "The result of testing was positive."
        )
        XCTAssertEqual(
            CorrectionOutputSanitizer.sanitize("\"Quote the release notes.\"", original: "quote the release notes"),
            "Quote the release notes."
        )
        XCTAssertEqual(
            CorrectionOutputSanitizer.sanitize("\"Hello.\"", original: "quote hello close quote"), "\"Hello.\""
        )
        XCTAssertEqual(
            CorrectionOutputSanitizer.sanitize("Result: Shipped on time.", original: "shipped on time"),
            "Shipped on time."
        )
        XCTAssertEqual(
            CorrectionOutputSanitizer.sanitize("Result: Result shipped.", original: "result shipped"),
            "Result shipped."
        )
        XCTAssertEqual(CorrectionOutputSanitizer.sanitize("\"Ship it.\"", original: "ship it"), "Ship it.")
    }

    // MARK: - Chunks

    func testRejoinedChunksKeepNumbersAndUnspacedText() {
        typealias Corrector = FoundationLanguageModelCorrector
        let english = String(repeating: "Upgrade to v2.1.0 at 3.5 percent on example.com today. ", count: 40)
            .trimmingCharacters(in: .whitespaces)
        let chunks = Corrector.chunk(english, budgetTokens: 64)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertEqual(Corrector.joined(chunks), english)

        let japanese = String(repeating: "明日の会議は三時です。資料を送りますか？", count: 40)
        let pieces = Corrector.chunk(japanese, budgetTokens: 64)
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertEqual(Corrector.joined(pieces), japanese)
        XCTAssertEqual(Corrector.joined(["안녕하세요.", "반갑습니다."]), "안녕하세요. 반갑습니다.")
        XCTAssertEqual(Corrector.joined(["", "One.", "Two."]), "One. Two.")
    }
}
