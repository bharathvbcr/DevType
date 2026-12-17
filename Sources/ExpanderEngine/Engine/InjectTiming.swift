import Foundation

/// §8.1 / §3.4: every injection timing constant in one place.
///
/// These used to be scattered across `TextInjectionPipeline` as a mix of named statics and bare
/// literals (`0.015` before ⌘V, `0.04` before the arrows, `count * 0.002 + 0.01` after backspaces,
/// two `usleep(15_000)` inside ⌘V). They are all guesses, and a guess that is invisible cannot be
/// tuned. Naming them is the precondition for `InjectTimingStore`, which replaces the two that
/// actually matter — restore delay and paste hold timeout — with a measured per-app value.
public enum InjectTiming {
    // MARK: - Clipboard restore

    /// Payload-size heuristic: bytes per second of assumed pasteboard read throughput.
    public static let restoreDelayBytesPerSecond: Double = 40_000
    /// Floor for an app we know nothing about. Raised from 0.10 → 0.15 historically so slow
    /// Chromium/Electron hosts can read the pasteboard before we restore the user's clipboard.
    public static let restoreDelayFloor: TimeInterval = 0.15
    public static let restoreDelayCeiling: TimeInterval = 0.45
    /// §3.4: once an app has a measured p90 delivery latency it may drop below the blind floor,
    /// but never below this — CGEvent posting itself is asynchronous.
    public static let restoreDelayAdaptiveFloor: TimeInterval = 0.05

    // MARK: - Paste delivery

    /// Settle between ⌘V and the first AX delivery check (while our text is still on the board).
    public static let pasteDeliverySettleDelay: TimeInterval = 0.05
    /// Max time to hold our pasteboard contents waiting for AX to become readable / catch up.
    public static let pasteDeliveryHoldTimeout: TimeInterval = 0.35
    /// §3.4: bounds for the learned hold timeout.
    public static let pasteDeliveryHoldTimeoutFloor: TimeInterval = 0.15
    public static let pasteDeliveryHoldTimeoutCeiling: TimeInterval = 1.20
    /// Longer hold for password-field secure clipboard paste so the user can press ⌘V if
    /// synthetic paste is dropped under Secure Input.
    public static let secureClipboardPasteHoldTimeout: TimeInterval = 8.0
    /// First ⌘V + one retry when AX proves the field did not change.
    public static let pasteDeliveryMaxAttempts = 2
    /// Settle delay for the deferred AX re-verification pass after unverified HID paste.
    public static let pasteReverifyDelay: TimeInterval = 0.25
    /// How long after the hold loop gave up a selection replace keeps reading its field before it
    /// calls the paste a miss. The hold loop answers on `pasteDeliveryHoldTimeout`, and a focus
    /// slip ends it on its first tick, 50 ms after ⌘V — far too early to say a host that reads
    /// the board from a content process has not pasted yet. Kept under the residency ceiling so
    /// a miss is still found while our payload, not the user's old clipboard, is on the board.
    public static let replacementMissWindow: TimeInterval = 0.5
    /// §3.4: p90 delivery latency is multiplied by this to pick a restore delay.
    public static let deliverySafetyFactor: Double = 1.5
    /// §3.4: …and by this to pick a hold timeout (we would rather wait than report a false miss).
    public static let holdTimeoutSafetyFactor: Double = 2.5

    // MARK: - Payload residency (§8.12)

    /// How long our payload stays on the pasteboard when **nothing ever proved the host read it**.
    ///
    /// Deliberately longer than `pasteDeliveryHoldTimeout`. The hold timeout answers "how long do
    /// we keep *asking* AX whether the text landed"; residency answers "how long must the bytes
    /// stay readable so ⌘V has something to paste". Those were the same number, which inverted the
    /// risk: hosts AX cannot read (Electron / Chromium) end the hold soonest and are also the
    /// slowest to consume the board, so the user's clipboard went back *before* the paste — and
    /// the host pasted the restored contents instead of the snippet.
    public static let unverifiedPayloadResidencyFloor: TimeInterval = 0.45
    /// Hard cap on residency, stall extensions included. Past this the user's clipboard being
    /// wrong is the bigger harm, and a host this far behind has almost certainly dropped the key.
    public static let unverifiedPayloadResidencyCeiling: TimeInterval = 2.0
    /// Re-probe interval while the target app is not answering AX at all (see
    /// `PasteboardBroker.shouldExtendResidencyForStalledHost`).
    public static let stalledHostResidencyProbeInterval: TimeInterval = 0.15

