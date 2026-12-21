import CryptoKit
import Foundation

/// Strictly in-RAM, TTL-bounded ledger of keyed HMAC-SHA256 fingerprints for recently
/// decrypted or copied Touch ID secrets.
///
/// Never stores plaintext secrets, never writes to disk, and rotates its random 256-bit
/// session key on `clear()` (called on app quit and `BiometricGate` lock events).
public final class RecentSecretFingerprintLedger: @unchecked Sendable {
    public static let shared = RecentSecretFingerprintLedger()

    /// Default entry lifetime (15 minutes).
    public static let defaultTTL: TimeInterval = 15 * 60

    /// Minimum secret length fingerprinted; shorter strings would collide with ordinary prose.
    public static let minimumSecretLength = 4

    /// Maximum secret length scanned via sliding window to bound latency well under 15 ms.
    public static let maximumSlidingWindowLength = 256

    /// Maximum distinct fingerprints retained in RAM at once.
    public static let maximumEntries = 256

    private struct Entry {
        let digest: Data
        let utf8ByteCount: Int
        let expiresAt: Date
    }

    private let lock = UnfairLock()
    private let ttl: TimeInterval
    private let nowProvider: @Sendable () -> Date
    private var key: SymmetricKey
    private var entries: [Entry] = []

    public init(
        ttl: TimeInterval = RecentSecretFingerprintLedger.defaultTTL,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.ttl = max(1, ttl)
        self.nowProvider = nowProvider
        self.key = SymmetricKey(size: .bits256)
    }

    /// Number of currently active (non-expired) fingerprints in RAM.
    public var activeCount: Int {
        let now = nowProvider()
        return lock.withLock {
            pruneExpiredLocked(now: now)
            return entries.count
        }
    }

    /// Records a decrypted or copied Touch ID secret as a keyed HMAC-SHA256 digest.
    /// Plaintext is discarded immediately after computing the digest.
    public func record(secret: String) {
        let now = nowProvider()
        let expiresAt = now.addingTimeInterval(ttl)
        var candidates: [String] = []
        if secret.utf8.count >= Self.minimumSecretLength {
            candidates.append(secret)
        }
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.utf8.count >= Self.minimumSecretLength, trimmed != secret {
            candidates.append(trimmed)
        }
        guard !candidates.isEmpty else { return }

        lock.withLock {
            pruneExpiredLocked(now: now)
            for candidate in candidates {
                let bytes = Data(candidate.utf8)
                let digest = Self.hmacDigest(for: bytes, key: key)
                entries.removeAll { $0.digest == digest }
                entries.append(Entry(digest: digest, utf8ByteCount: bytes.count, expiresAt: expiresAt))
            }
            if entries.count > Self.maximumEntries {
                entries.removeFirst(entries.count - Self.maximumEntries)
            }
        }
    }

    /// Returns `true` if `text` contains any non-expired Touch ID secret recorded in this session.
    ///
    /// Checks exact text, whitespace/delimiter-separated tokens, and bounded UTF-8 byte windows
    /// matching active secret lengths so both standalone and embedded pasted secrets are caught
    /// deterministically in sub-millisecond time for typical selections.
    public func containsRecordedSecret(in text: String) -> Bool {
        guard text.utf8.count >= Self.minimumSecretLength else { return false }
        let now = nowProvider()
        let snapshot: (key: SymmetricKey, digests: Set<Data>, lengths: [Int]) = lock.withLock {
            pruneExpiredLocked(now: now)
            guard !entries.isEmpty else {
                return (key, [], [])
            }
            let digestSet = Set(entries.map(\.digest))
            let uniqueLengths = Array(Set(entries.map(\.utf8ByteCount))).sorted()
            return (key, digestSet, uniqueLengths)
        }
        guard !snapshot.digests.isEmpty else { return false }

        let utf8 = Array(text.utf8)
        let textCount = utf8.count

        // 1. Exact full-text match.
        if snapshot.lengths.contains(textCount) {
            let fullDigest = Self.hmacDigest(for: Data(utf8), key: snapshot.key)
            if snapshot.digests.contains(fullDigest) {
                return true
            }
        }

        // 2. Token-boundary scan (fast path for secrets pasted in sentences, JSON, env vars, etc.).
        if matchByTokens(utf8: utf8, key: snapshot.key, digests: snapshot.digests, lengths: Set(snapshot.lengths)) {
            return true
        }

        // 3. Bounded sliding window for secrets containing spaces or embedded without delimiters.
        // Cap total scanned bytes so pathological 200 KB inputs stay well below 15 ms.
        let maxScanBytes = min(textCount, 16_384)
        for length in snapshot.lengths where length <= Self.maximumSlidingWindowLength && length <= maxScanBytes {
            let lastStart = maxScanBytes - length
            if lastStart < 0 { continue }
            for start in 0...lastStart {
                let slice = Data(utf8[start..<(start + length)])
                if snapshot.digests.contains(Self.hmacDigest(for: slice, key: snapshot.key)) {
                    return true
                }
            }
        }

        return false
    }

    /// Removes all recorded fingerprints and rotates the per-session HMAC key.
    public func clear() {
        lock.withLock {
            entries.removeAll(keepingCapacity: false)
            key = SymmetricKey(size: .bits256)
        }
    }

    private func pruneExpiredLocked(now: Date) {
        entries.removeAll { $0.expiresAt <= now }
    }

    private static func hmacDigest(for data: Data, key: SymmetricKey) -> Data {
        let code = HMAC<SHA256>.authenticationCode(for: data, using: key)
        return Data(code)
    }

    private func matchByTokens(
        utf8: [UInt8],
        key: SymmetricKey,
        digests: Set<Data>,
        lengths: Set<Int>
    ) -> Bool {
        let count = utf8.count
        var index = 0
        while index < count {
            while index < count, Self.isTokenSeparator(utf8[index]) {
                index += 1
            }
            let start = index
            while index < count, !Self.isTokenSeparator(utf8[index]) {
                index += 1
            }
            let tokenLength = index - start
            if lengths.contains(tokenLength) {
                let slice = Data(utf8[start..<index])
                if digests.contains(Self.hmacDigest(for: slice, key: key)) {
                    return true
                }
            }
            // Also check stripping surrounding quotes/brackets/punctuation common in prose.
            var trimmedStart = start
            var trimmedEnd = index
            while trimmedStart < trimmedEnd, Self.isWrappingPunctuation(utf8[trimmedStart]) {
                trimmedStart += 1
            }
            while trimmedEnd > trimmedStart, Self.isWrappingPunctuation(utf8[trimmedEnd - 1]) {
                trimmedEnd -= 1
            }
            let trimmedLength = trimmedEnd - trimmedStart
            if trimmedLength != tokenLength, lengths.contains(trimmedLength) {
                let slice = Data(utf8[trimmedStart..<trimmedEnd])
                if digests.contains(Self.hmacDigest(for: slice, key: key)) {
                    return true
                }
            }
        }
        return false
    }

    private static func isTokenSeparator(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x09, 0x0A, 0x0D, 0x20: // \t, \n, \r, space
            return true
        default:
            return false
        }
    }

    private static func isWrappingPunctuation(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x22, 0x27, 0x28, 0x29, 0x2C, 0x2E, 0x3A, 0x3B, 0x3C, 0x3E, 0x5B, 0x5D, 0x60, 0x7B, 0x7D:
            // " ' ( ) , . : ; < > [ ] ` { }
            return true
        default:
            return false
        }
    }
}
