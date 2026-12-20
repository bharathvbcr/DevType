import Foundation
import OSLog

/// Monotonic stage timestamps for a single trigger-to-delivery expansion.
///
/// Pure value type stamped with `InputClock.monotonicNow()` at each hot-path boundary so both
/// headless benchmarks and production telemetry can break down where time went without allocating
/// on the `CGEventTap` callback thread or retaining any snippet, trigger, or clipboard content.
public struct ExpansionTrace: Equatable, Sendable {
    public var tapMatchedAt: TimeInterval
    public var urlVerifyStartedAt: TimeInterval?
    public var urlVerifyCompletedAt: TimeInterval?
    public var axGateCompletedAt: TimeInterval?
    public var clipboardReadCompletedAt: TimeInterval?
    public var macroRenderCompletedAt: TimeInterval?
    public var scriptMacroStartedAt: TimeInterval?
    public var scriptMacroCompletedAt: TimeInterval?
    public var boardHoldOffStartedAt: TimeInterval?
    public var boardHoldOffCompletedAt: TimeInterval?
    public var rtfdLoadStartedAt: TimeInterval?
    public var rtfdLoadCompletedAt: TimeInterval?
    public var rtfCompileStartedAt: TimeInterval?
    public var rtfCompileCompletedAt: TimeInterval?
    public var imageLoadStartedAt: TimeInterval?
    public var imageLoadCompletedAt: TimeInterval?
    public var eraseStartedAt: TimeInterval?
    public var eraseCompletedAt: TimeInterval?
    public var clipboardSnapshotStartedAt: TimeInterval?
    public var clipboardSnapshotCompletedAt: TimeInterval?
    public var accumulatedClipboardSnapshot: TimeInterval = 0
    public var pasteHoldStartedAt: TimeInterval?
    public var pasteHoldCompletedAt: TimeInterval?
    public var accumulatedPasteHold: TimeInterval = 0
    public var inlineKeyWaitStartedAt: TimeInterval?
    public var inlineKeyWaitCompletedAt: TimeInterval?
    public var accumulatedInlineKeyWait: TimeInterval = 0
    public var postPasteStartedAt: TimeInterval?
    public var postPasteCompletedAt: TimeInterval?
    public var accumulatedPostPaste: TimeInterval = 0
    public var deliveredAt: TimeInterval?

    /// Non-negative stage durations (seconds) derived from a completed `ExpansionTrace`.
    ///
    /// Every named stage covers a disjoint sub-interval of `[tapMatchedAt, deliveredAt]`, and
    /// `overhead` captures the remaining scheduling/precondition/finalization time so the sum of
    /// all stage components reconciles with `total` within clock rounding.
    public struct StageDurations: Equatable, Sendable {
        public let urlVerify: TimeInterval
        public let axGate: TimeInterval
        public let clipboardRead: TimeInterval
        public let macroRender: TimeInterval
        public let scriptMacro: TimeInterval
        public let boardHoldOff: TimeInterval
        public let rtfdLoad: TimeInterval
        public let rtfCompile: TimeInterval
        public let imageLoad: TimeInterval
        public let erase: TimeInterval
        public let clipboardSnapshot: TimeInterval
        public let pasteHold: TimeInterval
        public let inlineKeyWait: TimeInterval
        public let postPaste: TimeInterval
        public let overhead: TimeInterval
        public let total: TimeInterval

