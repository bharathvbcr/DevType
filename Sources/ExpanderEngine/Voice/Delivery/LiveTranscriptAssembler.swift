import Foundation

/// Turns a stream of `SpeechSegment`s into the cumulative transcript that should be on
/// screen right now.
///
/// Split out of `VoiceInsertionService` so the bookkeeping can be tested on its own: the
/// service also injects into the user's document, which a test cannot exercise. What
/// remains here is a pure function of the segments received so far, and it is where the
/// recognizer's messier behaviours are absorbed:
///
/// - a segment is revised many times before it finalizes (`revision` increases),
/// - revisions can arrive out of order, and an older one must not overwrite a newer one,
/// - a finalized segment can be re-sent, and must not be appended twice,
/// - an utterance can finalize empty (silence at an endpoint) and must not become a gap.
public struct LiveTranscriptAssembler: Sendable, Equatable {

    /// Guards against an unbounded session; past this, further new segments are ignored
    /// rather than growing the transcript without limit.
    public static let maxSegments = 512

    private struct Entry: Equatable {
        var text: String
        var revision: UInt64
        var isFinal: Bool
    }

    /// Finalized and in-flight segments, in arrival order.
    private var entries: [(id: String, entry: Entry)] = []
    private var indexByID: [String: Int] = [:]
    private var totalTextBytes = 0
    private var settledEntryCount = 0

    /// Derived from `entries`, maintained incrementally per mutation. The recognizer reads
    /// these several times per partial, and each read used to join every segment again.
    /// Kept in separate buffers so mutating the trailing volatile partial in `cachedCumulative`
    /// never triggers a copy-on-write copy of `cachedSettled`.
    private var cachedSettled = ""
    private var cachedCumulative = ""

    /// How many times the derived text was rebuilt. A test seam: it must grow by one per
    /// changed segment and never on a read.
    private(set) var rebuildCount = 0

    private enum Mutation {
        case none
        case trailingActiveUpdated
        case settledTailExtended
        case settledEntryEdited
    }

    public init() {}

    public static func == (lhs: LiveTranscriptAssembler, rhs: LiveTranscriptAssembler) -> Bool {
        lhs.entries.count == rhs.entries.count
            && zip(lhs.entries, rhs.entries).allSatisfy { $0.id == $1.id && $0.entry == $1.entry }
    }

    /// Ingests one segment. Returns `true` when it changed the transcript.
    @discardableResult
    public mutating func ingest(_ segment: SpeechSegment) -> Bool {
        let mutation = apply(segment)
        guard mutation != .none else { return false }
        rebuild(for: mutation)
        return true
    }

    private mutating func apply(_ segment: SpeechSegment) -> Mutation {
        guard segment.validatedStorageBytes != nil else { return .none }
        let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)

        if let index = indexByID[segment.segmentID] {
            let existing = entries[index].entry

            // A finalized segment is settled; only a later revision of that same
            // finalization may touch it, never a stray volatile update arriving afterwards.
            guard segment.canReplace(revision: existing.revision, finality: existing.isFinal ? .final : .volatile),
                  fitsTextBudget(text, replacing: index) else { return .none }

            let updated = Entry(text: text, revision: segment.revision, isFinal: segment.finality == .final)
            guard updated != existing else { return .none }
            entries[index].entry = updated
            totalTextBytes = totalTextBytes - existing.text.utf8.count + text.utf8.count
            if index < settledEntryCount {
                return .settledEntryEdited
            }
            return updated.isFinal ? .settledTailExtended : .trailingActiveUpdated
        }

        let emptyFinal = text.isEmpty && segment.finality == .final
        guard emptyFinal || entries.count < Self.maxSegments,
              fitsTextBudget(text, replacing: nil) else { return .none }

        // A new segment id means the recognizer moved on, so everything before it is
        // settled — whether or not it ever reported `isFinal`.
        //
        // This is the invariant the whole design rests on, and it must not be conditional
        // on the recognizer's cooperation. `SFSpeechRecognizer` fed from an audio buffer
        // generally reports `isFinal` only after `endAudio()`; a mid-stream pause just ends
        // the task. Waiting for a flag that never arrives left every utterance volatile and
        // erasable, which is exactly how a pause came to wipe earlier text.
        var sealed = false
        var cursor = entries.count - 1
        while cursor >= 0, !entries[cursor].entry.isFinal {
            entries[cursor].entry.isFinal = true
            sealed = true
            cursor -= 1
        }