    // MARK: - Image paste

    /// §3.4 bug: the *text* formula (`bytes / 40_000`) saturates instantly on image data — a 1 MB
    /// image computed 25 s and clamped to the 0.45 s ceiling, so the number was pure noise. Image
    /// bytes say almost nothing about how long the host needs to read the board, so scale far more
    /// gently and clamp to a window sized for image decode rather than for a string copy.
    public static let imageRestoreDelayBytesPerSecond: Double = 8_000_000
    public static let imageRestoreDelayFloor: TimeInterval = 0.25
    public static let imageRestoreDelayCeiling: TimeInterval = 1.0
    /// How long the image stays on the pasteboard while we wait for AX evidence of delivery.
    public static let imageDeliveryHoldTimeout: TimeInterval = 0.5

    // MARK: - HID posting

    /// Settle between writing the pasteboard and posting ⌘V.
    public static let prePasteSettleDelay: TimeInterval = 0.015
    /// Settle between the inject and the caret-positioning arrows.
    public static let preArrowSettleDelay: TimeInterval = 0.04
    /// Gap between Command-down / V / Command-up. Was two `usleep(15_000)` calls — 30 ms of hard
    /// main-thread block per paste. `HIDKeyPoster.postCmdVKeyEventsAsync` schedules instead.
    public static let cmdVModifierGap: TimeInterval = 0.015
    /// Default focus-settle delay after focus-moving inline keys (Tab, Shift-Tab, Return, Escape)
    /// so the target app finishes switching focus before the next text segment injects.
    public static let inlineKeyFocusSettleDelay: TimeInterval = 0.06
    /// UserDefaults key for tuning the focus-settle delay after focus-moving inline keys (seconds).
    public static let inlineKeyFocusSettleDefaultsKey = "DevTypeInlineKeyFocusSettleSeconds"
    public static let inlineKeyFocusSettleFloor: TimeInterval = 0.0
    public static let inlineKeyFocusSettleCeiling: TimeInterval = 0.5
    /// Short settle delay after non-focus-moving inline keys (arrows, backspace, delete).
    public static let inlineKeyPostDelay: TimeInterval = 0.015

    public static func clampedInlineKeyFocusSettle(_ raw: Double) -> TimeInterval {
        guard raw.isFinite, raw >= 0 else { return inlineKeyFocusSettleDelay }
        return min(inlineKeyFocusSettleCeiling, max(inlineKeyFocusSettleFloor, raw))
    }

    public static var effectiveInlineKeyFocusSettle: TimeInterval {
        guard UserDefaults.standard.object(forKey: inlineKeyFocusSettleDefaultsKey) != nil else {
            return inlineKeyFocusSettleDelay
        }
        return clampedInlineKeyFocusSettle(
            UserDefaults.standard.double(forKey: inlineKeyFocusSettleDefaultsKey)
        )
    }

    public static let backspacePerKeyDelay: TimeInterval = 0.002
    public static let backspaceTrailingDelay: TimeInterval = 0.01
    public static let arrowPerKeyDelay: TimeInterval = 0.0015
    public static let arrowTrailingDelay: TimeInterval = 0.005

    /// Bounds for per-app synthetic keystroke and backspace pacing delays (milliseconds).
    public static let keystrokeDelayFloorMs = 0
    public static let keystrokeDelayCeilingMs = 50
    public static let backspaceDelayFloorMs = 0
    public static let backspaceDelayCeilingMs = 50

    /// Pure clamp for a keystroke pacing delay in milliseconds (`0...50`).
    public static func clampedKeystrokeDelayMs(_ raw: Int) -> Int {
        min(keystrokeDelayCeilingMs, max(keystrokeDelayFloorMs, raw))
    }

    /// Pure clamp for a backspace pacing delay in milliseconds (`0...50`).
    public static func clampedBackspaceDelayMs(_ raw: Int) -> Int {
        min(backspaceDelayCeilingMs, max(backspaceDelayFloorMs, raw))
    }

    /// Pure optional clamp for a keystroke pacing delay in milliseconds (`0...50`).
    public static func clampedOptionalKeystrokeDelayMs(_ raw: Int?) -> Int? {
        raw.map(clampedKeystrokeDelayMs)
    }