        public init(
            urlVerify: TimeInterval = 0,
            axGate: TimeInterval,
            clipboardRead: TimeInterval,
            macroRender: TimeInterval,
            scriptMacro: TimeInterval = 0,
            boardHoldOff: TimeInterval,
            rtfdLoad: TimeInterval = 0,
            rtfCompile: TimeInterval,
            imageLoad: TimeInterval = 0,
            erase: TimeInterval,
            clipboardSnapshot: TimeInterval = 0,
            pasteHold: TimeInterval,
            inlineKeyWait: TimeInterval = 0,
            postPaste: TimeInterval = 0,
            overhead: TimeInterval,
            total: TimeInterval
        ) {
            self.urlVerify = Self.clampedNonNegative(urlVerify)
            self.axGate = Self.clampedNonNegative(axGate)
            self.clipboardRead = Self.clampedNonNegative(clipboardRead)
            self.macroRender = Self.clampedNonNegative(macroRender)
            self.scriptMacro = Self.clampedNonNegative(scriptMacro)
            self.boardHoldOff = Self.clampedNonNegative(boardHoldOff)
            self.rtfdLoad = Self.clampedNonNegative(rtfdLoad)
            self.rtfCompile = Self.clampedNonNegative(rtfCompile)
            self.imageLoad = Self.clampedNonNegative(imageLoad)
            self.erase = Self.clampedNonNegative(erase)
            self.clipboardSnapshot = Self.clampedNonNegative(clipboardSnapshot)
            self.pasteHold = Self.clampedNonNegative(pasteHold)
            self.inlineKeyWait = Self.clampedNonNegative(inlineKeyWait)
            self.postPaste = Self.clampedNonNegative(postPaste)
            self.overhead = Self.clampedNonNegative(overhead)
            self.total = Self.clampedNonNegative(total)
        }

        /// Sum of every disjoint stage component including `overhead`.
        public var componentSum: TimeInterval {
            urlVerify + axGate + clipboardRead + macroRender + scriptMacro
                + boardHoldOff + rtfdLoad + rtfCompile + imageLoad + erase + clipboardSnapshot
                + pasteHold + inlineKeyWait + postPaste + overhead
        }

        private static func clampedNonNegative(_ value: TimeInterval) -> TimeInterval {
            guard value.isFinite, value > 0 else { return 0 }
            return value
        }
    }

    public init(tapMatchedAt: TimeInterval) {
        self.tapMatchedAt = tapMatchedAt
    }

    /// Computes non-negative, reconciled stage durations at completion time `completedAt`.
    public func durations(completedAt: TimeInterval? = nil) -> StageDurations {
        let end = completedAt ?? deliveredAt ?? tapMatchedAt
        let urlVerify = Self.interval(from: urlVerifyStartedAt, to: urlVerifyCompletedAt)
        let axGateStart = urlVerifyCompletedAt ?? tapMatchedAt
        let axGate = Self.interval(from: axGateStart, to: axGateCompletedAt)
        let clipboardRead = Self.interval(from: axGateCompletedAt, to: clipboardReadCompletedAt)
        let macroRender = Self.interval(from: clipboardReadCompletedAt, to: macroRenderCompletedAt)
        let scriptMacro = Self.interval(from: scriptMacroStartedAt, to: scriptMacroCompletedAt)
        let boardHoldOff = Self.interval(from: boardHoldOffStartedAt, to: boardHoldOffCompletedAt)
        let rtfdLoad = Self.interval(from: rtfdLoadStartedAt, to: rtfdLoadCompletedAt)
        let rtfCompile = Self.interval(from: rtfCompileStartedAt, to: rtfCompileCompletedAt)
        let imageLoad = Self.interval(from: imageLoadStartedAt, to: imageLoadCompletedAt)
        let erase = Self.interval(from: eraseStartedAt, to: eraseCompletedAt)
        let clipboardSnapshot = accumulatedClipboardSnapshot > 0
            ? accumulatedClipboardSnapshot
            : Self.interval(from: clipboardSnapshotStartedAt, to: clipboardSnapshotCompletedAt)
        let pasteHold = accumulatedPasteHold > 0
            ? accumulatedPasteHold
            : Self.interval(from: pasteHoldStartedAt, to: pasteHoldCompletedAt)
        let inlineKeyWait = accumulatedInlineKeyWait > 0
            ? accumulatedInlineKeyWait
            : Self.interval(from: inlineKeyWaitStartedAt, to: inlineKeyWaitCompletedAt)
        let postPaste = accumulatedPostPaste > 0
            ? accumulatedPostPaste
            : Self.interval(from: postPasteStartedAt, to: postPasteCompletedAt)

        let namedSum = urlVerify + axGate + clipboardRead + macroRender + scriptMacro
            + boardHoldOff + rtfdLoad + rtfCompile + imageLoad + erase + clipboardSnapshot
            + pasteHold + inlineKeyWait + postPaste
        let rawTotal = Self.interval(from: tapMatchedAt, to: end)
        let total = max(namedSum, rawTotal)
        let overhead = max(0, total - namedSum)

        return StageDurations(
            urlVerify: urlVerify,
            axGate: axGate,
            clipboardRead: clipboardRead,
            macroRender: macroRender,
            scriptMacro: scriptMacro,
            boardHoldOff: boardHoldOff,
            rtfdLoad: rtfdLoad,
            rtfCompile: rtfCompile,
            imageLoad: imageLoad,
            erase: erase,
            clipboardSnapshot: clipboardSnapshot,
            pasteHold: pasteHold,
            inlineKeyWait: inlineKeyWait,
            postPaste: postPaste,
            overhead: overhead,
            total: total
        )
    }

