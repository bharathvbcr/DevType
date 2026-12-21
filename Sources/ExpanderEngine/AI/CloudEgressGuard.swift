import CryptoKit
import Foundation

// MARK: - Ephemeral Touch ID Secret Fingerprint Ledger

/// In-memory-only ephemeral ledger of HMAC-SHA256 fingerprints for recently decrypted Touch ID
/// secrets. Never persists to disk, never stores raw secret bytes, expires entries after 15
/// minutes, and purges immediately (rotating its per-session key) on `BiometricGate` lock or
/// app termination.
public final class RecentSecretFingerprintLedger: @unchecked Sendable {
    public static let shared = RecentSecretFingerprintLedger()

    /// Default retention window for recent secret fingerprints (15 minutes).
    public static let defaultTTL: TimeInterval = 15 * 60

    /// Minimum character count eligible for substring fingerprinting so short trivial values
    /// do not trigger false positives in unrelated prose.
    static let minimumFingerprintLength = 6

    /// Upper bound on retained entries so pathological sessions stay bounded in memory.
    static let maximumEntries = 128

    private struct Entry: Sendable {
        let digest: Data
        let utf8Length: Int
        let characterLength: Int
        let expiresAt: Date
    }

    private let lock = UnfairLock()
    private let ttl: TimeInterval
    private let now: @Sendable () -> Date
    private var sessionKey: SymmetricKey
    private var entries: [Entry] = []

    public init(
        ttl: TimeInterval = RecentSecretFingerprintLedger.defaultTTL,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.ttl = max(1, ttl)
        self.now = now
        self.sessionKey = SymmetricKey(size: .bits256)
    }

    /// Records HMAC-SHA256 fingerprints for a decrypted secret (full value and trimmed form).
    /// Raw secret bytes are never retained.
    public func recordSecret(_ secret: String) {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= Self.minimumFingerprintLength else { return }

        var candidates: [String] = [trimmed]
        if secret != trimmed, secret.count >= Self.minimumFingerprintLength {
            candidates.append(secret)
        }
        for line in trimmed.split(whereSeparator: \.isNewline) {
            let lineTrimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if lineTrimmed.count >= Self.minimumFingerprintLength, !candidates.contains(lineTrimmed) {
                candidates.append(lineTrimmed)
            }
        }

        let currentTime = now()
        let expiresAt = currentTime.addingTimeInterval(ttl)

        lock.withLock {
            pruneExpiredLocked(at: currentTime)
            for candidate in candidates {
                let utf8 = Data(candidate.utf8)
                let digest = Self.hmacDigest(utf8, key: sessionKey)
                if let existingIndex = entries.firstIndex(where: { $0.digest == digest }) {
                    entries[existingIndex] = Entry(
                        digest: digest,
                        utf8Length: utf8.count,
                        characterLength: candidate.count,
                        expiresAt: expiresAt
                    )
                } else {
                    entries.append(
                        Entry(
                            digest: digest,
                            utf8Length: utf8.count,
                            characterLength: candidate.count,
                            expiresAt: expiresAt
                        )
                    )
                }
            }
            if entries.count > Self.maximumEntries {
                entries.removeFirst(entries.count - Self.maximumEntries)
            }
        }
    }