    /// Pure optional clamp for a backspace pacing delay in milliseconds (`0...50`).
    public static func clampedOptionalBackspaceDelayMs(_ raw: Int?) -> Int? {
        raw.map(clampedBackspaceDelayMs)
    }

    /// Most left-arrow presses one expansion may post to place the caret.
    ///
    /// The HID fallback runs wherever AX cannot set the caret — Chrome, VS Code, every Electron
    /// host, which is the majority path — and nothing used to bound it. A 400-character snippet
    /// with the cursor macro near the start posted 400 arrow keys and waited
    /// `count * arrowPerKeyDelay` (~600 ms) before completing.
    ///
    /// The latency is the smaller problem. Four hundred arrow presses into an editor with vim
    /// mode, an open autocomplete popup, or a multi-cursor selection do something other than
    /// move the caret, and the user has no way to tell that is what happened. Past this bound
    /// the snippet still lands correctly and the caret simply stays at the end — which is what
    /// an expander without cursor support does anyway.
    ///
    /// 120 covers a line or two of prose, which is what `%|` is actually used for.
    public static let maxCursorArrowKeys = 120

    /// Whether a caret move of `count` arrow presses may be posted.
    ///
    /// Separated from the pipeline so the policy is testable without an event tap and a live
    /// host, and so there is one place that answers it.
    public static func allowsCursorArrows(count: Int) -> Bool {
        count > 0 && count <= maxCursorArrowKeys
    }

    // MARK: - Guards

    /// Settle delay before re-checking a failed erase precondition. Focus and AX state lag behind
    /// AppKit after a panel closes or an app activates, and a stale read must not cost an expand.
    /// §8.3: the shared settle — `AXSettleRetry` owns it for the erase guard and the focus query.
    public static let erasePreconditionRetryDelay: TimeInterval = AXSettleRetry.settleDelay
    /// §1.3: hard upper bound on one inject. Generous — the secure-clipboard path legitimately
    /// holds for `secureClipboardPasteHoldTimeout` (8 s) before restoring.
    public static let injectCompletionTimeout: TimeInterval = 10.0
    /// Hard ceiling for `injectCompletionTimeout(expectedPacedDuration:)` so a stuck paced inject
    /// still trips the watchdog instead of wedging the serial inject queue forever.
    public static let maxPacedCompletionTimeout: TimeInterval = 60.0

    /// Computes the watchdog timeout for an inject that may pace synthetic backspaces and/or
    /// Unicode keystrokes. Returns `injectCompletionTimeout` unchanged when no pacing is active.
    public static func injectCompletionTimeout(expectedPacedDuration: TimeInterval) -> TimeInterval {
        guard expectedPacedDuration.isFinite, expectedPacedDuration > 0 else {
            return injectCompletionTimeout
        }
        return min(maxPacedCompletionTimeout, injectCompletionTimeout + expectedPacedDuration)
    }
    /// §1.7: delay before retrying a pasteboard restore whose write did not land.
    public static let pasteboardRestoreRetryDelay: TimeInterval = 0.05
    public static let maxPasteboardRestoreAttempts = 3
    /// §3.1: how long after an expansion `undoLastExpansion()` still reverts it.
    public static let undoExpansionWindow: TimeInterval = 2.0

    /// UserDefaults key for a user-tunable undo window, in seconds. Unset →
    /// `undoExpansionWindow`. Read per use (only on backspace, never per keystroke).
    public static let undoWindowDefaultsKey = "DevTypeUndoWindowSeconds"

    /// Clamp bounds for the override. A window this short fires only on an immediate
    /// regret; past five seconds a stale record is more hazard than help.
    public static let undoWindowFloor: TimeInterval = 0.5
    public static let undoWindowCeiling: TimeInterval = 5.0

    /// Pure clamp for `effectiveUndoWindow`. Values outside the bounds snap to them;
    /// non-positive / non-finite values fall back to the shipped default.
    public static func clampedUndoWindow(_ raw: Double) -> TimeInterval {
        guard raw.isFinite, raw > 0 else { return undoExpansionWindow }
        return min(undoWindowCeiling, max(undoWindowFloor, raw))
    }

    /// The window actually in force: the user's override when set, else 2.0 s.
    public static var effectiveUndoWindow: TimeInterval {
        clampedUndoWindow(UserDefaults.standard.double(forKey: undoWindowDefaultsKey))
    }

