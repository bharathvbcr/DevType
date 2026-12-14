import AppKit
import Foundation

/// Single typed dispatch boundary for deliberate clipboard copy writes.
///
/// Ordinary user content (snippets, palette commands, images) is persisted through
/// `PasteboardBroker` without concealment markers or auto-clear timers. Secret material is
/// published exclusively through `SecretClipboard` with `org.nspasteboard.*` concealment
/// markers, a 90-second auto-clear timer, and quit-time cleanup. After any successful user
/// copy, superseded `SecretClipboard` ownership is reconciled immediately so stale secret
/// UI controls disappear without flashing an auto-clear toast.
public final class ClipboardCopyRouter {
    public static let shared = ClipboardCopyRouter()

    /// Typed copy request separating persistent user content from concealed secret material.
    public enum Request {
        case userText(String)
        case userImage(NSImage)
        case secret(String)
    }

    /// Outcome of a routed clipboard copy.
    public enum Outcome: Equatable, Sendable {
        /// Ordinary text or image persisted on the user pasteboard without concealment or timer.
        case copiedUserContent
        /// Secret published with concealment markers and scheduled for auto-clear.
        case copiedSecret(clearAt: Date)
        /// Input had nothing to copy (e.g. empty string).
        case empty
        /// Pasteboard write failed or ownership moved during publication.
        case writeFailed

        public var didCopy: Bool {
            switch self {
            case .copiedUserContent, .copiedSecret:
                return true
            case .empty, .writeFailed:
                return false
            }
        }
    }

    private let pasteboardBroker: PasteboardBroker
    private let secretClipboard: SecretClipboard

    public init(
        pasteboardBroker: PasteboardBroker = .shared,
        secretClipboard: SecretClipboard = .shared
    ) {
        self.pasteboardBroker = pasteboardBroker
        self.secretClipboard = secretClipboard
    }

    /// Route a typed copy request to the matching clipboard engine.
    @discardableResult
    public func copy(
        _ request: Request,
        pasteboard: NSPasteboard = .general,
        secretClearAfter: TimeInterval = SecretClipboard.defaultClearAfter,
        secretSchedule: ((@escaping () -> Void, TimeInterval) -> Void)? = nil
    ) -> Outcome {
        switch request {
        case .userText(let text):
            guard !text.isEmpty else { return .empty }
            guard pasteboardBroker.writeUserClipboardString(text, pasteboard: pasteboard) else {
                return .writeFailed
            }
            reconcileSupersededSecretIfNeeded(pasteboard: pasteboard)
            return .copiedUserContent

        case .userImage(let image):
            guard pasteboardBroker.writeUserClipboardImage(image, pasteboard: pasteboard) else {
                return .writeFailed
            }
            reconcileSupersededSecretIfNeeded(pasteboard: pasteboard)
            return .copiedUserContent

        case .secret(let secret):
            switch secretClipboard.copyResult(
                secret,
                clearAfter: secretClearAfter,
                pasteboard: pasteboard,
                broker: pasteboardBroker,
                schedule: secretSchedule
            ) {
            case .copied(let clearAt):
                return .copiedSecret(clearAt: clearAt)
            case .empty:
                return .empty
            case .writeFailed:
                return .writeFailed
            }
        }
    }

    private func reconcileSupersededSecretIfNeeded(pasteboard: NSPasteboard) {
        guard secretClipboard.hasOutstandingSecret else { return }
        // Only drops ownership when the board has moved past our secret write; never touches
        // the pasteboard, so it cannot clear the user content that was just written.
        secretClipboard.reconcileSupersededOwnership(pasteboard: pasteboard)
    }
}
