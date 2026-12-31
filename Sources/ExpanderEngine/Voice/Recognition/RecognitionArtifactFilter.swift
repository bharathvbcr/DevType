import Foundation

/// Recognizes transcripts the model made up instead of hearing.
///
/// Given silence, Whisper writes a caption-corpus sign-off, a "[BLANK_AUDIO]" marker, or the
/// vocabulary prompt it was primed with, and a general-purpose model writes its instructions.
/// The words themselves are ordinary ("Thank you."), so apart from the markers nothing here is
/// decided on the text alone: the audio has to rule the words out too.
enum RecognitionArtifactFilter {

    /// What the captured audio could have contained.
    struct AudioEvidence: Equatable {
        let isSilent: Bool
        let durationSeconds: Double

        static func measure(samples: [Float]) -> AudioEvidence {
            AudioEvidence(
                isSilent: !samples.isEmpty && isSilent(count: samples.count) { samples[$0] },
                durationSeconds: Double(samples.count) / sampleRate
            )
        }

        /// `wav` is the 16 kHz mono 16-bit container `WhisperAudioPayload` builds.
        static func measure(wav: Data) -> AudioEvidence {
            let headerBytes = 44
            let count = max(0, wav.count - headerBytes) / MemoryLayout<Int16>.size
            let silent = wav.withUnsafeBytes { bytes in
                isSilent(count: count) { index in
                    let raw = bytes.loadUnaligned(
                        fromByteOffset: headerBytes + index * MemoryLayout<Int16>.size, as: Int16.self
                    )
                    return Float(Int16(littleEndian: raw)) / 32_768
                }
            }
            return AudioEvidence(isSilent: count > 0 && silent, durationSeconds: Double(count) / sampleRate)
        }

        private static let sampleRate = 16_000.0
        /// 200 ms, about one syllable.
        private static let windowSamples = 3_200
        /// About -48 dBFS. Quiet speech into a laptop microphone peaks well above this.
        private static let speechFloor: Float = 0.004

        /// Whether no window is loud enough to hold a syllable. Stops at the first that is, so
        /// ordinary speech costs a fraction of the recording.
        private static func isSilent(count: Int, sample: (Int) -> Float) -> Bool {
            var start = 0
            while start < count {
                let end = min(start + windowSamples, count)
                var energy: Float = 0
                for index in start..<end {
                    let value = sample(index)
                    energy += value * value
                }
                if (energy / Float(end - start)).squareRoot() >= speechFloor { return false }
                start = end
            }
            return true
        }
    }

    // MARK: - Markers

    private static let markerNames: Set<String> = [
        "blankaudio", "blank audio", "silence", "no speech", "no audio", "inaudible", "music",
        "music playing", "applause", "laughter", "typing", "keyboard clicking", "clicking",
        "background noise", "noise", "static", "音楽", "拍手", "無音", "음악", "박수", "무음"
    ]
    private static let markerBrackets: [Character: Character] = [
        "[": "]", "(": ")", "（": "）", "【": "】", "*": "*", "♪": "♪"
    ]

    /// A bracketed sound description such as "[BLANK_AUDIO]" and nothing else.
    static func isMarker(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3, let first = trimmed.first,
              markerBrackets[first] == trimmed.last else { return false }
        return markerNames.contains(AIPromptEcho.normalized(trimmed))
    }

    // MARK: - Whisper

    /// Removes marker lines and joins the rest. The server ends every segment with a newline,
    /// which is where the audio was cut and not a line break the speaker asked for.
    static func joinedLines(_ text: String) -> String {
        FoundationLanguageModelCorrector.joined(
            text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !isMarker($0) }
        )
    }

    private static let silencePhrases: Set<String> = [
        "you", "thank you", "thanks", "bye", "bye bye", "okay", "thank you very much",
        "thank you for watching", "thanks for watching", "thank you so much for watching",
        "please subscribe", "please subscribe to my channel", "see you next time",
        "subtitles by the amaraorg community", "subtitles by amaraorg",
        "untertitel der amaraorg community", "字幕由amaraorg社区提供", "谢谢观看",
        "ご視聴ありがとうございました", "ありがとうございました", "おやすみなさい",
        "시청해주셔서 감사합니다", "시청해 주셔서 감사합니다", "감사합니다", "продолжение следует"
    ]

    /// Whether `text` is something Whisper says when there is nothing to hear.
    static func isSilenceArtifact(_ text: String, promptTerms: [String], audio: AudioEvidence) -> Bool {
        let spoken = AIPromptEcho.normalized(text)
        guard !spoken.isEmpty else { return false }

        let terms = promptTerms.map(AIPromptEcho.normalized).filter { !$0.isEmpty }
        if " \(terms.joined(separator: " ")) ".contains(" \(spoken) ") {
            if audio.isSilent { return true }
            // Several dictionary terms, in the prompt's order, faster than anyone can say them.
            let quoted = terms.filter { " \(spoken) ".contains(" \($0) ") }
            if quoted.count >= 2, audio.durationSeconds > 0,
               Double(spoken.count) > audio.durationSeconds * maximumCharactersPerSecond {
                return true
            }
        }
        guard audio.isSilent else { return false }
        if silencePhrases.contains(spoken) { return true }
        let sentences = text.split { ".!?。！？\n".contains($0) }
            .map { AIPromptEcho.normalized(String($0)) }
            .filter { !$0.isEmpty }
        return !sentences.isEmpty && sentences.allSatisfy(silencePhrases.contains)
    }

    /// Fast speech is about 20 characters a second.
    private static let maximumCharactersPerSecond = 35.0

    // MARK: - Prompted models

    /// Whether a transcript is the steering prompt read back. One clause alone can be someone
    /// dictating a prompt of their own, so at least two have to match and account for all of it.
    static func isPromptReadback(_ text: String, prompt: String) -> Bool {
        let phrases = AIPromptEcho.phrases(framing: prompt)
        let quoted = phrases.filter { AIPromptEcho.contaminated(output: text, input: "", phrases: [$0]) }
        guard quoted.count >= 2 else { return false }
        let remainder = AIPromptEcho.stripped(text, input: "", phrases: phrases)
        return AIPromptEcho.normalized(remainder).count * 10 < AIPromptEcho.normalized(text).count
    }
}