    // MARK: - Post-paste settle profiles

    /// Host bundle classes with distinct post-paste settle characteristics when AX cannot confirm
    /// clipboard delivery (Chrome, Electron, Safari, Firefox, Office, or generic/terminals).
    public enum PostPasteHostClass: String, Equatable, CaseIterable, Codable, Sendable {
        case chromium
        case electron
        case safari
        case firefox
        case office
        case generic

        /// Built-in post-paste settle delay before dispatching cursor arrows and trailing keys
        /// on AX-unreadable pastes.
        public var defaultSettleDelay: TimeInterval {
            switch self {
            case .chromium: return 0.14
            case .electron: return 0.18
            case .safari: return 0.10
            case .firefox: return 0.12
            case .office: return 0.20
            case .generic: return InjectTiming.postPasteSettleDefault
            }
        }
    }

    /// Bounds for post-paste settle intervals before dispatching cursor arrows and trailing keys.
    public static let postPasteSettleFloor: TimeInterval = 0.03
    public static let postPasteSettleCeiling: TimeInterval = 0.50
    public static let postPasteSettleDefault: TimeInterval = 0.08

    // Tuning knobs: `InjectTimingStore.setPostPasteSettleProfile` is surfaced per-app in
    // Preferences → Delivery Rules, while the two UserDefaults keys below remain available for
    // advanced CLI overrides. Settle delays apply whenever `PostPasteActionMode` runs cursor
    // placement or trailing keys on `.axUnreadable` pastes.

    /// UserDefaults key for a global post-paste settle override, in seconds.
    public static let postPasteSettleDefaultsKey = "DevTypePostPasteSettleSeconds"
    /// UserDefaults key for per-bundle post-paste settle overrides (`[String: Double]`, in seconds).
    public static let postPasteSettleOverridesDefaultsKey = "DevTypePostPasteSettleOverrides"

    /// Pure clamp for a post-paste settle override. Values outside `[postPasteSettleFloor,
    /// postPasteSettleCeiling]` snap to the bounds; non-positive / non-finite values fall back.
    public static func clampedPostPasteSettle(
        _ raw: Double,
        fallback: TimeInterval = postPasteSettleDefault
    ) -> TimeInterval {
        guard raw.isFinite, raw > 0 else { return fallback }
        return min(postPasteSettleCeiling, max(postPasteSettleFloor, raw))
    }

    /// Pure optional clamp for a post-paste settle override. Returns `nil` when `raw` is unset,
    /// non-positive, or non-finite.
    public static func clampedOptionalPostPasteSettle(_ raw: Double) -> TimeInterval? {
        guard raw.isFinite, raw > 0 else { return nil }
        return min(postPasteSettleCeiling, max(postPasteSettleFloor, raw))
    }

    /// Classifies `bundleID` (after canonicalizing installed browser web apps) into a
    /// `PostPasteHostClass` for built-in settle defaults.
    public static func postPasteHostClass(for bundleID: String?) -> PostPasteHostClass {
        guard let bundleID, !bundleID.isEmpty, bundleID != "nil" else { return .generic }
        let canonical = AXWriteCapabilityStore.canonicalBundleID(bundleID)
        let lower = canonical.lowercased()

        // Chromium browsers
        if lower == "com.google.chrome"
            || lower.hasPrefix("com.google.chrome.")
            || lower == "com.brave.browser"
            || lower == "com.microsoft.edgemac"
            || lower == "company.thebrowser.browser"
            || lower == "com.operasoftware.opera"
            || lower == "com.vivaldi.vivaldi"
            || lower == "org.chromium.chromium" {
            return .chromium
        }

        // Electron apps and IDEs
        if lower == "com.tinyspeck.slackmacgap"
            || lower == "com.hnc.discord"
            || lower == "com.facebook.archon"
            || lower == "net.whatsapp.whatsapp"
            || lower.hasPrefix("net.whatsapp.whatsapp.")
            || lower == "com.microsoft.teams"
            || lower == "com.microsoft.teams2"
            || lower == "com.github.githubapp"
            || lower == "com.github.githubclient"
            || lower == "com.google.antigravity"
            || lower == "com.anthropic.claudefordesktop"
            || lower == "notion.id"
            || lower == "com.linear"
            || lower == "md.obsidian"
            || lower.hasPrefix("com.todesktop.")
            || lower.hasPrefix("com.microsoft.vscode")
            || lower.hasPrefix("com.visualstudio.code")
            || lower.hasPrefix("com.electron.") {
            return .electron
        }

        // Safari / WebKit
        if lower == "com.apple.safari" || lower == "com.apple.safaritechnologypreview" {
            return .safari
        }

        // Firefox / Gecko
        if lower.hasPrefix("org.mozilla.")
            || lower.hasPrefix("org.torproject.")
            || lower.hasPrefix("app.zen-browser.") {
            return .firefox
        }

        // Office suites
        if lower == "com.microsoft.word"
            || lower == "com.microsoft.excel"
            || lower == "com.microsoft.powerpoint"
            || lower == "com.microsoft.outlook"
            || lower == "com.microsoft.onenote.mac"
            || lower.hasPrefix("org.libreoffice.")
            || lower.hasPrefix("org.openoffice.")
            || lower.hasPrefix("com.kingsoft.wpsoffice.") {
            return .office
        }

        return .generic
    }
}

