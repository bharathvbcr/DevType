import AppKit
import Foundation

/// Narrow pasteboard surface used to fault-inject every write result. `NSPasteboard` reports
/// failures as booleans; ignoring those values turns a cleared clipboard into a false “Copied”.
protocol SecretPasteboardWriting: AnyObject {
    var changeCount: Int { get }
    @discardableResult func prepareForNewContents(with options: NSPasteboard.ContentsOptions) -> Int
    func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool
    func setData(_ data: Data?, forType dataType: NSPasteboard.PasteboardType) -> Bool
}

extension NSPasteboard: SecretPasteboardWriting {}

/// Puts a secret on the pasteboard for a manual ⌘V, and takes it off again.
///
/// This is the path that works when nothing else does. While a password field holds focus, macOS
/// Secure Event Input withholds keyboard events from every event tap *and* from hotkey
/// registration (TN2150), so DevType can neither see a typed trigger nor be summoned by a chord.
/// A menu-bar click needs neither: the menu is driven by the mouse, and the clipboard write is an
/// ordinary API call rather than a synthesised keystroke. The user then presses ⌘V themselves,
/// which is their own keystroke going to their own app — nothing DevType has to intercept.
///
/// The cost is that the value sits on the pasteboard, so this class exists mainly to bound that:
/// marked concealed for clipboard managers, and cleared on a timer that refuses to clear anything
/// the user copied afterwards.
public final class SecretClipboard {
    public static let shared = SecretClipboard()

    /// How long a copied secret stays on the pasteboard before being cleared.
    ///
    /// Long enough to switch apps, click the field and paste — including a slow first attempt in a
    /// browser that re-prompts for the account. Short enough that walking away from the machine
    /// does not leave a password on the clipboard for the rest of the day. The clear is also
    /// forced at quit; a timer alone would leave the value behind on a crash.
    public static let defaultClearAfter: TimeInterval = 90

    /// Result of a scheduled clear, so the caller can report honestly instead of assuming.
    public enum ClearOutcome: String, Equatable, Sendable {
        /// Our payload was still there and has been removed.
        case cleared
        /// The user (or another app) copied something afterwards. Left strictly alone.
        case supersededByUser
        /// Nothing was outstanding.
        case nothingToClear
    }

    public enum CopyOutcome: Equatable, Sendable {
        case copied(clearAt: Date)
        case empty
        case writeFailed

        public var didCopy: Bool {
            if case .copied = self { return true }
            return false
        }
    }

    /// Lifecycle events emitted on the main queue. Never carries secret values.
    public enum Event: Equatable, Sendable {
        case copied(clearAt: Date)
        case cleared(ClearOutcome, automatic: Bool)
    }

    private struct Ownership {
        let ticket: UInt64
        /// `changeCount` of the write we own. A later value means another writer owns the board.
        let changeCount: Int
        /// When the scheduled auto-clear for this ownership is expected to fire.
        let clearAt: Date
        /// User clipboard an expansion had parked, kept until this secret leaves the board.
        /// Nil when there was nothing adoptable. Never the secret itself.
        let userSnapshot: PasteboardBroker.PasteboardSnapshot?
        /// Broker owning the pasteboard where `userSnapshot` was parked, notified when restored.
        weak var broker: PasteboardBroker?
    }

    /// Serializes this class's pasteboard I/O as well as ownership publication. External writers
    /// remain protected by the `changeCount` comparison; this lock only prevents two DevType copy
    /// and clear operations from interleaving their multi-write concealed payloads.
    private let operationLock = NSLock()
    private let lock = UnfairLock()
    private let clock: () -> Date
    private var nextOwnershipTicket: UInt64 = 0
    private var activeOwnership: Ownership?
    private var clearWorkItem: DispatchWorkItem?
    private var observers: [UUID: (Event) -> Void] = [:]

    public init(clock: @escaping () -> Date = Date.init) {
        self.clock = clock
    }

