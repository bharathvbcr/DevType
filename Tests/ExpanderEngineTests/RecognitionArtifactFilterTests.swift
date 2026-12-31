import XCTest
@testable import ExpanderEngine

final class RecognitionArtifactFilterTests: XCTestCase {
    private typealias Filter = RecognitionArtifactFilter

    private let silent = Filter.AudioEvidence(isSilent: true, durationSeconds: 3)
    private let voiced = Filter.AudioEvidence(isSilent: false, durationSeconds: 3)

    private func isArtifact(
        _ text: String, terms: [String] = [], _ audio: RecognitionArtifactFilter.AudioEvidence
    ) -> Bool {
        Filter.isSilenceArtifact(text, promptTerms: terms, audio: audio)
    }

    // MARK: - Audio

    func testOneSyllableOfQuietSpeechIsNotSilence() {
        var samples = [Float](repeating: 0.0_005, count: 48_000)
        XCTAssertTrue(Filter.AudioEvidence.measure(samples: samples).isSilent)
        for index in 32_000..<35_200 { samples[index] = index.isMultiple(of: 2) ? 0.01 : -0.01 }
        let evidence = Filter.AudioEvidence.measure(samples: samples)
        XCTAssertFalse(evidence.isSilent)
        XCTAssertEqual(evidence.durationSeconds, 3, accuracy: 0.001)
    }

    func testWAVMeasurementSkipsTheHeaderAndMatchesTheSamples() {
        func wav(_ sample: Int16) -> Data {
            var data = Data(repeating: 0xFF, count: 44)
            for _ in 0..<16_000 { withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) } }
            return data
        }
        XCTAssertEqual(
            Filter.AudioEvidence.measure(wav: wav(5)), .init(isSilent: true, durationSeconds: 1)
        )
        XCTAssertEqual(
            Filter.AudioEvidence.measure(wav: wav(-2_000)), .init(isSilent: false, durationSeconds: 1)
        )
    }

    /// No audio to judge is no evidence, and the words stand.
    func testMissingAudioIsNotSilence() {
        XCTAssertFalse(Filter.AudioEvidence.measure(samples: []).isSilent)
        XCTAssertFalse(Filter.AudioEvidence.measure(wav: Data([1, 2, 3])).isSilent)
        XCTAssertFalse(isArtifact("DevType, SwiftPM", terms: ["DevType", "SwiftPM"], .measure(samples: [])))
    }

    // MARK: - Silence

    func testSilenceSignOffsAreDroppedOnlyWhenNothingWasSaid() {
        for text in ["Thank you.", " you", "Thanks for watching!", "Thank you. Bye.", "ご視聴ありがとうございました",
                     "시청해주셔서 감사합니다.", "Subtitles by the Amara.org community"] {
            XCTAssertTrue(isArtifact(text, silent), text)
            XCTAssertFalse(isArtifact(text, voiced), "Someone who said it must get it: \(text)")
        }
    }

    func testOtherWordsSurviveAQuietRecording() {
        for text in ["Thank you for the report.", "Ship the build tonight.", "Okay, let's start."] {
            XCTAssertFalse(isArtifact(text, terms: ["DevType"], silent), text)
        }
    }

    // MARK: - Vocabulary prompt

    func testVocabularyPromptReadBackIsDropped() {
        let terms = ["DevType", "SwiftPM", "Kubernetes", "PostgreSQL", "Anthropic", "Grafana"]
        XCTAssertTrue(isArtifact("DevType, SwiftPM, Kubernetes", terms: terms, silent))
        let everything = terms.joined(separator: ", ")
        XCTAssertTrue(isArtifact(everything, terms: terms, .init(isSilent: false, durationSeconds: 1)))
    }

    func testSpokenVocabularyIsKept() {
        let terms = ["DevType", "SwiftPM", "Kubernetes"]
        XCTAssertFalse(isArtifact("Kubernetes", terms: terms, .init(isSilent: false, durationSeconds: 0.2)))
        XCTAssertFalse(isArtifact("DevType, SwiftPM, Kubernetes", terms: terms, voiced))
        XCTAssertFalse(isArtifact("Install SwiftPM and Kubernetes", terms: terms, silent))
    }

    // MARK: - Markers and lines

    func testServerSegmentsBecomeOneLineWithoutMarkers() {
        XCTAssertEqual(Filter.joinedLines(" Ship the build\n tonight.\n"), "Ship the build tonight.")
        XCTAssertEqual(Filter.joinedLines("[BLANK_AUDIO]\n Hello.\n [MUSIC]"), "Hello.")
        XCTAssertEqual(Filter.joinedLines("[BLANK_AUDIO]"), "")
        XCTAssertEqual(Filter.joinedLines("明日は会議です。\n資料を送ります。"), "明日は会議です。資料を送ります。")
        XCTAssertEqual(Filter.joinedLines("ok"), "ok")
    }

    func testOnlyKnownBracketedSoundsAreMarkers() {
        for text in ["[BLANK_AUDIO]", "(silence)", "[ Silence ]", "*music*", "♪ music ♪", "(음악)"] {
            XCTAssertTrue(Filter.isMarker(text), text)
        }
        for text in ["music", "[TODO]", "(see the music folder)", "[x]", "Silence.", "()"] {
            XCTAssertFalse(Filter.isMarker(text), text)
        }
    }

    // MARK: - Steering prompt

    func testSteeringPromptReadBackIsNotATranscript() {
        let prompt = TranscriptionSteeringPrompt.build(
            vocabulary: ["dev type": "DevType"], tone: .neutral, verbatim: false
        )
        XCTAssertTrue(Filter.isPromptReadback(prompt, prompt: prompt))
        XCTAssertFalse(Filter.isPromptReadback("Ship DevType tonight.", prompt: prompt))
        XCTAssertFalse(Filter.isPromptReadback("Transcribe the audio from Monday, please.", prompt: prompt))
        XCTAssertFalse(Filter.isPromptReadback("", prompt: prompt))
        let speech = String(repeating: "Then I told the team what the prompt says. ", count: 40)
        XCTAssertFalse(Filter.isPromptReadback(speech + prompt, prompt: prompt), "Real speech must survive")
    }
}