/// §3.4: per-app measured paste-delivery latency, persisted next to `AXWriteCapabilityStore`.
///
/// Every timing constant above is a fixed guess, yet the system already **measures** the quantity
/// that matters: `PasteboardBroker.runPasteHoldLoop` knows `elapsed` at the exact moment AX
/// confirms the paste landed. Keeping a bounded per-bundle sample set of that number lets a fast
/// native app stop paying the blind 0.15 s restore floor, and lets a slow Electron host hold the
/// pasteboard long enough to actually be reliable — without either being hardcoded.
///
/// Unknown apps get exactly the previous constants, so this can only change behaviour for an app
/// DevType has successfully pasted into at least `minSamplesForConfidence` times.
public final class InjectTimingStore {
    public static let shared = InjectTimingStore(fileURL: InjectTimingStore.defaultFileURL())

    public static let persistenceFileName = "inject-timing.json"
    public static let persistenceSchemaVersion = 2
    /// Bounded ring per bundle — recent behaviour matters, a year of history does not.
    public static let maxSamplesPerBundle = 32
    /// Below this many samples the measurement is noise; keep the blind defaults.
    public static let minSamplesForConfidence = 4
    /// Samples outside this range are discarded as measurement artifacts (debugger stops, sleep).
    public static let maxPlausibleLatency: TimeInterval = 5.0

    /// §2.4: `os_unfair_lock`, not `NSLock` — consulted from the inject path.
    private let lock = UnfairLock()
    private var samples: [String: [Double]] = [:]
    /// Per-bundle configured post-paste settle intervals (seconds), keyed by canonical bundle ID.
    private var settleProfiles: [String: TimeInterval] = [:]

    /// `nil` disables persistence (tests, and the plain `init()`).
    private let fileURL: URL?
    private let userDefaults: UserDefaults
    private let ioQueue = DispatchQueue(label: "com.devtype.injecttiming.io", qos: .utility)
    private var savePending = false

    /// In-memory store, so tests stay isolated from the file `shared` owns.
    public convenience init() {
        self.init(fileURL: nil, userDefaults: .standard)
    }

    public init(fileURL: URL?, userDefaults: UserDefaults = .standard) {
        self.fileURL = fileURL
        self.userDefaults = userDefaults
        if let fileURL {
            let parent = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let loaded = Self.loadFromDisk(fileURL: fileURL)
            samples = loaded.samples
            settleProfiles = loaded.settleProfiles
        }
    }

    /// `~/Library/Application Support/DevType/inject-timing.json`.
    public static func defaultFileURL() -> URL {
        SupportDirectory.file(persistenceFileName)
    }

    // MARK: - Recording

    /// Records one observed "⌘V posted → AX confirmed the text landed" interval.
    public func recordDeliveryLatency(_ seconds: TimeInterval, bundleID: String?) {
        guard let bundleID, !bundleID.isEmpty, bundleID != "nil" else { return }
        guard seconds >= 0, seconds <= Self.maxPlausibleLatency else { return }
        lock.lock()
        var bucket = samples[bundleID] ?? []
        bucket.append(seconds)
        if bucket.count > Self.maxSamplesPerBundle {
            bucket.removeFirst(bucket.count - Self.maxSamplesPerBundle)
        }
        samples[bundleID] = bucket
        lock.unlock()
        scheduleSave()
    }

