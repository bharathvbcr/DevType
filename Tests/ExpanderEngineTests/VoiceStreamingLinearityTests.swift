import AppKit
import XCTest
@testable import ExpanderEngine

/// The per-partial cost of live dictation must grow linearly with the transcript.
///
/// Every recognizer partial used to rebuild the settled, active and cumulative transcript
/// several times, each build copying the whole prefix once per segment. These tests pin the
/// shape (one rebuild per changed segment, none per read, linear join) and that the cached
/// text still equals the reference join for hostile inputs.
final class VoiceStreamingLinearityTests: XCTestCase {

    private func segment(_ id: String, _ revision: UInt64, _ text: String,
                         _ finality: Finality = .volatile) -> SpeechSegment {
        SpeechSegment(segmentID: id, revision: revision, text: text, finality: finality)
    }

    /// The straightforward definition the assembler's cached text must equal.
    private func referenceCumulative(_ texts: [String], active: String) -> String {
        VoiceTranscriptReconciler.combineUtterances(committed: texts, activePartial: active)
    }

    // MARK: - Assembler caching

    func testEmptyAssemblerHasEmptyTranscripts() {
        var assembler = LiveTranscriptAssembler()
        XCTAssertEqual(assembler.cumulativeText, "")
        XCTAssertEqual(assembler.settledText, "")
        XCTAssertEqual(assembler.activeText, "")
        let blank = assembler.ingest(segment("a", 1, "   "))
        XCTAssertTrue(blank)
        XCTAssertEqual(assembler.activeText, "")
        XCTAssertEqual(assembler.cumulativeText, "")
    }

    func testReadsNeverRebuildAndEachChangedSegmentRebuildsOnce() {
        var assembler = LiveTranscriptAssembler()
        let first = assembler.ingest(segment("a", 1, "hello"))
        XCTAssertTrue(first)
        XCTAssertEqual(assembler.rebuildCount, 1)
        for _ in 0..<50 {
            _ = assembler.cumulativeText
            _ = assembler.settledText
            _ = assembler.activeText
        }
        XCTAssertEqual(assembler.rebuildCount, 1, "Reading the transcript must not rebuild it")

        let second = assembler.ingest(segment("a", 2, "hello world"))
        XCTAssertTrue(second)
        XCTAssertEqual(assembler.rebuildCount, 2)
    }

    func testIgnoredSegmentsDoNotRebuild() {
        var assembler = LiveTranscriptAssembler()
        _ = assembler.ingest(segment("a", 5, "newer"))
        let before = assembler.rebuildCount
        let stale = assembler.ingest(segment("a", 3, "older"))
        let duplicate = assembler.ingest(segment("a", 5, "newer"))
        XCTAssertFalse(stale, "Out-of-order revision is ignored")
        XCTAssertFalse(duplicate, "Duplicate revision is ignored")
        XCTAssertEqual(assembler.rebuildCount, before)
        XCTAssertEqual(assembler.cumulativeText, "newer")
    }

    func testCachedTextMatchesReferenceAcrossUnicodeAndSealing() {
        let utterances = ["こんにちは世界", "👨‍👩‍👧‍👦 family", "e\u{301}clair", "🇯🇵🇺🇸 flags", "العربية", "plain"]
        var assembler = LiveTranscriptAssembler()
        var finals: [String] = []
        for (index, text) in utterances.enumerated() {
            let id = "u\(index)"
            _ = assembler.ingest(segment(id, 1, String(text.prefix(3))))
            XCTAssertEqual(assembler.cumulativeText, referenceCumulative(finals, active: String(text.prefix(3))))
            _ = assembler.ingest(segment(id, 2, text))
            XCTAssertEqual(assembler.activeText, text)
            XCTAssertEqual(assembler.settledText, referenceCumulative(finals, active: ""))
            XCTAssertEqual(assembler.cumulativeText, referenceCumulative(finals, active: text))
            if index.isMultiple(of: 2) {
                _ = assembler.ingest(segment(id, 3, text, .final))
                finals.append(text)
                XCTAssertEqual(assembler.settledText, referenceCumulative(finals, active: ""))
                XCTAssertEqual(assembler.cumulativeText, assembler.settledText)
            } else {
                finals.append(text)   // sealed implicitly by the next segment id
            }
        }
    }