        // An utterance that finalizes with no speech carries no text; recording it would
        // add an empty slot that shows up as a doubled separator.
        if emptyFinal { return sealed ? .settledTailExtended : .none }

        indexByID[segment.segmentID] = entries.count
        entries.append((
            id: segment.segmentID,
            entry: Entry(text: text, revision: segment.revision, isFinal: segment.finality == .final)
        ))
        totalTextBytes += text.utf8.count
        return (sealed || segment.finality == .final) ? .settledTailExtended : .trailingActiveUpdated
    }

    private func fitsTextBudget(_ text: String, replacing index: Int?) -> Bool {
        let replacedBytes = index.map { entries[$0].entry.text.utf8.count } ?? 0
        let otherBytes = totalTextBytes - replacedBytes
        return text.utf8.count <= SpeechSegment.maximumTranscriptBytes - otherBytes
    }

    /// Everything the recognizer has settled: all segments except a trailing one that is
    /// still being revised. This is the text the commit barrier may safely be advanced to.
    public var settledText: String { cachedSettled }

    /// The utterance still being revised, if any.
    public var activeText: String {
        guard let last = entries.last, !last.entry.isFinal else { return "" }
        return last.entry.text
    }

    /// The full transcript implied by everything received so far.
    ///
    /// Every segment contributes. An earlier version only counted segments explicitly
    /// marked final plus the trailing one, so an utterance that was superseded without ever
    /// being finalised vanished from the transcript — and the reconciler, seeing the text
    /// shrink, erased it from the document.
    public var cumulativeText: String { cachedCumulative }

    private var currentSettledCount: Int {
        entries.last?.entry.isFinal == true ? entries.count : max(0, entries.count - 1)
    }

    private mutating func truncateCumulative(toUTF8Count count: Int) {
        if count == 0 {
            cachedCumulative.removeAll(keepingCapacity: true)
            return
        }
        guard count < cachedCumulative.utf8.count else { return }
        let cutoff = cachedCumulative.utf8.index(cachedCumulative.utf8.startIndex, offsetBy: count)
        cachedCumulative.removeSubrange(cutoff..<cachedCumulative.endIndex)
    }

    /// Updates `cachedSettled` and `cachedCumulative` incrementally for trailing updates and
    /// newly settled tails, falling back to a full settled-prefix rebuild only when an
    /// already-settled entry is revised. Entry text is stored trimmed, so this matches
    /// `combineUtterances` without trimming again.
    private mutating func rebuild(for mutation: Mutation) {
        rebuildCount &+= 1
        switch mutation {
        case .none:
            return
        case .trailingActiveUpdated:
            truncateCumulative(toUTF8Count: cachedSettled.utf8.count)
            VoiceTranscriptReconciler.appendSegment(&cachedCumulative, next: activeText)
        case .settledTailExtended:
            let newSettledCount = currentSettledCount
            truncateCumulative(toUTF8Count: cachedSettled.utf8.count)
            for index in settledEntryCount..<newSettledCount {
                let text = entries[index].entry.text
                VoiceTranscriptReconciler.appendSegment(&cachedSettled, next: text)
                VoiceTranscriptReconciler.appendSegment(&cachedCumulative, next: text)
            }
            settledEntryCount = newSettledCount
            VoiceTranscriptReconciler.appendSegment(&cachedCumulative, next: activeText)
        case .settledEntryEdited:
            let newSettledCount = currentSettledCount
            let active = activeText
            cachedSettled.removeAll(keepingCapacity: true)
            cachedSettled.reserveCapacity(max(0, totalTextBytes - active.utf8.count) + newSettledCount)
            for index in 0..<newSettledCount {
                VoiceTranscriptReconciler.appendSegment(&cachedSettled, next: entries[index].entry.text)
            }
            settledEntryCount = newSettledCount
            cachedCumulative.removeAll(keepingCapacity: true)
            cachedCumulative.reserveCapacity(cachedSettled.utf8.count + active.utf8.count + 1)
            cachedCumulative.append(contentsOf: cachedSettled)
            VoiceTranscriptReconciler.appendSegment(&cachedCumulative, next: active)
        }
    }

    /// Whether the most recent segment sealed an utterance, meaning the caller should
    /// advance the commit barrier.
    public var lastSegmentWasFinal: Bool {
        entries.last?.entry.isFinal ?? false
    }

    public var segmentCount: Int { entries.count }

    public mutating func reset() {
        entries.removeAll()
        indexByID.removeAll()
        totalTextBytes = 0
        settledEntryCount = 0
        cachedSettled = ""
        cachedCumulative = ""
    }
}