    // MARK: - Queries

    /// p90 of observed delivery latency, or `nil` while the sample set is too small to trust.
    public func p90DeliveryLatency(bundleID: String?) -> TimeInterval? {
        guard let bundleID, !bundleID.isEmpty, bundleID != "nil" else { return nil }
        lock.lock()
        let bucket = samples[bundleID]
        lock.unlock()
        guard let bucket, bucket.count >= Self.minSamplesForConfidence else { return nil }
        return Self.percentile(0.9, of: bucket)
    }

    /// Nearest-rank percentile. Pure so the adaptation math is unit-testable.
    public static func percentile(_ fraction: Double, of values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let clamped = min(max(fraction, 0), 1)
        let rank = Int((clamped * Double(sorted.count - 1)).rounded())
        return sorted[min(max(rank, 0), sorted.count - 1)]
    }

    /// Blind, size-only restore delay — the pre-§3.4 behaviour, kept as the unknown-app default.
    public static func blindRestoreDelay(payloadBytes: Int) -> TimeInterval {
        let calculated = Double(max(0, payloadBytes)) / InjectTiming.restoreDelayBytesPerSecond
        return max(InjectTiming.restoreDelayFloor, min(InjectTiming.restoreDelayCeiling, calculated))
    }

    /// How long to keep our payload on the pasteboard before restoring the user's clipboard.
    /// Unknown app → identical to `blindRestoreDelay`.
    public func restoreDelay(bundleID: String?, payloadBytes: Int) -> TimeInterval {
        let sizeBased = Double(max(0, payloadBytes)) / InjectTiming.restoreDelayBytesPerSecond
        guard let p90 = p90DeliveryLatency(bundleID: bundleID) else {
            return Self.blindRestoreDelay(payloadBytes: payloadBytes)
        }
        let learnedFloor = max(
            InjectTiming.restoreDelayAdaptiveFloor,
            p90 * InjectTiming.deliverySafetyFactor
        )
        return min(InjectTiming.restoreDelayCeiling, max(learnedFloor, sizeBased))
    }

    /// §8.12: how long the payload must stay on the pasteboard when the paste ended with **no**
    /// delivery evidence — `.unavailable` (AX cannot read the host) or `.failed`.
    ///
    /// Learned samples may only ever *lengthen* this. `restoreDelay` lets a measured p90 pull the
    /// delay below the blind floor, which is right when AX confirmed the paste — the confirmation
    /// is proof the host already read the board. It is exactly wrong here: a p90 recorded while an
    /// app was AX-confirmable says nothing about the same app today reporting nothing at all, and
    /// using it shrank Claude Desktop's residency to 0.15 s. Evidence may shorten a wait; the
    /// *memory* of evidence may not.
    /// - Parameter atLeast: a floor the caller has already committed to — the 8 s window a secure
    ///   clipboard paste keeps open for a manual ⌘V. It is applied *after* the ceiling clamp, so
    ///   this function can only ever lengthen a caller's promise. Making it a parameter rather
    ///   than leaving callers to `max` the result is deliberate: a forgotten `max` at one call
    ///   site would silently clamp that 8 s window down to the 2 s ceiling.
    public func unverifiedPayloadResidency(
        bundleID: String?,
        payloadBytes: Int,
        atLeast: TimeInterval = 0
    ) -> TimeInterval {
        Self.unverifiedPayloadResidency(
            blindDelay: Self.blindRestoreDelay(payloadBytes: payloadBytes),
            p90: p90DeliveryLatency(bundleID: bundleID),
            atLeast: atLeast
        )
    }

    /// Pure form of `unverifiedPayloadResidency`.
    public static func unverifiedPayloadResidency(
        blindDelay: TimeInterval,
        p90: TimeInterval?,
        atLeast: TimeInterval = 0
    ) -> TimeInterval {
        let learned = max(0, p90 ?? 0) * InjectTiming.deliverySafetyFactor
        let candidate = max(InjectTiming.unverifiedPayloadResidencyFloor, max(blindDelay, learned))
        return max(atLeast, min(InjectTiming.unverifiedPayloadResidencyCeiling, candidate))
    }

