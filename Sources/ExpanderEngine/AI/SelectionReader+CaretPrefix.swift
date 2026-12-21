import ApplicationServices
import Cocoa
import Foundation

extension SelectionReader {

    /// Maximum number of characters read immediately before the caret for inline completion.
    public static let maxCaretPrefixCharacters = 512

    /// Where a caret prefix came from.
    public enum CaretPrefixSource: String, Equatable, Sendable {
        case accessibility
        case ringBuffer
    }

    /// Typed refusal when no safe caret prefix can be read.
    public enum CaretPrefixFailure: Equatable, Sendable {
        case accessibilityUntrusted
        case secureInputActive
        case appMuted(String)
        case noSourceApp
        case emptyPrefix

        public var diagnosticLabel: String {
            switch self {
            case .accessibilityUntrusted: return "accessibilityUntrusted"
            case .secureInputActive: return "secureInputActive"
            case .appMuted: return "appMuted"
            case .noSourceApp: return "noSourceApp"
            case .emptyPrefix: return "emptyPrefix"
            }
        }

        public var localizationKey: String {
            switch self {
            case .accessibilityUntrusted: return "ai.selection.fail.axUntrusted"
            case .secureInputActive: return "ai.selection.fail.secureInput"
            case .appMuted: return "ai.selection.fail.muted"
            case .noSourceApp: return "ai.complete.noContext"
            case .emptyPrefix: return "ai.complete.noContext"
            }
        }
    }

    /// Caret prefix text and provenance for inline completion.
    public struct CaretPrefixResult: Equatable, Sendable {
        public let text: String
        public let bundleID: String?
        public let source: CaretPrefixSource

        public init(
            text: String,
            bundleID: String?,
            source: CaretPrefixSource
        ) {
            self.text = text
            self.bundleID = bundleID
            self.source = source
        }
    }

    /// Result of an off-main caret-prefix read.
    public enum CaretPrefixOutcome: Equatable, Sendable {
        case prefix(CaretPrefixResult)
        case failure(CaretPrefixFailure)

        public var result: CaretPrefixResult? {
            if case .prefix(let value) = self { return value }
            return nil
        }
    }

    /// Reads up to `maxCaretPrefixCharacters` immediately preceding the caret off the main thread.
    ///
    /// Never synthesizes `Command+C` and never touches the clipboard. Refuses immediately when
    /// Secure Input is active, a secure text field is focused, the frontmost app is muted, or
    /// DevType itself is frontmost. Falls back to the live `CharacterRingBuffer` snapshot when
    /// AX returns unreadable or empty. `completion` always runs on the main queue.
    public static func readCaretPrefix(
        checker: AXContextChecker = .shared,
        muteStore: AppMuteStore = .shared,
        ringBufferFallback: @escaping @Sendable () -> String = { EventTapEngine.shared.ringBufferSnapshot() },
        completion: @escaping (CaretPrefixOutcome) -> Void
    ) {
        readCaretPrefix(
            checker: checker,
            muteStore: muteStore,
            ringBufferFallback: ringBufferFallback,
            platform: .live,
            completion: completion
        )
    }

    static func readCaretPrefix(
        checker: AXContextChecker,
        muteStore: AppMuteStore,
        ringBufferFallback: @escaping @Sendable () -> String,
        platform: Platform,
        completion: @escaping (CaretPrefixOutcome) -> Void
    ) {
        readOffMain(platform: platform, { frontmost in
            readCaretPrefixImpl(
                checker: checker,
                muteStore: muteStore,
                ringBufferFallback: ringBufferFallback,
                platform: platform,
                frontmost: frontmost
            )
        }, completion: completion)
    }

    // MARK: - Pure policy & range math (testable without AX)

    /// Computes the UTF-16 `CFRange` covering up to `maxCharacters` immediately preceding
    /// `caretLocation`. Returns `nil` when `caretLocation <= 0` or `maxCharacters <= 0`.
    static func prefixRange(
        caretLocation: Int,
        maxCharacters: Int = maxCaretPrefixCharacters
    ) -> CFRange? {
        guard caretLocation > 0, maxCharacters > 0 else { return nil }
        let start = max(0, caretLocation - maxCharacters)
        let length = caretLocation - start
        guard length > 0 else { return nil }
        return CFRange(location: start, length: length)
    }

    /// Trims a prefix string to at most the trailing `maxCharacters` characters.
    static func clampPrefix(
        _ text: String,
        maxCharacters: Int = maxCaretPrefixCharacters
    ) -> String {
        guard maxCharacters > 0 else { return "" }
        if text.count <= maxCharacters { return text }
        return String(text.suffix(maxCharacters))
    }