    func testResetClearsCachedText() {
        var assembler = LiveTranscriptAssembler()
        _ = assembler.ingest(segment("a", 1, "something"))
        assembler.reset()
        XCTAssertEqual(assembler.cumulativeText, "")
        XCTAssertEqual(assembler.settledText, "")
    }

    func testResetAllowsReusingIDsAndResetsByteBudgetAndSettledPrefix() {
        var assembler = LiveTranscriptAssembler()
        XCTAssertTrue(assembler.ingest(segment("a", 5, "old settled", .final)))
        XCTAssertTrue(assembler.ingest(segment("b", 2, "old active")))
        assembler.reset()

        XCTAssertEqual(assembler.settledText, "")
        XCTAssertEqual(assembler.activeText, "")
        XCTAssertEqual(assembler.cumulativeText, "")
        XCTAssertEqual(assembler.segmentCount, 0)
        XCTAssertFalse(assembler.lastSegmentWasFinal)

        // Reusing an older ID at a lower revision proves indexByID and settledEntryCount cleared.
        XCTAssertTrue(assembler.ingest(segment("a", 1, "fresh")))
        XCTAssertEqual(assembler.settledText, "")
        XCTAssertEqual(assembler.activeText, "fresh")
        XCTAssertEqual(assembler.cumulativeText, "fresh")

        XCTAssertTrue(assembler.ingest(segment("b", 1, "done", .final)))
        XCTAssertEqual(assembler.settledText, "fresh done")
        XCTAssertEqual(assembler.activeText, "")
        XCTAssertEqual(assembler.cumulativeText, "fresh done")
        XCTAssertEqual(assembler.segmentCount, 2)

        // Filling the byte budget and resetting must restore full capacity.
        assembler.reset()
        let chunk = String(repeating: "a", count: SpeechSegment.maximumResultBytes)
        let maxChunks = SpeechSegment.maximumTranscriptBytes / SpeechSegment.maximumResultBytes
        for index in 0..<maxChunks {
            XCTAssertTrue(assembler.ingest(segment("c\(index)", 1, chunk, .final)))
        }
        XCTAssertFalse(assembler.ingest(segment("overflow", 1, "x", .final)))

        assembler.reset()
        XCTAssertTrue(assembler.ingest(segment("c0", 1, chunk, .final)))
        XCTAssertEqual(assembler.segmentCount, 1)
    }

    func testSettledEntryEditRebuildsSettledAndCumulativeText() {
        var assembler = LiveTranscriptAssembler()
        XCTAssertTrue(assembler.ingest(segment("s0", 1, "first", .final)))
        XCTAssertTrue(assembler.ingest(segment("s1", 1, "second", .final)))
        XCTAssertTrue(assembler.ingest(segment("s2", 1, "draft")))
        XCTAssertEqual(assembler.settledText, "first second")
        XCTAssertEqual(assembler.activeText, "draft")
        XCTAssertEqual(assembler.cumulativeText, "first second draft")

        // Revise an already-settled earlier segment while a trailing volatile segment is active.
        XCTAssertTrue(assembler.ingest(segment("s0", 2, "FIRST", .final)))
        XCTAssertEqual(assembler.settledText, "FIRST second")
        XCTAssertEqual(assembler.activeText, "draft")
        XCTAssertEqual(assembler.cumulativeText, "FIRST second draft")

        // Subsequent trailing volatile updates must stay decoupled from cachedSettled.
        XCTAssertTrue(assembler.ingest(segment("s2", 2, "drafting")))
        XCTAssertEqual(assembler.settledText, "FIRST second")
        XCTAssertEqual(assembler.activeText, "drafting")
        XCTAssertEqual(assembler.cumulativeText, "FIRST second drafting")

        // Editing a settled segment to empty drops its contribution without leaving doubled spaces.
        XCTAssertTrue(assembler.ingest(segment("s0", 3, "", .final)))
        XCTAssertEqual(assembler.settledText, "second")
        XCTAssertEqual(assembler.cumulativeText, "second drafting")
    }