    /// How long the hold loop keeps polling AX before giving up unverified.
    public func holdTimeout(bundleID: String?) -> TimeInterval {
        guard let p90 = p90DeliveryLatency(bundleID: bundleID) else {
            return InjectTiming.pasteDeliveryHoldTimeout
        }
        let scaled = p90 * InjectTiming.holdTimeoutSafetyFactor
        return min(
            InjectTiming.pasteDeliveryHoldTimeoutCeiling,
            max(InjectTiming.pasteDeliveryHoldTimeoutFloor, scaled)
        )
    }

    // MARK: - Post-paste settle profiles

    /// Persists a bounded per-bundle post-paste settle profile, or removes it when `seconds` is
    /// `nil` (or non-positive / non-finite).
    public func setPostPasteSettleProfile(_ seconds: TimeInterval?, forBundleID bundleID: String) {
        guard !bundleID.isEmpty, bundleID != "nil" else { return }
        let key = AXWriteCapabilityStore.canonicalBundleID(bundleID)
        lock.lock()
        if let seconds, let clamped = InjectTiming.clampedOptionalPostPasteSettle(seconds) {
            settleProfiles[key] = clamped
        } else {
            settleProfiles.removeValue(forKey: key)
        }
        lock.unlock()
        scheduleSave()
    }

    /// Returns the persisted per-bundle post-paste settle profile, if one is stored.
    public func persistedPostPasteSettleProfile(forBundleID bundleID: String?) -> TimeInterval? {
        guard let bundleID, !bundleID.isEmpty, bundleID != "nil" else { return nil }
        let key = AXWriteCapabilityStore.canonicalBundleID(bundleID)
        lock.lock()
        let stored = settleProfiles[key] ?? settleProfiles[bundleID]
        lock.unlock()
        return stored.flatMap { InjectTiming.clampedOptionalPostPasteSettle($0) }
    }

    /// Resolves the host-aware post-paste settle delay for AX-unreadable pastes.
    ///
    /// Precedence (every value clamped to `[postPasteSettleFloor, postPasteSettleCeiling]`):
    /// 1. Per-bundle `UserDefaults` override (`DevTypePostPasteSettleOverrides`),
    /// 2. Persisted per-bundle profile in `inject-timing.json`,
    /// 3. Global `UserDefaults` override (`DevTypePostPasteSettleSeconds`),
    /// 4. Built-in host class default (`InjectTiming.postPasteHostClass(for:)`).
    public func postPasteSettleDelay(bundleID: String?) -> TimeInterval {
        if let bundleID, !bundleID.isEmpty, bundleID != "nil",
           let overrides = userDefaults.dictionary(forKey: InjectTiming.postPasteSettleOverridesDefaultsKey) {
            let canonical = AXWriteCapabilityStore.canonicalBundleID(bundleID)
            if let raw = Self.numericOverride(in: overrides, key: bundleID)
                ?? Self.numericOverride(in: overrides, key: canonical),
               let clamped = InjectTiming.clampedOptionalPostPasteSettle(raw) {
                return clamped
            }
        }

        if let stored = persistedPostPasteSettleProfile(forBundleID: bundleID) {
            return stored
        }

        if let rawGlobal = userDefaults.object(forKey: InjectTiming.postPasteSettleDefaultsKey) as? NSNumber,
           let clamped = InjectTiming.clampedOptionalPostPasteSettle(rawGlobal.doubleValue) {
            return clamped
        }

        let hostClass = InjectTiming.postPasteHostClass(for: bundleID)
        return InjectTiming.clampedPostPasteSettle(hostClass.defaultSettleDelay)
    }

    private static func numericOverride(in dictionary: [String: Any], key: String) -> Double? {
        if let value = dictionary[key] as? NSNumber {
            return value.doubleValue
        }
        if let value = dictionary[key] as? Double {
            return value
        }
        return nil
    }

    /// Image payload bytes are a terrible proxy for host read time — see `InjectTiming`.
    public static func imageRestoreDelay(payloadBytes: Int) -> TimeInterval {
        let sizeBased = Double(max(0, payloadBytes)) / InjectTiming.imageRestoreDelayBytesPerSecond
        return min(
            InjectTiming.imageRestoreDelayCeiling,
            max(InjectTiming.imageRestoreDelayFloor, sizeBased)
        )
    }