    /// Pure gate deciding whether a caret prefix is usable or refused.
    static func evaluateCaretPrefix(
        axTrusted: Bool,
        secureInputActive: Bool,
        secureFieldFocused: Bool,
        frontmostBundleID: String?,
        frontmostIsOwnProcess: Bool,
        axPrefix: String?,
        ringBufferPrefix: String?,
        isMuted: (String) -> Bool
    ) -> CaretPrefixOutcome {
        if secureInputActive || secureFieldFocused {
            return .failure(.secureInputActive)
        }
        if frontmostIsOwnProcess {
            return .failure(.noSourceApp)
        }
        if let bundleID = frontmostBundleID, !bundleID.isEmpty, isMuted(bundleID) {
            return .failure(.appMuted(bundleID))
        }
        if !axTrusted {
            return .failure(.accessibilityUntrusted)
        }
        if let axPrefix, !axPrefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .prefix(
                CaretPrefixResult(
                    text: clampPrefix(axPrefix),
                    bundleID: frontmostBundleID,
                    source: .accessibility
                )
            )
        }
        if let ringBufferPrefix,
           !ringBufferPrefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .prefix(
                CaretPrefixResult(
                    text: clampPrefix(ringBufferPrefix),
                    bundleID: frontmostBundleID,
                    source: .ringBuffer
                )
            )
        }
        return .failure(.emptyPrefix)
    }

    // MARK: - Off-main AX implementation

    private static func readCaretPrefixImpl(
        checker: AXContextChecker,
        muteStore: AppMuteStore,
        ringBufferFallback: () -> String,
        platform: Platform,
        frontmost: FrontmostApp
    ) -> CaretPrefixOutcome {
        let started = Date()
        let deadline = started.addingTimeInterval(readBudgetSeconds)

        let axTrusted = platform.isAXTrusted(checker)
        let secureInput = platform.isSecureInputActive()
        let frontmostBundleID = frontmost.bundleID
        let frontmostPID = frontmost.pid
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let frontmostIsOwnProcess = frontmostPID == ownPID

        // Fast fail before any AX IPC when a hard block already applies.
        if secureInput {
            return .failure(.secureInputActive)
        }
        if frontmostIsOwnProcess {
            return .failure(.noSourceApp)
        }
        if let frontmostBundleID, !frontmostBundleID.isEmpty, muteStore.isMuted(frontmostBundleID) {
            return .failure(.appMuted(frontmostBundleID))
        }
        if !axTrusted {
            return .failure(.accessibilityUntrusted)
        }

        var secureFieldFocused = false
        var axPrefix: String?

        let probe = checker.probeFocusedElements(
            activateManualAccessibilityIfEmpty: true,
            frontmostPID: frontmostPID ?? 0,
            deadline: deadline
        )

        for element in probe.candidates {
            guard Date() < deadline else { break }
            if platform.isElementSecure(checker, element) {
                secureFieldFocused = true
                break
            }
            if let read = readCaretPrefixFromElement(element, deadline: deadline) {
                axPrefix = read
                break
            }
        }

        if !secureFieldFocused, axPrefix == nil, Date() < deadline {
            for element in probe.candidates {
                for ancestor in ancestors(of: element) {
                    guard Date() < deadline else { break }
                    if platform.isElementSecure(checker, ancestor) {
                        secureFieldFocused = true
                        break
                    }
                    if let read = readCaretPrefixFromElement(ancestor, deadline: deadline) {
                        axPrefix = read
                        break
                    }
                }
                if secureFieldFocused || axPrefix != nil { break }
            }
        }

        // Re-check Secure Input live before falling back to the ring buffer.
        let secureNow = secureFieldFocused || platform.isSecureInputActive()
        let fallback = (axPrefix == nil && !secureNow) ? ringBufferFallback() : nil

        let outcome = evaluateCaretPrefix(
            axTrusted: axTrusted,
            secureInputActive: secureNow,
            secureFieldFocused: secureFieldFocused,
            frontmostBundleID: frontmostBundleID,
            frontmostIsOwnProcess: frontmostIsOwnProcess,
            axPrefix: axPrefix,
            ringBufferPrefix: fallback,
            isMuted: { muteStore.isMuted($0) }
        )

        let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
        let safeBundleID = DevTypeLog.boundedPublicIdentifier(frontmostBundleID, label: "bundleID")
        switch outcome {
        case .prefix(let result):
            DevTypeLog.selection.info(
                "[Selection] caretPrefix outcome=\(result.source.rawValue, privacy: .public) app=\(safeBundleID, privacy: .public) chars=\(result.text.count, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)"
            )
        case .failure(let failure):
            DevTypeLog.selection.info(
                "[Selection] caretPrefix outcome=\(failure.diagnosticLabel, privacy: .public) app=\(safeBundleID, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)"
            )
        }
        return outcome
    }

    private static func readCaretPrefixFromElement(
        _ element: AXUIElement,
        deadline: Date
    ) -> String? {
        AXContextChecker.applyMessagingTimeout(to: element)
        guard Date() < deadline else { return nil }

        var rangeRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &rangeRef
        )
        guard status == .success,
              let rangeRef,
              CFGetTypeID(rangeRef) == AXValueGetTypeID() else {
            return nil
        }

        let axRange = unsafeBitCast(rangeRef, to: AXValue.self)
        var selectedRange = CFRange(location: 0, length: 0)
        guard AXValueGetValue(axRange, .cfRange, &selectedRange),
              var preceding = prefixRange(caretLocation: selectedRange.location),
              let prefixAXRange = AXValueCreate(.cfRange, &preceding) else {
            return nil
        }

        if let plain = copyStringForRange(element, prefixAXRange, attributed: false),
           !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return clampPrefix(plain)
        }
        guard Date() < deadline else { return nil }

        if let attributed = copyStringForRange(element, prefixAXRange, attributed: true),
           !attributed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return clampPrefix(attributed)
        }
        guard Date() < deadline else { return nil }

        if let sliced = copyValueSubstring(element, prefixAXRange),
           !sliced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return clampPrefix(sliced)
        }
        return nil
    }
}