    /// Pure policy: may a scheduled clear actually wipe the pasteboard?
    ///
    /// Only when the board still holds *our* write. This is the same rule as the expansion
    /// restore path and it matters more here: a user who copies a bank account number thirty
    /// seconds after copying a password must not have it wiped by our timer. When in doubt, leave
    /// the clipboard alone — the cost of a missed clear is a secret living longer than intended,
    /// the cost of a wrong clear is destroying something the user is mid-way through using.
    public static func mayClear(ownedChangeCount: Int?, currentChangeCount: Int) -> Bool {
        guard let ownedChangeCount else { return false }
        return ownedChangeCount == currentChangeCount
    }

    /// Copy a secret to the pasteboard and schedule its removal.
    ///
    /// - Returns: when the value will be cleared, for the confirmation the UI shows. `nil` when
    ///   nothing was copied (empty value — never write an empty "secret" and claim success).
    @discardableResult
    public func copy(
        _ secret: String,
        clearAfter: TimeInterval = defaultClearAfter,
        pasteboard: NSPasteboard = .general,
        broker: PasteboardBroker? = .shared,
        schedule: ((@escaping () -> Void, TimeInterval) -> Void)? = nil
    ) -> Date? {
        guard case .copied(let clearAt) = copyResult(
            secret,
            clearAfter: clearAfter,
            pasteboardWriter: pasteboard,
            broker: broker,
            schedule: schedule
        ) else { return nil }
        return clearAt
    }

    @discardableResult
    public func copyResult(
        _ secret: String,
        clearAfter: TimeInterval = defaultClearAfter,
        pasteboard: NSPasteboard = .general,
        broker: PasteboardBroker? = .shared,
        schedule: ((@escaping () -> Void, TimeInterval) -> Void)? = nil
    ) -> CopyOutcome {
        copyResult(
            secret,
            clearAfter: clearAfter,
            pasteboardWriter: pasteboard,
            broker: broker,
            schedule: schedule
        )
    }