    private static func interval(from start: TimeInterval?, to end: TimeInterval?) -> TimeInterval {
        guard let start, let end, start.isFinite, end.isFinite else { return 0 }
        let delta = end - start
        return delta > 0 ? delta : 0
    }
}

/// Thread-safe per-expansion recorder that stamps `ExpansionTrace` and emits `os_signpost`
/// intervals under `DevTypeLog.inject`.
///
/// Always constructed off the `CGEventTap` callback thread (in `performDeferredExpand` or
/// `TextInjectionPipeline`) so the tap callback itself never allocates.
///
/// Public only so `TextInjectionPipeline.inject(trace:)` can name it; every member stays
/// internal, so nothing outside the engine can construct or drive one.
public final class ExpansionTraceRecorder: @unchecked Sendable {
    private static let signposter = OSSignposter(logger: DevTypeLog.inject)

    private let lock = UnfairLock()
    private let clock: () -> TimeInterval
    private let signpostID: OSSignpostID
    private var trace: ExpansionTrace
    private var totalInterval: OSSignpostIntervalState?
    private var urlVerifyInterval: OSSignpostIntervalState?
    private var axGateInterval: OSSignpostIntervalState?
    private var clipboardReadInterval: OSSignpostIntervalState?
    private var macroRenderInterval: OSSignpostIntervalState?
    private var scriptMacroInterval: OSSignpostIntervalState?
    private var boardHoldOffInterval: OSSignpostIntervalState?
    private var rtfdLoadInterval: OSSignpostIntervalState?
    private var rtfCompileInterval: OSSignpostIntervalState?
    private var imageLoadInterval: OSSignpostIntervalState?
    private var eraseInterval: OSSignpostIntervalState?
    private var clipboardSnapshotInterval: OSSignpostIntervalState?
    private var pasteHoldInterval: OSSignpostIntervalState?
    private var inlineKeyWaitInterval: OSSignpostIntervalState?
    private var postPasteInterval: OSSignpostIntervalState?
    private var finished = false

    init(
        tapMatchedAt: TimeInterval,
        clock: @escaping () -> TimeInterval = InputClock.monotonicNow
    ) {
        self.clock = clock
        self.signpostID = Self.signposter.makeSignpostID()
        self.trace = ExpansionTrace(tapMatchedAt: tapMatchedAt)
        self.totalInterval = Self.signposter.beginInterval("ExpansionTotal", id: signpostID)
        self.axGateInterval = Self.signposter.beginInterval("ExpansionAXGate", id: signpostID)
    }

    func beginURLVerify() {
        let now = clock()
        lock.lock()
        trace.urlVerifyStartedAt = now
        if let state = axGateInterval {
            Self.signposter.endInterval("ExpansionAXGate", state)
            axGateInterval = nil
        }
        if urlVerifyInterval == nil {
            urlVerifyInterval = Self.signposter.beginInterval("ExpansionURLVerify", id: signpostID)
        }
        lock.unlock()
    }

