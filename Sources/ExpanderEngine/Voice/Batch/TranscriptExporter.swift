import Foundation

/// Supported export formats for completed batch transcripts.
public enum TranscriptExportFormat: String, CaseIterable, Sendable, Equatable {
    case txt
    case srt
    case vtt
    case md

    public var fileExtension: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .txt: return ".txt"
        case .srt: return ".srt"
        case .vtt: return ".vtt"
        case .md: return ".md"
        }
    }

    public var utTypeIdentifier: String {
        switch self {
        case .txt: return "public.plain-text"
        case .srt: return "public.srt"
        case .vtt: return "org.w3.webvtt"
        case .md: return "net.daringfireball.markdown"
        }
    }
}

/// Formats timestamped `SpeechSegment` arrays as Plain Text (`.txt`), SubRip (`.srt`),
/// WebVTT (`.vtt`), or Markdown (`.md`) and writes them atomically to disk.
public enum TranscriptExporter {

    /// Exports `segments` into the requested `format`.
    public static func export(
        segments: [SpeechSegment],
        format: TranscriptExportFormat,
        title: String? = nil
    ) -> String {
        let normalized = normalizedSegments(from: segments)

        switch format {
        case .txt:
            return exportPlainText(normalized)
        case .srt:
            return exportSRT(normalized)
        case .vtt:
            return exportVTT(normalized)
        case .md:
            return exportMarkdown(normalized, title: title)
        }
    }

    /// Exports `segments` and writes the UTF-8 output atomically to `url`.
    public static func write(
        segments: [SpeechSegment],
        format: TranscriptExportFormat,
        title: String? = nil,
        to url: URL
    ) throws {
        let content = export(segments: segments, format: format, title: title)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Formats a timestamp for UI rows and Markdown (`MM:SS`, or `HH:MM:SS` at >= 1 hour).
    public static func formatClockTimestamp(_ seconds: Double) -> String {
        let clamped = clampedSeconds(seconds)
        let totalSeconds = Int(floor(clamped))
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let secs = totalSeconds % 60
        if hours > 0 {
            return String(format: "%02d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    /// Formats a timestamp in SubRip notation (`HH:MM:SS,mmm`).
    public static func formatSRTTimestamp(_ seconds: Double) -> String {
        formatSubtitleTimestamp(seconds, millisecondSeparator: ",")
    }

    /// Formats a timestamp in WebVTT notation (`HH:MM:SS.mmm`).
    public static func formatVTTTimestamp(_ seconds: Double) -> String {
        formatSubtitleTimestamp(seconds, millisecondSeparator: ".")
    }

    // MARK: - Private Formatters

    private struct NormalizedCue {
        let startSeconds: Double
        let endSeconds: Double
        let text: String
    }

    private static func normalizedSegments(from segments: [SpeechSegment]) -> [NormalizedCue] {
        let nonEmpty = segments.compactMap { segment -> (start: Double, duration: Double, text: String)? in
            let cleaned = segment.text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            let start = clampedSeconds(segment.startSeconds)
            let duration = (segment.durationSeconds.isFinite && segment.durationSeconds > 0)
                ? segment.durationSeconds
                : 0
            return (start, duration, cleaned)
        }

        guard !nonEmpty.isEmpty else { return [] }

        var cues: [NormalizedCue] = []
        cues.reserveCapacity(nonEmpty.count)

        for index in nonEmpty.indices {
            let current = nonEmpty[index]
            let nextStart: Double? = (index + 1 < nonEmpty.count) ? nonEmpty[index + 1].start : nil

            let computedEnd: Double
            if current.duration > 0 {
                let rawEnd = current.start + current.duration
                if let nextStart, nextStart > current.start {
                    computedEnd = min(rawEnd, nextStart)
                } else {
                    computedEnd = rawEnd
                }
            } else if let nextStart, nextStart > current.start {
                computedEnd = nextStart
            } else {
                computedEnd = current.start + 2.0
            }

            let safeEnd = max(current.start + 0.001, computedEnd)
            cues.append(
                NormalizedCue(
                    startSeconds: current.start,
                    endSeconds: safeEnd,
                    text: current.text
                )
            )
        }

        return cues
    }

    private static func exportPlainText(_ cues: [NormalizedCue]) -> String {
        cues.map(\.text).joined(separator: "\n\n")
    }

    private static func exportSRT(_ cues: [NormalizedCue]) -> String {
        guard !cues.isEmpty else { return "" }
        return cues.enumerated().map { index, cue in
            let start = formatSRTTimestamp(cue.startSeconds)
            let end = formatSRTTimestamp(cue.endSeconds)
            return "\(index + 1)\n\(start) --> \(end)\n\(cue.text)"
        }.joined(separator: "\n\n") + "\n"
    }

    private static func exportVTT(_ cues: [NormalizedCue]) -> String {
        guard !cues.isEmpty else { return "WEBVTT\n" }
        let body = cues.map { cue in
            let start = formatVTTTimestamp(cue.startSeconds)
            let end = formatVTTTimestamp(cue.endSeconds)
            return "\(start) --> \(end)\n\(cue.text)"
        }.joined(separator: "\n\n")
        return "WEBVTT\n\n\(body)\n"
    }

    private static func exportMarkdown(_ cues: [NormalizedCue], title: String?) -> String {
        var lines: [String] = []
        if let title {
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedTitle.isEmpty {
                lines.append("# \(trimmedTitle)")
            }
        }
        for cue in cues {
            let stamp = formatClockTimestamp(cue.startSeconds)
            lines.append("**[\(stamp)]** \(cue.text)")
        }
        guard !lines.isEmpty else { return "" }
        return lines.joined(separator: "\n\n") + "\n"
    }

    private static func formatSubtitleTimestamp(
        _ seconds: Double,
        millisecondSeparator: String
    ) -> String {
        let clamped = clampedSeconds(seconds)
        let totalMilliseconds = Int((clamped * 1_000.0).rounded())
        let hours = totalMilliseconds / 3_600_000
        let minutes = (totalMilliseconds % 3_600_000) / 60_000
        let secs = (totalMilliseconds % 60_000) / 1_000
        let millis = totalMilliseconds % 1_000
        return String(
            format: "%02d:%02d:%02d%@%03d",
            hours,
            minutes,
            secs,
            millisecondSeparator,
            millis
        )
    }

    private static func clampedSeconds(_ seconds: Double) -> Double {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return seconds
    }
}