    /// Typed copy used by UI surfaces that must distinguish empty input from an actual
    /// pasteboard failure. All four writes are required: without the concealment/transient
    /// markers, a password may enter clipboard history, so a partial write is removed and fails.
    @discardableResult
    func copyResult(
        _ secret: String,
        clearAfter: TimeInterval = defaultClearAfter,
        pasteboardWriter: SecretPasteboardWriting,
        broker: PasteboardBroker? = .shared,
        schedule: ((@escaping () -> Void, TimeInterval) -> Void)? = nil
    ) -> CopyOutcome {
        guard !secret.isEmpty else { return .empty }
        // Public/test-injected durations must never reach Dispatch or Int conversion as NaN,
        // infinity, or an unbounded number. Invalid values use the normal privacy deadline.
        let clearAfter = clearAfter.isFinite && clearAfter >= 0
            ? min(clearAfter, 86_400) : Self.defaultClearAfter

        operationLock.lock()

        lock.lock()
        nextOwnershipTicket &+= 1
        if nextOwnershipTicket == 0 { nextOwnershipTicket = 1 }
        let ticket = nextOwnershipTicket
        let supersededWork = clearWorkItem
        clearWorkItem = nil
        let previousOwnership = activeOwnership
        activeOwnership = nil
        lock.unlock()
        supersededWork?.cancel()

        // Supersede the expansion restore, but keep the user snapshot it was holding.
        // Do not read the live board: it may be a previous secret.
        let userSnapshot = Self.snapshotToRestore(
            parked: broker?.suspendPendingRestoreKeepingUserSnapshot(),
            previous: previousOwnership,
            currentChangeCount: pasteboardWriter.changeCount
        )

        let writer = pasteboardWriter
        let publication = PasteboardBroker.publishClipboard(
            on: writer,
            policy: .secret,
            writes: PasteboardBroker.markedPublication(
                on: writer,
                policy: .secret,
                payload: [{ writer.setString(secret, forType: .string) }]
            )
        )
        let ownedChangeCount: Int
        switch publication {
        case .published(let owned):
            ownedChangeCount = owned
            RecentSecretFingerprintLedger.shared.record(secret: secret)
        case .writeFailed(let owned):
            // A partial secret must not remain unmarked. The original clear count is
            // the authority; sampling a newer owner's count would erase their copy.
            // When the expansion had parked a user snapshot, put that back instead of
            // leaving the board empty. A concealed snapshot is not a user clipboard.
            if let userSnapshot {
                switch Self.restoreParkedUserSnapshot(
                    userSnapshot, ownedChangeCount: owned, writer: writer, broker: broker
                ) {
                case .restored, .ownershipLost:
                    break
                case .failed:
                    if Self.mayClear(ownedChangeCount: owned, currentChangeCount: writer.changeCount) {
                        writer.prepareForNewContents(with: PasteboardWritePolicy.secret.contentsOptions)
                    }
                }
            } else if Self.mayClear(ownedChangeCount: owned, currentChangeCount: writer.changeCount) {
                writer.prepareForNewContents(with: PasteboardWritePolicy.secret.contentsOptions)
            }
            operationLock.unlock()
            DevTypeLog.inject.error("[Secret] clipboard publication failed")
            return .writeFailed
        case .ownershipLost, .notPrepared:
            // Only `clearContents` moves the change count, so a moved count means another
            // writer cleared the board after us. It is theirs even when it looks empty (they
            // may not have written yet) or holds no `.string` (an image copy): write nothing.
            // The parked user snapshot is dropped, not written over the new owner.
            operationLock.unlock()
            DevTypeLog.inject.error("[Secret] clipboard ownership changed during publication")
            return .writeFailed
        }

        let clearAt = clock().addingTimeInterval(clearAfter)
        let clearAction = { [weak self] in
            guard let self else { return }
            self.clearIfStillOurs(
                pasteboardWriter: writer,
                expectedTicket: ticket,
                automatic: true
            )
        }
        let work = schedule == nil ? DispatchWorkItem(block: clearAction) : nil

        lock.lock()
        activeOwnership = Ownership(
            ticket: ticket,
            changeCount: ownedChangeCount,
            clearAt: clearAt,
            userSnapshot: userSnapshot,
            broker: broker
        )
        clearWorkItem = work
        lock.unlock()
        operationLock.unlock()

        if let schedule {
            // Custom schedulers cannot be cancelled by `DispatchWorkItem`; the ticket makes an old
            // callback harmless after a newer copy, manual clear, or explicit invalidation.
            schedule(clearAction, clearAfter)
        } else if let work {
            DispatchQueue.main.asyncAfter(wallDeadline: .now() + clearAfter, execute: work)
        }

        // Length only. The value never reaches a log line, here or anywhere.
        DevTypeLog.inject.info(
            """
            [Secret] copied to clipboard chars=\(secret.count, privacy: .public) \
            clearAfter=\(Int(clearAfter), privacy: .public)s
            """
        )
        notifyObservers(.copied(clearAt: clearAt))
        return .copied(clearAt: clearAt)
    }

    /// Remove the secret now, if the board still holds ours. Safe to call at any time.
    @discardableResult
    public func clearIfStillOurs(pasteboard: NSPasteboard = .general) -> ClearOutcome {
        clearIfStillOurs(pasteboardWriter: pasteboard, expectedTicket: nil, automatic: false)
    }

    /// Remove the secret if its wall-clock clear deadline has passed and the board still holds ours.
    ///
    /// Safe to invoke on system wake as a backstop when macOS slept past the clear window or skipped
    /// pre-sleep notifications. Preserves `changeCount` ownership checks and avoids triggering an
    /// automatic-clear toast (`automatic: false`).
    @discardableResult
    public func clearIfExpired(pasteboard: NSPasteboard = .general) -> ClearOutcome {
        clearIfExpired(pasteboardWriter: pasteboard)
    }

    @discardableResult
    func clearIfExpired(pasteboardWriter: SecretPasteboardWriting) -> ClearOutcome {
        let now = clock()
        lock.lock()
        let ownership = activeOwnership
        lock.unlock()

        guard let ownership, now >= ownership.clearAt else {
            return .nothingToClear
        }
        return clearIfStillOurs(
            pasteboardWriter: pasteboardWriter,
            expectedTicket: ownership.ticket,
            automatic: false
        )
    }