    func endURLVerify() {
        let now = clock()
        lock.lock()
        trace.urlVerifyCompletedAt = now
        if let state = urlVerifyInterval {
            Self.signposter.endInterval("ExpansionURLVerify", state)
            urlVerifyInterval = nil
        }
        if axGateInterval == nil {
            axGateInterval = Self.signposter.beginInterval("ExpansionAXGate", id: signpostID)
        }
        lock.unlock()
    }

    func markAXGateCompleted() {
        let now = clock()
        lock.lock()
        trace.axGateCompletedAt = now
        if let state = axGateInterval {
            Self.signposter.endInterval("ExpansionAXGate", state)
            axGateInterval = nil
        }
        if clipboardReadInterval == nil {
            clipboardReadInterval = Self.signposter.beginInterval("ExpansionClipboardRead", id: signpostID)
        }
        lock.unlock()
    }

    func markClipboardReadCompleted() {
        let now = clock()
        lock.lock()
        trace.clipboardReadCompletedAt = now
        if let state = clipboardReadInterval {
            Self.signposter.endInterval("ExpansionClipboardRead", state)
            clipboardReadInterval = nil
        }
        if macroRenderInterval == nil {
            macroRenderInterval = Self.signposter.beginInterval("ExpansionMacroRender", id: signpostID)
        }
        lock.unlock()
    }

    func markMacroRenderCompleted() {
        let now = clock()
        lock.lock()
        trace.macroRenderCompletedAt = now
        if let state = macroRenderInterval {
            Self.signposter.endInterval("ExpansionMacroRender", state)
            macroRenderInterval = nil
        }
        lock.unlock()
    }

    func beginScriptMacro() {
        let now = clock()
        lock.lock()
        trace.scriptMacroStartedAt = now
        if scriptMacroInterval == nil {
            scriptMacroInterval = Self.signposter.beginInterval("ExpansionScriptMacro", id: signpostID)
        }
        lock.unlock()
    }

    func endScriptMacro() {
        let now = clock()
        lock.lock()
        trace.scriptMacroCompletedAt = now
        if let state = scriptMacroInterval {
            Self.signposter.endInterval("ExpansionScriptMacro", state)
            scriptMacroInterval = nil
        }
        lock.unlock()
    }

    func beginBoardHoldOff() {
        let now = clock()
        lock.lock()
        trace.boardHoldOffStartedAt = now
        if boardHoldOffInterval == nil {
            boardHoldOffInterval = Self.signposter.beginInterval("ExpansionBoardHoldOff", id: signpostID)
        }
        lock.unlock()
    }

    func endBoardHoldOff() {
        let now = clock()
        lock.lock()
        trace.boardHoldOffCompletedAt = now
        if let state = boardHoldOffInterval {
            Self.signposter.endInterval("ExpansionBoardHoldOff", state)
            boardHoldOffInterval = nil
        }
        lock.unlock()
    }

    func beginRTFDLoad() {
        let now = clock()
        lock.lock()
        trace.rtfdLoadStartedAt = now
        if rtfdLoadInterval == nil {
            rtfdLoadInterval = Self.signposter.beginInterval("ExpansionRTFDLoad", id: signpostID)
        }
        lock.unlock()
    }

    func endRTFDLoad() {
        let now = clock()
        lock.lock()
        trace.rtfdLoadCompletedAt = now
        if let state = rtfdLoadInterval {
            Self.signposter.endInterval("ExpansionRTFDLoad", state)
            rtfdLoadInterval = nil
        }
        lock.unlock()
    }

    func beginRTFCompile() {
        let now = clock()
        lock.lock()
        trace.rtfCompileStartedAt = now
        if rtfCompileInterval == nil {
            rtfCompileInterval = Self.signposter.beginInterval("ExpansionRTFCompile", id: signpostID)
        }
        lock.unlock()
    }

