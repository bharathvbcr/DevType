import Foundation

/// Exclusive audio session ownership classes managed by `VoiceAudioSessionArbiter`.
public enum VoiceAudioLeaseKind: String, Equatable, Hashable, Sendable, CaseIterable {
    /// Active microphone capture / voice dictation. Highest priority; preempts speech playback
    /// and blocks speech playback from starting until dictation finishes.
    case dictation
    /// Live text-to-speech playback (Speak Selection, Command Palette, Snippet Editor audition).
    case liveSpeech
    /// HUD-suppressed Voice Preferences preview playback.
    case preferencesPreview
}

/// Token representing an active exclusive audio lease granted by `VoiceAudioSessionArbiter`.
public struct VoiceAudioLease: Equatable, Hashable, Sendable {
    public let id: UUID
    public let kind: VoiceAudioLeaseKind
    public let generation: UInt64

    public init(id: UUID = UUID(), kind: VoiceAudioLeaseKind, generation: UInt64) {
        self.id = id
        self.kind = kind
        self.generation = generation
    }
}

/// Deterministic single-owner audio session arbiter coordinating dictation, live speech,
/// and Preferences voice preview without blocking the main thread.
///
/// Ownership policy:
/// - `dictation` holds highest priority: it preempts `liveSpeech`, `preferencesPreview`, and
///   any prior `dictation` lease, awaiting the previous owner's `onRevoke` callback to finish
///   before granting the new lease.
/// - `liveSpeech` and `preferencesPreview` preempt each other (and prior leases of the same
///   kind), awaiting `onRevoke` before granting.
/// - While `dictation` holds the active lease (or is awaiting preemption), requests for
///   `liveSpeech` or `preferencesPreview` are deterministically refused (`nil`).
public actor VoiceAudioSessionArbiter {
    public static let shared = VoiceAudioSessionArbiter()

    private struct ActiveEntry {
        let lease: VoiceAudioLease
        let onRevoke: @Sendable () async -> Void
    }

    private var activeEntry: ActiveEntry?
    private var nextGeneration: UInt64 = 0
    private var claimSequence: UInt64 = 0
    private var pendingDictationClaims: Int = 0
    private var activeRevocationTask: Task<Void, Never>?

    public init() {}

    /// Currently active audio lease, if any.
    public var currentLease: VoiceAudioLease? {
        activeEntry?.lease
    }

    /// Kind of the currently active audio lease, if any.
    public var activeKind: VoiceAudioLeaseKind? {
        activeEntry?.lease.kind
    }

    /// Attempts to acquire an exclusive audio lease of `kind`.
    ///
    /// If another lease is active and may be preempted, its `onRevoke` callback is awaited to
    /// completion before the new lease is granted. Returns `nil` if `kind` is refused under the
    /// ownership policy (e.g., speech requested while dictation holds priority) or if a newer
    /// acquisition / `revokeAll()` supersedes this request while revocation is in flight.
    public func acquire(
        _ kind: VoiceAudioLeaseKind,
        onRevoke: @escaping @Sendable () async -> Void
    ) async -> VoiceAudioLease? {
        if kind != .dictation {
            if activeEntry?.lease.kind == .dictation || pendingDictationClaims > 0 {
                return nil
            }
        }

        if kind == .dictation {
            pendingDictationClaims += 1
        }
        defer {
            if kind == .dictation {
                pendingDictationClaims = max(0, pendingDictationClaims - 1)
            }
        }

        claimSequence &+= 1
        let mySequence = claimSequence

        // Chain behind any in-flight revocation and revoke the currently active lease (if any)
        // so audio hardware is never shared concurrently across a handoff.
        let displaced = activeEntry
        activeEntry = nil

        let priorTask = activeRevocationTask
        if priorTask != nil || displaced != nil {
            let revocationTask = Task {
                await priorTask?.value
                if let displaced {
                    await displaced.onRevoke()
                }
            }
            activeRevocationTask = revocationTask
            await revocationTask.value
            if activeRevocationTask == revocationTask {
                activeRevocationTask = nil
            }
        }

        // Re-check after suspension: if `revokeAll()` or a superseding acquisition ran while we
        // were awaiting revocation, do not grant a stale lease.
        guard claimSequence == mySequence else {
            return nil
        }
        if kind != .dictation && (activeEntry?.lease.kind == .dictation || pendingDictationClaims > 0) {
            return nil
        }

        nextGeneration &+= 1
        let lease = VoiceAudioLease(kind: kind, generation: nextGeneration)
        activeEntry = ActiveEntry(lease: lease, onRevoke: onRevoke)
        return lease
    }

    /// Releases `lease` if it is still the active lease. Releasing a stale or already-revoked
    /// lease is a safe no-op.
    public func release(_ lease: VoiceAudioLease) {
        guard activeEntry?.lease == lease else { return }
        activeEntry = nil
    }

    /// Revokes the active lease if its kind matches `kind`, awaiting its `onRevoke` callback.
    public func revoke(kind: VoiceAudioLeaseKind) async {
        guard let entry = activeEntry, entry.lease.kind == kind else { return }
        claimSequence &+= 1
        activeEntry = nil
        await runRevocation(entry)
    }

    /// Revokes any active lease and invalidates any in-flight acquisition (e.g. on system sleep,
    /// display sleep, user switch, or screen lock), awaiting revocation completion.
    public func revokeAll() async {
        claimSequence &+= 1
        let displaced = activeEntry
        activeEntry = nil
        await runRevocation(displaced)
    }

    private func runRevocation(_ displaced: ActiveEntry?) async {
        let priorTask = activeRevocationTask
        guard priorTask != nil || displaced != nil else { return }
        let revocationTask = Task {
            await priorTask?.value
            if let displaced {
                await displaced.onRevoke()
            }
        }
        activeRevocationTask = revocationTask
        await revocationTask.value
        if activeRevocationTask == revocationTask {
            activeRevocationTask = nil
        }
    }
}