    func testEmptyThenRecoveredVolatilePartialLeavesNoTrailingSpace() {
        var assembler = LiveTranscriptAssembler()
        XCTAssertTrue(assembler.ingest(segment("s0", 1, "settled", .final)))
        XCTAssertTrue(assembler.ingest(segment("s1", 1, "typing")))
        XCTAssertEqual(assembler.cumulativeText, "settled typing")

        // A volatile partial that trims to empty must truncate cachedCumulative back to cachedSettled.
        XCTAssertTrue(assembler.ingest(segment("s1", 2, "   ")))
        XCTAssertEqual(assembler.settledText, "settled")
        XCTAssertEqual(assembler.activeText, "")
        XCTAssertEqual(assembler.cumulativeText, "settled")

        // Recovering non-empty volatile text must re-insert a single separating space.
        XCTAssertTrue(assembler.ingest(segment("s1", 3, "recovered")))
        XCTAssertEqual(assembler.settledText, "settled")
        XCTAssertEqual(assembler.activeText, "recovered")
        XCTAssertEqual(assembler.cumulativeText, "settled recovered")

        // Clearing again then sealing via an empty final keeps cachedSettled and cachedCumulative clean.
        XCTAssertTrue(assembler.ingest(segment("s1", 4, "")))
        XCTAssertTrue(assembler.ingest(segment("silence", 1, "", .final)))
        XCTAssertEqual(assembler.settledText, "settled")
        XCTAssertEqual(assembler.activeText, "")
        XCTAssertEqual(assembler.cumulativeText, "settled")
        XCTAssertTrue(assembler.lastSegmentWasFinal)
    }

    func testTranscriptByteBudgetEnforcedOnInsertAndReplacement() {
        var assembler = LiveTranscriptAssembler()
        let fullChunk = String(repeating: "a", count: SpeechSegment.maximumResultBytes)
        let maxChunks = SpeechSegment.maximumTranscriptBytes / SpeechSegment.maximumResultBytes
        for index in 0..<maxChunks {
            XCTAssertTrue(assembler.ingest(segment("b\(index)", 1, fullChunk, .final)))
        }
        XCTAssertEqual(assembler.segmentCount, maxChunks)

        // At exact budget, any non-empty new segment is rejected.
        XCTAssertFalse(assembler.ingest(segment("over", 1, "x", .final)))
        XCTAssertEqual(assembler.segmentCount, maxChunks)

        // Replacing an existing segment within the same byte footprint still succeeds.
        let replacement = String(repeating: "b", count: SpeechSegment.maximumResultBytes)
        XCTAssertTrue(assembler.ingest(segment("b\(maxChunks - 1)", 2, replacement, .final)))
        XCTAssertTrue(assembler.settledText.hasSuffix(replacement))

        // Shrinking an existing segment frees budget for exactly the freed bytes.
        let shorter = String(repeating: "c", count: SpeechSegment.maximumResultBytes - 1)
        XCTAssertTrue(assembler.ingest(segment("b\(maxChunks - 1)", 3, shorter, .final)))
        XCTAssertFalse(assembler.ingest(segment("two-bytes", 1, "xy", .final)))
        XCTAssertTrue(assembler.ingest(segment("one-byte", 1, "x", .final)))
        XCTAssertEqual(assembler.segmentCount, maxChunks + 1)
        XCTAssertTrue(assembler.cumulativeText.hasSuffix(" x"))
    }

    func testBoundedStreamAtMaxSegmentsStaysConsistent() {
        var assembler = LiveTranscriptAssembler()
        for index in 0..<(LiveTranscriptAssembler.maxSegments + 20) {
            _ = assembler.ingest(segment("s\(index)", 1, "word\(index)", .final))
        }
        XCTAssertEqual(assembler.segmentCount, LiveTranscriptAssembler.maxSegments)
        let expected = (0..<LiveTranscriptAssembler.maxSegments).map { "word\($0)" }.joined(separator: " ")
        XCTAssertEqual(assembler.cumulativeText, expected)
        XCTAssertEqual(assembler.settledText, expected)
    }

    // MARK: - Linear join

    private func bestOf(_ runs: Int, _ body: () -> Void) -> UInt64 {
        var best = UInt64.max
        for _ in 0..<runs {
            let start = DispatchTime.now().uptimeNanoseconds
            body()
            best = min(best, DispatchTime.now().uptimeNanoseconds - start)
        }
        return best
    }