    func endRTFCompile() {
        let now = clock()
        lock.lock()
        trace.rtfCompileCompletedAt = now
        if let state = rtfCompileInterval {
            Self.signposter.endInterval("ExpansionRTFCompile", state)
            rtfCompileInterval = nil
        }
        lock.unlock()
    }

    func beginImageLoad() {
        let now = clock()
        lock.lock()
        trace.imageLoadStartedAt = now
        if imageLoadInterval == nil {
            imageLoadInterval = Self.signposter.beginInterval("ExpansionImageLoad", id: signpostID)
        }
        lock.unlock()
    }

    func endImageLoad() {
        let now = clock()
        lock.lock()
        trace.imageLoadCompletedAt = now
        if let state = imageLoadInterval {
            Self.signposter.endInterval("ExpansionImageLoad", state)
            imageLoadInterval = nil
        }
        lock.unlock()
    }

    func beginErase() {
        let now = clock()
        lock.lock()
        trace.eraseStartedAt = now
        if eraseInterval == nil {
            eraseInterval = Self.signposter.beginInterval("ExpansionErase", id: signpostID)
        }
        lock.unlock()
    }

    func endErase() {
        let now = clock()
        lock.lock()
        trace.eraseCompletedAt = now
        if let state = eraseInterval {
            Self.signposter.endInterval("ExpansionErase", state)
            eraseInterval = nil
        }
        lock.unlock()
    }

    func beginClipboardSnapshot() {
        let now = clock()
        lock.lock()
        trace.clipboardSnapshotStartedAt = now
        trace.clipboardSnapshotCompletedAt = nil
        if clipboardSnapshotInterval == nil {
            clipboardSnapshotInterval = Self.signposter.beginInterval("ExpansionClipboardSnapshot", id: signpostID)
        }
        lock.unlock()
    }

    func endClipboardSnapshot() {
        let now = clock()
        lock.lock()
        if trace.clipboardSnapshotCompletedAt == nil,
           let started = trace.clipboardSnapshotStartedAt,
           started.isFinite,
           now.isFinite,
           now > started {
            trace.accumulatedClipboardSnapshot += (now - started)
        }
        trace.clipboardSnapshotCompletedAt = now
        if let state = clipboardSnapshotInterval {
            Self.signposter.endInterval("ExpansionClipboardSnapshot", state)
            clipboardSnapshotInterval = nil
        }
        lock.unlock()
    }

    func beginPasteHold() {
        let now = clock()
        lock.lock()
        trace.pasteHoldStartedAt = now
        trace.pasteHoldCompletedAt = nil
        if pasteHoldInterval == nil {
            pasteHoldInterval = Self.signposter.beginInterval("ExpansionPasteHold", id: signpostID)
        }
        lock.unlock()
    }

    func endPasteHold() {
        let now = clock()
        lock.lock()
        if trace.pasteHoldCompletedAt == nil,
           let started = trace.pasteHoldStartedAt,
           started.isFinite,
           now.isFinite,
           now > started {
            trace.accumulatedPasteHold += (now - started)
        }
        trace.pasteHoldCompletedAt = now
        if let state = pasteHoldInterval {
            Self.signposter.endInterval("ExpansionPasteHold", state)
            pasteHoldInterval = nil
        }
        lock.unlock()
    }

    func beginInlineKeyWait() {
        let now = clock()
        lock.lock()
        trace.inlineKeyWaitStartedAt = now
        trace.inlineKeyWaitCompletedAt = nil
        if inlineKeyWaitInterval == nil {
            inlineKeyWaitInterval = Self.signposter.beginInterval("ExpansionInlineKeyWait", id: signpostID)
        }
        lock.unlock()
    }