    /// Diagnostic block for `DiagnosticReport`.
    public func summaryLines() -> [String] {
        lock.lock()
        let snapshot = samples
        lock.unlock()
        guard !snapshot.isEmpty else { return ["(no paste latency samples recorded)"] }
        var lines: [String] = ["Measured paste delivery latency (p90):"]
        for (bundle, values) in snapshot.sorted(by: { $0.key < $1.key }) {
            guard let p90 = Self.percentile(0.9, of: values) else { continue }
            let confident = values.count >= Self.minSamplesForConfidence ? "" : " (low confidence)"
            let ms = Int((p90 * 1000).rounded())
            lines.append("  \(bundle): \(ms) ms over \(values.count) samples\(confident)")
        }
        return lines
    }

    /// Test / recovery hook.
    public func reset() {
        lock.lock()
        samples.removeAll()
        settleProfiles.removeAll()
        lock.unlock()
        scheduleSave()
    }

    /// Flushes the current in-memory state to disk synchronously. Internal for unit tests.
    func saveNowForTesting() {
        guard let fileURL else { return }
        lock.lock()
        savePending = false
        let sampleSnapshot = samples
        let profileSnapshot = settleProfiles
        lock.unlock()
        Self.saveToDisk(samples: sampleSnapshot, settleProfiles: profileSnapshot, fileURL: fileURL)
    }

    // MARK: - Persistence

    private func scheduleSave() {
        guard let fileURL else { return }
        lock.lock()
        if savePending {
            lock.unlock()
            return
        }
        savePending = true
        lock.unlock()

        // Coalesce a burst of samples into one write, off the inject path entirely.
        ioQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.savePending = false
            let sampleSnapshot = self.samples
            let profileSnapshot = self.settleProfiles
            self.lock.unlock()
            Self.saveToDisk(samples: sampleSnapshot, settleProfiles: profileSnapshot, fileURL: fileURL)
        }
    }

    private struct PersistedFile: Codable {
        var version: Int
        /// bundle ID -> recent delivery latencies, seconds.
        var samples: [String: [Double]]
        /// Schema v2: canonical bundle ID -> configured post-paste settle interval, seconds.
        /// Optional so schema v1 files decode cleanly without losing recorded delivery latencies.
        var settleProfiles: [String: Double]?
    }

    private struct LoadedData {
        var samples: [String: [Double]]
        var settleProfiles: [String: TimeInterval]
    }

    private static func loadFromDisk(fileURL: URL) -> LoadedData {
        // An unreadable file, or one written by a newer schema, is moved aside by the loader
        // rather than ignored in place: the next save would otherwise overwrite the only copy.
        guard let file = PersistedFileLoader.load(
            store: "InjectTimingStore", fileURL: fileURL,
            decode: { data in
                let file = try JSONDecoder().decode(PersistedFile.self, from: data)
                guard file.version <= persistenceSchemaVersion else { throw CocoaError(.fileReadUnsupportedScheme) }
                return file
            }
        ).value else {
            return LoadedData(samples: [:], settleProfiles: [:])
        }
        var loadedSamples: [String: [Double]] = [:]
        for (bundle, values) in file.samples {
            guard !bundle.isEmpty else { continue }
            let clean = values.filter { $0 >= 0 && $0 <= maxPlausibleLatency }
            guard !clean.isEmpty else { continue }
            loadedSamples[bundle] = Array(clean.suffix(maxSamplesPerBundle))
        }
        var loadedProfiles: [String: TimeInterval] = [:]
        if let rawProfiles = file.settleProfiles {
            for (bundle, rawSeconds) in rawProfiles {
                guard !bundle.isEmpty, bundle != "nil",
                      let clamped = InjectTiming.clampedOptionalPostPasteSettle(rawSeconds) else {
                    continue
                }
                let key = AXWriteCapabilityStore.canonicalBundleID(bundle)
                loadedProfiles[key] = clamped
            }
        }
        return LoadedData(samples: loadedSamples, settleProfiles: loadedProfiles)
    }

    private static func saveToDisk(
        samples: [String: [Double]],
        settleProfiles: [String: TimeInterval],
        fileURL: URL
    ) {
        guard PersistedFileLoader.permitWrite(store: "InjectTimingStore", fileURL: fileURL) else { return }
        let file = PersistedFile(
            version: persistenceSchemaVersion,
            samples: samples,
            settleProfiles: settleProfiles.isEmpty ? nil : settleProfiles
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(file)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            DevTypeLog.inject.error(
                "[Inject] Failed to persist inject timing samples \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
        }
    }
}