    /// 512 segments is 8x the work of 64 if the join is linear and 64x if it is quadratic.
    /// The bound sits well between, so noise cannot fail a linear join but a per-segment
    /// copy of the growing prefix cannot pass.
    func testCombineUtterancesGrowsLinearlyWithSegments() {
        func texts(_ count: Int) -> [String] {
            (0..<count).map { _ in String(repeating: "x", count: 2_048) }
        }
        let small = texts(64)
        let large = texts(512)
        var sink = 0
        let tSmall = bestOf(9) { sink &+= VoiceTranscriptReconciler.combineUtterances(committed: small, activePartial: "tail").utf8.count }
        let tLarge = bestOf(9) { sink &+= VoiceTranscriptReconciler.combineUtterances(committed: large, activePartial: "tail").utf8.count }
        XCTAssertGreaterThan(sink, 0)
        let ratio = Double(tLarge) / Double(max(tSmall, 1))
        XCTAssertLessThan(ratio, 24, "8x the segments cost \(ratio)x: join is not linear")
    }

    /// 512 multi-partial segments is 8x the work of 64 when `LiveTranscriptAssembler.ingest(_:)`
    /// maintains its settled prefix incrementally, and ~64x if each partial rebuilds the prefix.
    func testAssemblerIngestGrowsLinearlyWithMultiPartialSegments() {
        func makeStream(segmentCount: Int, revisionsPerSegment: Int = 4) -> [SpeechSegment] {
            var stream: [SpeechSegment] = []
            stream.reserveCapacity(segmentCount * revisionsPerSegment)
            for index in 0..<segmentCount {
                for revision in 1...revisionsPerSegment {
                    let payload = String(repeating: "a", count: 64 * revision)
                    stream.append(segment(
                        "s\(index)",
                        UInt64(revision),
                        payload,
                        revision == revisionsPerSegment ? .final : .volatile
                    ))
                }
            }
            return stream
        }

        let small = makeStream(segmentCount: 64)
        let large = makeStream(segmentCount: 512)
        var sink = 0
        let tSmall = bestOf(7) {
            var assembler = LiveTranscriptAssembler()
            for item in small {
                _ = assembler.ingest(item)
            }
            sink &+= assembler.cumulativeText.utf8.count &+ assembler.rebuildCount
        }
        let tLarge = bestOf(7) {
            var assembler = LiveTranscriptAssembler()
            for item in large {
                _ = assembler.ingest(item)
            }
            sink &+= assembler.cumulativeText.utf8.count &+ assembler.rebuildCount
        }
        XCTAssertGreaterThan(sink, 0)
        let ratio = Double(tLarge) / Double(max(tSmall, 1))
        XCTAssertLessThan(ratio, 24, "8x the multi-partial segments cost \(ratio)x: ingest is not linear")
    }

    // MARK: - Reconciler counts

    func testReconcileAndSealAgreeWithNaiveModelOnGraphemeEdges() {
        // Committed text ending in a base character, tail starting with a combining mark:
        // the joined string merges clusters, so cached per-part counts must not be trusted
        // for the combined string.
        let reconciler = VoiceTranscriptReconciler()
        _ = reconciler.reconcile(target: "caf")
        reconciler.sealPrefix("caf")
        XCTAssertEqual(reconciler.committedText, "caf")
        let edit = reconciler.reconcile(target: "cafe\u{301} 👍🏽 日本語")
        XCTAssertEqual(edit.resultingText, "cafe\u{301} 👍🏽 日本語")
        XCTAssertEqual(reconciler.ownedText, "cafe\u{301} 👍🏽 日本語")
        reconciler.sealPrefix("cafe\u{301} 👍🏽")
        XCTAssertEqual(reconciler.committedText, "cafe\u{301} 👍🏽")
        XCTAssertEqual(reconciler.volatileText, " 日本語")
        // A prefix that is not a real prefix, or not ahead of the barrier, is refused.
        reconciler.sealPrefix("cafe")
        reconciler.sealPrefix("completely different")
        XCTAssertEqual(reconciler.committedText, "cafe\u{301} 👍🏽")
    }