    /// Reconcile outstanding secret ownership after a deliberate non-secret clipboard write.
    ///
    /// When the pasteboard `changeCount` has moved past our recorded secret write, cancels the
    /// pending timer, clears `activeOwnership`, and notifies observers with
    /// `.cleared(.supersededByUser, automatic: true)` so Secrets UI updates immediately without
    /// showing an auto-clear toast. Leaves the pasteboard strictly untouched.
    public func reconcileSupersededOwnership(pasteboard: NSPasteboard = .general) {
        reconcileSupersededOwnership(pasteboardWriter: pasteboard)
    }

    func reconcileSupersededOwnership(pasteboardWriter: SecretPasteboardWriting) {
        operationLock.lock()
        lock.lock()
        let ownership = activeOwnership
        lock.unlock()

        guard let ownership,
              !Self.mayClear(
                  ownedChangeCount: ownership.changeCount,
                  currentChangeCount: pasteboardWriter.changeCount
              ) else {
            operationLock.unlock()
            return
        }

        lock.lock()
        let pending = clearWorkItem
        if activeOwnership?.ticket == ownership.ticket {
            activeOwnership = nil
            clearWorkItem = nil
        }
        lock.unlock()
        operationLock.unlock()
        pending?.cancel()

        DevTypeLog.inject.info("[Secret] clipboard ownership reconciled → supersededByUser")
        notifyObservers(.cleared(.supersededByUser, automatic: true))
    }

    /// Internal writer seam makes ownership interleavings deterministic in tests. A scheduled clear
    /// supplies its ticket; a manual/quit clear passes nil and claims whichever write is current.
    @discardableResult
    func clearIfStillOurs(
        pasteboardWriter: SecretPasteboardWriting,
        expectedTicket: UInt64?,
        automatic: Bool = false
    ) -> ClearOutcome {
        operationLock.lock()
        lock.lock()
        let ownership = activeOwnership
        lock.unlock()

        guard let ownership,
              expectedTicket == nil || expectedTicket == ownership.ticket else {
            operationLock.unlock()
            notifyObservers(.cleared(.nothingToClear, automatic: automatic))
            return .nothingToClear
        }

        let outcome: ClearOutcome
        if Self.mayClear(
            ownedChangeCount: ownership.changeCount,
            currentChangeCount: pasteboardWriter.changeCount
        ) {
            if let snapshot = ownership.userSnapshot {
                switch Self.restoreParkedUserSnapshot(
                    snapshot,
                    ownedChangeCount: ownership.changeCount,
                    writer: pasteboardWriter,
                    broker: ownership.broker
                ) {
                case .restored:
                    outcome = .cleared
                case .ownershipLost:
                    outcome = .supersededByUser
                case .failed:
                    // Reconstruction or the write failed. If we still own the board the
                    // secret is still there; remove it. If ownership moved, leave it.
                    if Self.mayClear(
                        ownedChangeCount: ownership.changeCount,
                        currentChangeCount: pasteboardWriter.changeCount
                    ) {
                        pasteboardWriter.prepareForNewContents(
                            with: PasteboardWritePolicy.clipboardRestore.contentsOptions
                        )
                        outcome = .cleared
                    } else {
                        outcome = .supersededByUser
                    }
                }
            } else {
                pasteboardWriter.prepareForNewContents(
                    with: PasteboardWritePolicy.clipboardRestore.contentsOptions
                )
                outcome = .cleared
            }
        } else {
            outcome = .supersededByUser
        }

        lock.lock()
        let pending = clearWorkItem
        if activeOwnership?.ticket == ownership.ticket {
            activeOwnership = nil
            clearWorkItem = nil
        }
        lock.unlock()
        operationLock.unlock()
        pending?.cancel()

        DevTypeLog.inject.info("[Secret] clipboard clear → \(outcome.rawValue, privacy: .public)")
        notifyObservers(.cleared(outcome, automatic: automatic))
        return outcome
    }