    func endInlineKeyWait() {
        let now = clock()
        lock.lock()
        if trace.inlineKeyWaitCompletedAt == nil,
           let started = trace.inlineKeyWaitStartedAt,
           started.isFinite,
           now.isFinite,
           now > started {
            trace.accumulatedInlineKeyWait += (now - started)
        }
        trace.inlineKeyWaitCompletedAt = now
        if let state = inlineKeyWaitInterval {
            Self.signposter.endInterval("ExpansionInlineKeyWait", state)
            inlineKeyWaitInterval = nil
        }
        lock.unlock()
    }

    func beginPostPaste() {
        let now = clock()
        lock.lock()
        trace.postPasteStartedAt = now
        trace.postPasteCompletedAt = nil
        if postPasteInterval == nil {
            postPasteInterval = Self.signposter.beginInterval("ExpansionPostPaste", id: signpostID)
        }
        lock.unlock()
    }

    func endPostPaste() {
        let now = clock()
        lock.lock()
        if trace.postPasteCompletedAt == nil,
           let started = trace.postPasteStartedAt,
           started.isFinite,
           now.isFinite,
           now > started {
            trace.accumulatedPostPaste += (now - started)
        }
        trace.postPasteCompletedAt = now
        if let state = postPasteInterval {
            Self.signposter.endInterval("ExpansionPostPaste", state)
            postPasteInterval = nil
        }
        lock.unlock()
    }

    /// Marks the expansion complete once, closes any open signpost intervals, and returns the
    /// finalized stage durations (or `nil` if already finalized).
    func finishDelivery() -> ExpansionTrace.StageDurations? {
        let now = clock()
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return nil }
        finished = true
        trace.deliveredAt = now
        closeOpenIntervalsLocked()
        return trace.durations(completedAt: now)
    }

    /// Closes all open signpost intervals when an expansion is refused or abandoned.
    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        finished = true
        closeOpenIntervalsLocked()
    }

    private func closeOpenIntervalsLocked() {
        if let state = urlVerifyInterval {
            Self.signposter.endInterval("ExpansionURLVerify", state)
            urlVerifyInterval = nil
        }
        if let state = axGateInterval {
            Self.signposter.endInterval("ExpansionAXGate", state)
            axGateInterval = nil
        }
        if let state = clipboardReadInterval {
            Self.signposter.endInterval("ExpansionClipboardRead", state)
            clipboardReadInterval = nil
        }
        if let state = macroRenderInterval {
            Self.signposter.endInterval("ExpansionMacroRender", state)
            macroRenderInterval = nil
        }
        if let state = scriptMacroInterval {
            Self.signposter.endInterval("ExpansionScriptMacro", state)
            scriptMacroInterval = nil
        }
        if let state = boardHoldOffInterval {
            Self.signposter.endInterval("ExpansionBoardHoldOff", state)
            boardHoldOffInterval = nil
        }
        if let state = rtfdLoadInterval {
            Self.signposter.endInterval("ExpansionRTFDLoad", state)
            rtfdLoadInterval = nil
        }
        if let state = rtfCompileInterval {
            Self.signposter.endInterval("ExpansionRTFCompile", state)
            rtfCompileInterval = nil
        }
        if let state = imageLoadInterval {
            Self.signposter.endInterval("ExpansionImageLoad", state)
            imageLoadInterval = nil
        }
        if let state = eraseInterval {
            Self.signposter.endInterval("ExpansionErase", state)
            eraseInterval = nil
        }
        if let state = clipboardSnapshotInterval {
            Self.signposter.endInterval("ExpansionClipboardSnapshot", state)
            clipboardSnapshotInterval = nil
        }
        if let state = pasteHoldInterval {
            Self.signposter.endInterval("ExpansionPasteHold", state)
            pasteHoldInterval = nil
        }
        if let state = inlineKeyWaitInterval {
            Self.signposter.endInterval("ExpansionInlineKeyWait", state)
            inlineKeyWaitInterval = nil
        }
        if let state = postPasteInterval {
            Self.signposter.endInterval("ExpansionPostPaste", state)
            postPasteInterval = nil
        }
        if let state = totalInterval {
            Self.signposter.endInterval("ExpansionTotal", state)
            totalInterval = nil
        }
    }
}