    /// Returns `true` when `text` equals or contains any active unexpired secret fingerprint.
    public func containsSecret(in text: String) -> Bool {
        guard text.count >= Self.minimumFingerprintLength else { return false }

        let currentTime = now()
        let snapshot: (key: SymmetricKey, entries: [Entry]) = lock.withLock {
            pruneExpiredLocked(at: currentTime)
            return (sessionKey, entries)
        }
        guard !snapshot.entries.isEmpty else { return false }

        let activeDigests = Set(snapshot.entries.map(\.digest))
        let targetUTF8Lengths = Set(snapshot.entries.map(\.utf8Length))

        // 1. Direct full-string and trimmed check.
        if Self.matches(text, digests: activeDigests, key: snapshot.key) {
            return true
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != text, Self.matches(trimmed, digests: activeDigests, key: snapshot.key) {
            return true
        }

        // 2. Check structured segments (lines, whitespace tokens, key=value rhs, quoted runs).
        for candidate in Self.candidateSegments(in: text) {
            let utf8 = Data(candidate.utf8)
            guard targetUTF8Lengths.contains(utf8.count) else { continue }
            if activeDigests.contains(Self.hmacDigest(utf8, key: snapshot.key)) {
                return true
            }
        }

        // 3. Exact UTF-8 length sliding window over bounded inputs so secrets embedded without
        //    surrounding whitespace (e.g. inside URLs or JSON) are still caught.
        let textBytes = Array(text.utf8)
        let maxWindowScanBytes = 32_768
        guard textBytes.count <= maxWindowScanBytes else { return false }

        let sortedLengths = targetUTF8Lengths.sorted()
        for length in sortedLengths where length <= textBytes.count {
            let maxStart = textBytes.count - length
            for start in 0...maxStart {
                let slice = Data(textBytes[start..<(start + length)])
                if activeDigests.contains(Self.hmacDigest(slice, key: snapshot.key)) {
                    return true
                }
            }
        }
        return false
    }

    /// Number of currently active (non-expired) fingerprints. Diagnostics/tests only.
    public var activeCount: Int {
        let currentTime = now()
        return lock.withLock {
            pruneExpiredLocked(at: currentTime)
            return entries.count
        }
    }

    /// Immediately clears all recorded fingerprints and rotates the ephemeral HMAC key.
    public func purgeAll() {
        lock.withLock {
            entries.removeAll(keepingCapacity: false)
            sessionKey = SymmetricKey(size: .bits256)
        }
    }

    private func pruneExpiredLocked(at currentTime: Date) {
        entries.removeAll { $0.expiresAt <= currentTime }
    }

    private static func matches(_ candidate: String, digests: Set<Data>, key: SymmetricKey) -> Bool {
        guard candidate.count >= minimumFingerprintLength else { return false }
        let digest = hmacDigest(Data(candidate.utf8), key: key)
        return digests.contains(digest)
    }

    private static func hmacDigest(_ data: Data, key: SymmetricKey) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: key)
        return Data(mac)
    }

    private static func candidateSegments(in text: String) -> [String] {
        var segments: [String] = []
        var seen = Set<String>()
        func add(_ value: Substring) {
            let str = String(value)
            guard str.count >= minimumFingerprintLength, seen.insert(str).inserted else { return }
            segments.append(str)
        }

        for line in text.split(whereSeparator: \.isNewline) {
            add(line)
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            if trimmedLine.count >= minimumFingerprintLength, seen.insert(trimmedLine).inserted {
                segments.append(trimmedLine)
            }
            for token in line.split(whereSeparator: { $0.isWhitespace }) {
                add(token)
                let stripped = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`,;()[]{}<>"))
                if stripped.count >= minimumFingerprintLength, seen.insert(stripped).inserted {
                    segments.append(stripped)
                }
                if let eqIndex = stripped.firstIndex(of: "=") {
                    let rhs = stripped[stripped.index(after: eqIndex)...]
                    add(rhs)
                } else if let colonIndex = stripped.firstIndex(of: ":") {
                    let rhs = stripped[stripped.index(after: colonIndex)...]
                    add(rhs)
                }
            }
        }
        return segments
    }
}

// MARK: - Cloud Egress Inspection Models

/// Category of sensitive content flagged for interactive pre-send consent.
public enum CloudEgressFindingCategory: String, Equatable, Hashable, Sendable, CaseIterable {
    case email
    case phoneNumber
    case creditCard
    case ssn
    case apiKeyOrToken
    case credentialAssignment

    public var placeholderPrefix: String {
        switch self {
        case .email: return "EMAIL"
        case .phoneNumber: return "PHONE"
        case .creditCard: return "CARD"
        case .ssn: return "SSN"
        case .apiKeyOrToken: return "TOKEN"
        case .credentialAssignment: return "CREDENTIAL"
        }
    }

    public var localizationKey: String {
        switch self {
        case .email: return "ai.egress.category.email"
        case .phoneNumber: return "ai.egress.category.phoneNumber"
        case .creditCard: return "ai.egress.category.creditCard"
        case .ssn: return "ai.egress.category.ssn"
        case .apiKeyOrToken: return "ai.egress.category.apiKeyOrToken"
        case .credentialAssignment: return "ai.egress.category.credentialAssignment"
        }
    }
}

/// One detected PII or ambiguous credential span in an outgoing cloud payload.
/// Stores only category, UTF-16 offset/length, and deterministic mask placeholder — never the raw text.
public struct CloudEgressFinding: Equatable, Sendable {
    public let category: CloudEgressFindingCategory
    public let utf16Location: Int
    public let utf16Length: Int
    public let placeholder: String

    public init(
        category: CloudEgressFindingCategory,
        utf16Location: Int,
        utf16Length: Int,
        placeholder: String
    ) {
        self.category = category
        self.utf16Location = utf16Location
        self.utf16Length = utf16Length
        self.placeholder = placeholder
    }

    public var nsRange: NSRange {
        NSRange(location: utf16Location, length: utf16Length)
    }
}

/// Hard-block reason that refuses cloud egress immediately with no cloud override.
public enum CloudEgressBlockReason: String, Equatable, Sendable, CaseIterable {
    case recentTouchIDSecret
    case privateKeyBlock
    case blockedApp

    public var localizationKey: String {
        switch self {
        case .recentTouchIDSecret: return "ai.error.egressBlocked.touchIDSecret"
        case .privateKeyBlock: return "ai.error.egressBlocked.privateKey"
        case .blockedApp: return "ai.error.egressBlocked.blockedApp"
        }
    }
}

/// Classification result from `CloudEgressInspector` before any remote dispatch.
public enum CloudEgressVerdict: Equatable, Sendable {
    case clean
    case requiresConsent([CloudEgressFinding])
    case hardBlocked(CloudEgressBlockReason)
}

// MARK: - Cloud Egress Inspector

/// Pre-egress classifier that inspects outgoing cloud payloads before any byte leaves the Mac.
///
/// Order of evaluation (strict fail-closed):
/// 1. Per-app / global cloud egress policy (`AppRuleStore`) -> `.hardBlocked(.blockedApp)`
/// 2. PEM private key blocks -> `.hardBlocked(.privateKeyBlock)`
/// 3. Ephemeral Touch ID secret fingerprints (`RecentSecretFingerprintLedger`) -> `.hardBlocked(.recentTouchIDSecret)`
/// 4. PII & ambiguous credential patterns -> `.requiresConsent(findings)`
/// 5. Otherwise -> `.clean`
public enum CloudEgressInspector {
    private static let privateKeyRegex = try? NSRegularExpression(
        pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#,
        options: []
    )

    private static let emailRegex = try? NSRegularExpression(
        pattern: #"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b"#,
        options: []
    )

    private static let phoneRegex = try? NSRegularExpression(
        pattern: #"(?:(?:\+\d{1,3}[\s\-.]?)|(?:\(\d{3}\)[\s\-.]?))(?:\d{3}[\s\-.]?\d{4}|\d{2,4}[\s\-.]?\d{3,4}[\s\-.]?\d{3,4})\b|\b\d{3}[\s\-.]\d{3}[\s\-.]\d{4}\b"#,
        options: []
    )

    private static let ssnRegex = try? NSRegularExpression(
        pattern: #"\b(?!000|666|9\d\d)\d{3}-(?!00)\d{2}-(?!0000)\d{4}\b"#,
        options: []
    )

    private static let creditCardRegex = try? NSRegularExpression(
        pattern: #"\b(?:\d[ \-]?){13,19}\b"#,
        options: []
    )

    private static let apiKeyRegex = try? NSRegularExpression(
        pattern: #"\b(?:sk-[A-Za-z0-9_\-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z\-_]{35}|xox[baprs]-[0-9A-Za-z\-]{10,}|Bearer\s+[A-Za-z0-9\-._~+/]+=*)\b"#,
        options: []
    )

    private static let credentialAssignmentRegex = try? NSRegularExpression(
        pattern: #"(?i)\b(?:password|passwd|pwd|api[_\-]?key|secret[_\-]?key|access[_\-]?token|auth[_\-]?token|client[_\-]?secret)\s*[:=]\s*["']?([^\s"'`,;]{6,})["']?"#,
        options: []
    )

    /// Inspects an outgoing cloud transform payload and returns a deterministic verdict.
    public static func inspect(
        input: String,
        customInstructions: String? = nil,
        sourceBundleID: String? = nil,
        pageHost: String? = nil,
        appRuleStore: AppRuleStore = .shared,
        secretLedger: RecentSecretFingerprintLedger = .shared
    ) -> CloudEgressVerdict {
        if !appRuleStore.isCloudEgressAllowed(forBundleID: sourceBundleID, pageHost: pageHost) {
            return .hardBlocked(.blockedApp)
        }

        if containsPrivateKeyBlock(input)
            || (customInstructions.map(containsPrivateKeyBlock) ?? false) {
            return .hardBlocked(.privateKeyBlock)
        }

        if secretLedger.containsSecret(in: input)
            || (customInstructions.map { secretLedger.containsSecret(in: $0) } ?? false) {
            return .hardBlocked(.recentTouchIDSecret)
        }

        let findings = detectFindings(in: input)
        if !findings.isEmpty {
            return .requiresConsent(findings)
        }

        return .clean
    }

    /// Replaces each finding's span in `text` with its deterministic placeholder (e.g. `[EMAIL_1]`).
    /// Masked sends remain visibly masked; automatic post-response re-hydration is intentionally omitted.
    public static func mask(_ text: String, findings: [CloudEgressFinding]) -> String {
        guard !findings.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        let sorted = findings.sorted { lhs, rhs in
            if lhs.utf16Location != rhs.utf16Location {
                return lhs.utf16Location > rhs.utf16Location
            }
            return lhs.utf16Length > rhs.utf16Length
        }
        var lastAppliedStart = Int.max
        for finding in sorted {
            let range = finding.nsRange
            guard range.location >= 0,
                  range.length > 0,
                  range.location + range.length <= mutable.length,
                  range.location + range.length <= lastAppliedStart else {
                continue
            }
            mutable.replaceCharacters(in: range, with: finding.placeholder)
            lastAppliedStart = range.location
        }
        return mutable as String
    }

    /// Content-free diagnostic summary containing only verdict, category names, and counts — never raw spans.
    public static func diagnosticSummary(verdict: CloudEgressVerdict) -> String {
        switch verdict {
        case .clean:
            return "clean"
        case .hardBlocked(let reason):
            return "hardBlocked:\(reason.rawValue)"
        case .requiresConsent(let findings):
            var counts: [CloudEgressFindingCategory: Int] = [:]
            for finding in findings {
                counts[finding.category, default: 0] += 1
            }
            let summary = CloudEgressFindingCategory.allCases
                .compactMap { category -> String? in
                    guard let count = counts[category], count > 0 else { return nil }
                    return "\(category.rawValue)=\(count)"
                }
                .joined(separator: ",")
            return "requiresConsent:\(summary)"
        }
    }

    private static func containsPrivateKeyBlock(_ text: String) -> Bool {
        guard let regex = privateKeyRegex else { return false }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        return regex.firstMatch(in: text, options: [], range: fullRange) != nil
    }

    private static func detectFindings(in text: String) -> [CloudEgressFinding] {
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        guard fullRange.length > 0 else { return [] }

        var rawMatches: [(category: CloudEgressFindingCategory, range: NSRange)] = []

        func collect(_ regex: NSRegularExpression?, category: CloudEgressFindingCategory, filter: ((String) -> Bool)? = nil) {
            guard let regex else { return }
            for match in regex.matches(in: text, options: [], range: fullRange) {
                guard match.range.length > 0 else { continue }
                if let filter {
                    let snippet = nsText.substring(with: match.range)
                    guard filter(snippet) else { continue }
                }
                rawMatches.append((category, match.range))
            }
        }

        collect(apiKeyRegex, category: .apiKeyOrToken)
        collect(credentialAssignmentRegex, category: .credentialAssignment)
        collect(emailRegex, category: .email)
        collect(ssnRegex, category: .ssn)
        collect(creditCardRegex, category: .creditCard, filter: isValidLuhnCandidate)
        collect(phoneRegex, category: .phoneNumber, filter: isPlausiblePhoneNumber)

        // Sort by start offset ascending, then longest match first, and drop overlapping ranges.
        rawMatches.sort { lhs, rhs in
            if lhs.range.location != rhs.range.location {
                return lhs.range.location < rhs.range.location
            }
            return lhs.range.length > rhs.range.length
        }

        var accepted: [(category: CloudEgressFindingCategory, range: NSRange)] = []
        var occupiedEnd = 0
        for match in rawMatches {
            if match.range.location < occupiedEnd { continue }
            accepted.append(match)
            occupiedEnd = match.range.location + match.range.length
        }

        var categoryCounters: [CloudEgressFindingCategory: Int] = [:]
        return accepted.map { match in
            let nextIndex = (categoryCounters[match.category] ?? 0) + 1
            categoryCounters[match.category] = nextIndex
            return CloudEgressFinding(
                category: match.category,
                utf16Location: match.range.location,
                utf16Length: match.range.length,
                placeholder: "[\(match.category.placeholderPrefix)_\(nextIndex)]"
            )
        }
    }

    private static func isValidLuhnCandidate(_ raw: String) -> Bool {
        let digits = raw.compactMap(\.wholeNumberValue)
        guard digits.count >= 13, digits.count <= 19 else { return false }
        var sum = 0
        let parity = digits.count % 2
        for (index, digit) in digits.enumerated() {
            var value = digit
            if index % 2 == parity {
                value *= 2
                if value > 9 { value -= 9 }
            }
            sum += value
        }
        return sum % 10 == 0
    }

    private static func isPlausiblePhoneNumber(_ raw: String) -> Bool {
        let digitCount = raw.filter(\.isNumber).count
        return digitCount >= 10 && digitCount <= 15
    }
}