    /// Parked expansion snapshot worth putting back. A concealed payload is refused by
    /// `mayAdoptAsUserClipboard` and is not a user clipboard. When this copy found nothing
    /// adoptable, keep the snapshot from the ownership we still hold — a second secret must
    /// not treat the first secret, now sitting on the board, as the user's clipboard.
    private static func snapshotToRestore(
        parked: PasteboardBroker.PasteboardSnapshot?,
        previous: Ownership?,
        currentChangeCount: Int
    ) -> PasteboardBroker.PasteboardSnapshot? {
        if let adoptable = adoptableUserSnapshot(parked) {
            return adoptable
        }
        guard let previous,
              mayClear(ownedChangeCount: previous.changeCount, currentChangeCount: currentChangeCount)
        else { return nil }
        return adoptableUserSnapshot(previous.userSnapshot)
    }

    private static func adoptableUserSnapshot(
        _ snapshot: PasteboardBroker.PasteboardSnapshot?
    ) -> PasteboardBroker.PasteboardSnapshot? {
        guard let snapshot, !snapshot.isEmpty else { return nil }
        let types = snapshot.flatMap { Array($0.keys) }
        guard PasteboardBroker.mayAdoptAsUserClipboard(types: types) else { return nil }
        return snapshot
    }

    /// Same restore the user-clipboard write uses. `writeObjects` stays the pasteboard's own
    /// publisher; a test writer only receives the representations that publisher already built.
    private static func restoreParkedUserSnapshot(
        _ snapshot: PasteboardBroker.PasteboardSnapshot,
        ownedChangeCount: Int,
        writer: SecretPasteboardWriting,
        broker: PasteboardBroker? = nil
    ) -> PasteboardBroker.UserClipboardRestoreOutcome {
        PasteboardBroker.restoreUserClipboardSnapshot(
            snapshot,
            ownedChangeCount: ownedChangeCount,
            prepareForNewContents: { writer.prepareForNewContents(with: $0) },
            currentChangeCount: { writer.changeCount },
            writeObjects: { publishRestoredItems($0, to: writer) },
            onRestored: { restoredChangeCount in
                guard let pasteboard = writer as? NSPasteboard else { return }
                broker?.recordRestoredClipboard(
                    snapshot: snapshot,
                    changeCount: restoredChangeCount,
                    on: pasteboard
                )
            }
        )
    }

    private static func publishRestoredItems(
        _ items: [NSPasteboardItem],
        to writer: SecretPasteboardWriting
    ) -> Bool {
        if let pasteboard = writer as? NSPasteboard {
            return pasteboard.writeObjects(items)
        }
        return writeRestoredItems(items, to: writer)
    }

    private static func writeRestoredItems(
        _ items: [NSPasteboardItem],
        to writer: SecretPasteboardWriting
    ) -> Bool {
        guard !items.isEmpty else { return false }
        for item in items {
            let types = item.types
            guard !types.isEmpty else { return false }
            for type in types {
                guard let data = item.data(forType: type) else { return false }
                let wrote: Bool
                if type == .string, let string = String(data: data, encoding: .utf8) {
                    wrote = writer.setString(string, forType: type)
                } else {
                    wrote = writer.setData(data, forType: type)
                }
                if !wrote { return false }
            }
        }
        return true
    }

    /// True while a copied secret is still believed to be on the pasteboard.
    public var hasOutstandingSecret: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeOwnership != nil
    }

    /// When the active copied secret is scheduled to clear, or `nil` when none is outstanding.
    public var clearAt: Date? {
        lock.lock()
        defer { lock.unlock() }
        return activeOwnership?.clearAt
    }

    /// Register a main-queue observer for copy and clear lifecycle events.
    @discardableResult
    public func addObserver(_ observer: @escaping (Event) -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        observers[token] = observer
        lock.unlock()
        return token
    }

    /// Remove a previously registered observer.
    public func removeObserver(_ token: UUID) {
        lock.lock()
        observers.removeValue(forKey: token)
        lock.unlock()
    }

    private func notifyObservers(_ event: Event) {
        lock.lock()
        let snapshot = Array(observers.values)
        lock.unlock()
        guard !snapshot.isEmpty else { return }
        if Thread.isMainThread {
            for observer in snapshot {
                observer(event)
            }
        } else {
            DispatchQueue.main.async {
                for observer in snapshot {
                    observer(event)
                }
            }
        }
    }
}