    func testOwnedCeilingCountsCharactersNotBytes() {
        // 3 CJK characters are 9 UTF-8 bytes; a ceiling of 5 characters must not trip on bytes.
        let reconciler = VoiceTranscriptReconciler(maxOwnedLength: 5)
        let first = reconciler.reconcile(target: "日本語")
        XCTAssertEqual(first.resultingText, "日本語")
        let second = reconciler.reconcile(target: "日本語です")
        XCTAssertEqual(second.resultingText, "日本語です", "5 characters reach the ceiling only after this edit")
        let third = reconciler.reconcile(target: "日本語です。")
        XCTAssertTrue(third.isNoop, "At the ceiling the reconciler degrades to append-only")
    }

    func testEmptyTargetsAndRollback() {
        let reconciler = VoiceTranscriptReconciler()
        XCTAssertTrue(reconciler.reconcile(target: "").isNoop)
        reconciler.sealPrefix("")
        XCTAssertEqual(reconciler.committedText, "")
        _ = reconciler.reconcile(target: "abc")
        reconciler.sealPrefix("ab")
        let rollback = reconciler.rollbackAll()
        XCTAssertEqual(rollback.eraseCount, 3)
        XCTAssertEqual(reconciler.ownedText, "")
        let after = reconciler.reconcile(target: "xyz")
        XCTAssertEqual(after.textToInject, "xyz")
    }

    // MARK: - Diagnostics are not built while tracing is off

    @MainActor
    func testNoDiagnosticTextIsBuiltWhileTracingIsOff() {
        let key = VoicePreferences.voiceTracingKey
        let previous = UserDefaults.standard.object(forKey: key)
        VoicePreferences.isVoiceTracingEnabled = false
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }

        let service = VoiceInsertionService(submit: { _, completion in completion(.succeeded) },
                                            liveMode: .previewInHUD)
        service.beginSession()
        for index in 0..<200 {
            service.applyLiveSegment(segment("s", UInt64(index + 1), "word \(index)"))
        }
        XCTAssertEqual(service.diagnosticsTextBuildCount, 0,
                       "Settled/active/cumulative strings were built for a trace that is off")
        XCTAssertEqual(service.assemblerRebuildCount, 200, "One assembler rebuild per changed partial")
        XCTAssertEqual(service.recognizedText, "word 199")
        for _ in 0..<20 { _ = service.recognizedText }
        XCTAssertEqual(service.assemblerRebuildCount, 200, "Reading the HUD transcript must not rebuild")
    }

    // MARK: - HUD measurement

    func testHUDSizeIgnoresTextBeyondTheMeasuredTail() {
        let font = NSFont.systemFont(ofSize: 14.5)
        let sentence = "The quick brown fox jumps over the lazy dog and keeps on dictating. "
        let long = String(repeating: sentence, count: 400)
        let tail = String(long.suffix(LiquidBlobGeometry.measuredTailLimit))
        let max = CGSize(width: 500, height: 188)
        let full = LiquidBlobGeometry.hudSize(forText: long, font: font)
        XCTAssertEqual(full.height, max.height, "A long transcript is clamped to the maximum height")
        XCTAssertEqual(full, LiquidBlobGeometry.hudSize(forText: tail, font: font))
        XCTAssertEqual(full, LiquidBlobGeometry.hudSize(forText: "prefix that changes nothing " + long, font: font))
    }

    func testHUDTailKeepsCJKAndEmojiClustersWhole() {
        let long = String(repeating: "日本語👨‍👩‍👧‍👦🇯🇵", count: 2_000)
        let tail = LiquidBlobGeometry.measurableTail(of: long)
        XCTAssertLessThanOrEqual(tail.count, LiquidBlobGeometry.measuredTailLimit)
        // Re-segmenting the tail on its own must give back the original's last clusters: a
        // cut inside a family emoji or flag pair would re-cluster differently.
        XCTAssertEqual(Array(String(tail)), Array(Array(long).suffix(tail.count)))
        XCTAssertTrue(long.hasSuffix(String(tail)))
        XCTAssertEqual(LiquidBlobGeometry.measurableTail(of: "short"), "short")
        XCTAssertEqual(LiquidBlobGeometry.measurableTail(of: ""), "")
    }

    func testShortTextStillMeasuredExactly() {
        let font = NSFont.systemFont(ofSize: 14.5)
        let medium = "A moderately long dictated sentence that wraps onto a second line of the HUD."
        XCTAssertEqual(LiquidBlobGeometry.measurableTail(of: medium), Substring(medium))
        XCTAssertGreaterThan(LiquidBlobGeometry.hudSize(forText: medium, font: font).height, 68)
    }

    /// Once the HUD is at maximum height and the wrap limit, a longer partial must not run
    /// `boundingRect` again. A shorter one measures, so a revision that deletes text can
    /// leave the maximum. A tall column of short lines is not full: its width is still the
    /// base, and the next wide line has to be measured.
    func testStreamingHUDSizeIsNotMeasuredAgainOnceAtMaximum() {
        let font = NSFont.systemFont(ofSize: 14.5)
        let maximum = CGSize(width: 500, height: 188)
        let sentence = "The quick brown fox jumps over the lazy dog and keeps on dictating. "
        let long = String(repeating: sentence, count: 80)
        var memory: LiquidBlobGeometry.StreamingHUDMemory? = nil

        let first = LiquidBlobGeometry.streamingHUDSize(
            forText: long, font: font, maximum: maximum, memory: &memory
        )
        XCTAssertTrue(first.didMeasure)
        XCTAssertEqual(first.size.height, maximum.height)
        XCTAssertGreaterThanOrEqual(first.size.width + LiquidBlobGeometry.maximumWidthSlack, maximum.width)
        XCTAssertEqual(memory?.filledAtUTF8Count, long.utf8.count)
        XCTAssertEqual(memory?.size, first.size)

        let grown = long + sentence
        let second = LiquidBlobGeometry.streamingHUDSize(
            forText: grown, font: font, maximum: maximum, memory: &memory
        )
        XCTAssertFalse(second.didMeasure, "Growth past the clamp must not measure again")
        XCTAssertEqual(second.size, first.size)
        XCTAssertEqual(memory?.filledAtUTF8Count, long.utf8.count,
                       "The threshold stays at the text that first filled the HUD")

        let sameLength = String(repeating: "y", count: long.utf8.count)
        let third = LiquidBlobGeometry.streamingHUDSize(
            forText: sameLength, font: font, maximum: maximum, memory: &memory
        )
        XCTAssertFalse(third.didMeasure)
        XCTAssertEqual(third.size, first.size)

        let shrunk = "Hello"
        let fourth = LiquidBlobGeometry.streamingHUDSize(
            forText: shrunk, font: font, maximum: maximum, memory: &memory
        )
        XCTAssertTrue(fourth.didMeasure, "A shorter transcript has to be measured so the HUD can shrink")
        XCTAssertLessThan(fourth.size.height, maximum.height)
        XCTAssertNil(memory)

        let column = String(repeating: "a\n", count: 40)
        let tallNarrow = LiquidBlobGeometry.streamingHUDSize(
            forText: column, font: font, maximum: maximum, memory: &memory
        )
        XCTAssertTrue(tallNarrow.didMeasure)
        XCTAssertEqual(tallNarrow.size.height, maximum.height)
        XCTAssertLessThan(tallNarrow.size.width + LiquidBlobGeometry.maximumWidthSlack, maximum.width)
        XCTAssertNil(memory, "A tall column of short lines has not filled the width")
        let afterColumn = LiquidBlobGeometry.streamingHUDSize(
            forText: column + sentence, font: font, maximum: maximum, memory: &memory
        )
        XCTAssertTrue(afterColumn.didMeasure, "Widening a short column still measures")

        let placeholder = LiquidBlobGeometry.streamingHUDSize(
            forText: "Listening…", font: font, maximum: maximum, memory: &memory
        )
        XCTAssertFalse(placeholder.didMeasure)
        XCTAssertEqual(placeholder.size, CGSize(width: 304, height: 68))
        XCTAssertNil(memory)
    }

    /// A full HUD that is already on screen at the remembered size must not schedule another
    /// resize. A hidden panel, a shorter transcript, a frame that has not caught up, and a
    /// change past the 2 pt slack still do.
    func testFilledHUDSkipsResizeOnceTheFrameMatches() {
        let memory = LiquidBlobGeometry.StreamingHUDMemory(
            filledAtUTF8Count: 100,
            size: CGSize(width: 496, height: 188)
        )
        let frame = memory.size
        XCTAssertTrue(LiquidBlobGeometry.shouldSkipFilledStreamingResize(
            isVisible: true, textUTF8Count: 100, frame: frame, memory: memory
        ))
        XCTAssertTrue(LiquidBlobGeometry.shouldSkipFilledStreamingResize(
            isVisible: true, textUTF8Count: 180, frame: frame, memory: memory
        ))
        XCTAssertFalse(LiquidBlobGeometry.shouldSkipFilledStreamingResize(
            isVisible: true, textUTF8Count: 99, frame: frame, memory: memory
        ), "A shorter transcript can shrink the HUD")
        XCTAssertFalse(LiquidBlobGeometry.shouldSkipFilledStreamingResize(
            isVisible: false, textUTF8Count: 180, frame: frame, memory: memory
        ), "The first show still has to place the window")
        XCTAssertFalse(LiquidBlobGeometry.shouldSkipFilledStreamingResize(
            isVisible: true, textUTF8Count: 180, frame: CGSize(width: 340, height: 68), memory: memory
        ), "A frame that has not reached the filled size still resizes")
        XCTAssertFalse(LiquidBlobGeometry.shouldSkipFilledStreamingResize(
            isVisible: true, textUTF8Count: 180, frame: frame, memory: nil
        ))

        XCTAssertFalse(LiquidBlobGeometry.streamingFrameNeedsPlacement(
            current: frame, target: frame, isVisible: true
        ))
        XCTAssertFalse(LiquidBlobGeometry.streamingFrameNeedsPlacement(
            current: frame,
            target: CGSize(width: frame.width + LiquidBlobGeometry.streamingFrameSlack, height: frame.height),
            isVisible: true
        ))
        XCTAssertTrue(LiquidBlobGeometry.streamingFrameNeedsPlacement(
            current: frame, target: frame, isVisible: false
        ), "A hidden window is placed even when the size already matches")
        XCTAssertTrue(LiquidBlobGeometry.streamingFrameNeedsPlacement(
            current: frame,
            target: CGSize(width: frame.width + LiquidBlobGeometry.streamingFrameSlack + 1, height: frame.height),
            isVisible: true
        ))
    }

    // MARK: - Compiled once

    func testProtectedSpanPatternsAreCompiledOnceAndStillMatch() {
        let first = ProtectedSpanExtractor.patterns.map { ObjectIdentifier($0.regex) }
        let firstDetector = ProtectedSpanExtractor.linkDetector.map(ObjectIdentifier.init)
        _ = ProtectedSpanExtractor.extract(from: "see ~/a/b --flag v1.2.3 5 ms $4.00 https://example.com")
        let second = ProtectedSpanExtractor.patterns.map { ObjectIdentifier($0.regex) }
        let secondDetector = ProtectedSpanExtractor.linkDetector.map(ObjectIdentifier.init)
        XCTAssertEqual(first.count, 5)
        XCTAssertEqual(first, second)
        XCTAssertNotNil(firstDetector)
        XCTAssertEqual(firstDetector, secondDetector, "The link detector is built once, not per extract")
        let spans = ProtectedSpanExtractor.extract(
            from: "mail a@b.co at ~/x/y with --verbose on v1.2.3 and https://example.com/docs"
        )
        let kinds = Set(spans.map(\.kind))
        XCTAssertTrue(kinds.isSuperset(of: [.filePath, .shellFlag, .versionNumber, .url, .email]))
        XCTAssertTrue(spans.contains { $0.kind == .url && $0.originalText == "https://example.com/docs" })
        XCTAssertTrue(spans.contains { $0.kind == .email && $0.originalText == "a@b.co" })
    }

    func testDeterministicCorrectorOutputUnchangedByCachedRules() async throws {
        let corrector = DeterministicCorrector()
        let raw = "um hello comma Tuesday, sorry, Thursday question mark   new line the result, you know, was fine period"
        let request = CorrectionRequest(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1),
            rawTranscript: raw,
            policy: CorrectionPolicy(),
            protectedSpans: ProtectedSpanExtractor.extract(from: raw),
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly
        )
        let candidate = try await corrector.correct(request)
        XCTAssertEqual(candidate.text, "Hello, Thursday?\nThe result, was fine.")
    }
}
