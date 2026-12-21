import Foundation

/// Chooses AX-only / AX+HID / refuse based on capability snapshot + inject context.
public enum InjectionPlan: Equatable {
    /// Refuse expand entirely (fail-closed). Caller must not swallow the trigger key.
    case refuse(reason: String)
    /// AX range/direct replace only — no HID backspace, paste, or arrows.
    case axOnly
    /// Full path: AX preferred, HID backspace/paste/cursor allowed.
    case axPlusHID
}

public struct InjectionPlanner: Sendable {
    public init() {}

    /// - Parameters:
    ///   - needsCursorHID: retained for API compatibility and inject-path logging. **Not read**
    ///     — see the discards below. Defaulted so callers are not made to compute it: the
    ///     keystroke path used to render the entire snippet, macros and nested lookups
    ///     included, inside the CGEventTap callback purely to supply this and `isMultiLine`.
    ///   - isMultiLine: same; also not read.
    public func plan(
        snapshot: PermissionSnapshot,
        isTerminal: Bool,
        needsCursorHID: Bool = false,
        isMultiLine: Bool = false,
        hasKeySegments: Bool = false
    ) -> InjectionPlan {
        if !snapshot.canUseAX {
            return .refuse(reason: "Accessibility unavailable — refusing expand (fail-closed)")
        }

        if snapshot.canPostEvents {
            // Shell-like contexts take the clipboard path on the inject side (the ⌘V needs Post);
            // multi-line is allowed with Post.
            return .axPlusHID
        }

        // Key macros require synthetic HID key events; refusing before mutation avoids concatenating
        // multi-field text into a single field under `.axOnly`.
        if hasKeySegments {
            return .refuse(reason: "Post Events permission is required for key macros")
        }

        // AX without Post: no HID, so no ⌘V — and a terminal has no other usable write path.
        if isTerminal {
            return .refuse(reason: "Post Events missing — terminal / shell-like paste unsupported")
        }

        // Non-shell: multi-line via AX selected-text replace; caret via AX selected-text range.
        // `needsCursorHID` / `isMultiLine` are retained for API compat and inject-path logging;
        // they are not refuse gates when AX caret + range replace are available.
        _ = needsCursorHID
        _ = isMultiLine
        return .axOnly
    }

    /// Pure helper: whether a snippet resolution wants caret placement after inject
    /// (AX caret first; HID arrows only when Post is available).
    ///
    /// §1.6: both lengths here are **UTF-16 code units**, which is the right unit for the
    /// AX caret path (`kAXSelectedTextRange` ranges are UTF-16). It is *not* the unit HID
    /// arrows move in — a posted `kVK_LeftArrow` moves one **grapheme cluster**, so an emoji
    /// or astral CJK character after `{{cursor}}` used to be over-counted. This function only
    /// answers "is there anything to the right of the caret?", which is unit-agnostic; the
    /// UTF-16 → grapheme conversion for the arrow count itself lives in
    /// `HIDKeyPoster.leftArrowCount(text:utf16OffsetFromEnd:)`.
    public static func needsCursorHID(cursorOffset: Int?, totalUTF16Length: Int) -> Bool {
        guard let offset = cursorOffset, offset <= totalUTF16Length else { return false }
        return (totalUTF16Length - offset) > 0
    }

    /// Compatibility overload using Character-count total (converts via UTF-16 when text is available).
    public static func needsCursorHID(cursorOffset: Int?, totalLength: Int) -> Bool {
        needsCursorHID(cursorOffset: cursorOffset, totalUTF16Length: totalLength)
    }
}

// MARK: - Write-route policy (pure; formerly on TextInjectionPipeline)

extension InjectionPlanner {
    /// What to do with a rendered expansion before any erase.
    /// An empty body with no caret marker must not delete the trigger. An empty body that exists
    /// only to place the caret erases the trigger and must not follow that with an empty paste.
    public enum EmptyExpansionDecision: Equatable {
        case refuse
        case eraseOnly
        case insert
    }

    public static func emptyExpansionDecision(
        text: String,
        cursorOffset: Int?,
        hasKeySegments: Bool = false
    ) -> EmptyExpansionDecision {
        guard text.isEmpty else { return .insert }
        if hasKeySegments { return .insert }
        if let cursorOffset, cursorOffset >= 0 { return .eraseOnly }
        return .refuse
    }

    /// How to put `text` into the field once the trigger is gone.
    public enum AfterEraseInsert: Equatable, Sendable {
        case nothing
        case unicode
        case clipboard
    }

    /// Unified delivery-route decision shared by standard expansions and the secure clipboard
    /// paste path (Inline Search, AI replacement, hotkeys, secrets).
    public struct DeliveryRoute: Equatable, Sendable {
        public let backend: AfterEraseInsert
        public let allowsCursorPlacement: Bool

        public init(backend: AfterEraseInsert, allowsCursorPlacement: Bool) {
            self.backend = backend
            self.allowsCursorPlacement = allowsCursorPlacement
        }
    }

    /// Single source of truth for choosing between `.nothing`, `.unicode`, and `.clipboard`,
    /// along with whether post-insertion caret placement (`{{cursor}}`) is permitted.
    ///
    /// When `underSecureInput` is true, always chooses `.clipboard` and disables cursor placement
    /// so password fields keep the extended pasteboard hold window and never receive synthetic
    /// Unicode keystrokes or arrow keys.
    public static func deliveryRoute(
        bundleID: String?,
        text: String,
        shellLike: Bool = false,
        isRichPaste: Bool = false,
        underSecureInput: Bool = false,
        policy: InjectionBackendMode = .auto
    ) -> DeliveryRoute {
        // An image-only rich snippet has an empty plain-text half; it still has to reach the
        // pasteboard, so emptiness only means "nothing to insert" for a plain paste.
        if text.isEmpty, !isRichPaste {
            return DeliveryRoute(backend: .nothing, allowsCursorPlacement: false)
        }
        if underSecureInput {
            return DeliveryRoute(backend: .clipboard, allowsCursorPlacement: false)
        }
        // Rich content (RTF, HTML, images) exists only on the pasteboard. Typing it as Unicode
        // would drop the formatting and lose an image-only snippet entirely, so a rich paste
        // takes the clipboard under every policy.
        if isRichPaste {
            return DeliveryRoute(backend: .clipboard, allowsCursorPlacement: true)
        }
        let backend: AfterEraseInsert
        switch policy {
        case .unicode:
            // Keep the control-scalar safety gate: unsafe scalars still fall back to clipboard.
            backend = HIDKeyPoster.unicodeInsertEvents(for: text) != nil ? .unicode : .clipboard
        case .clipboard:
            backend = .clipboard
        case .auto:
            // A terminal accepts ⌘V. A typed newline is not the Return key, so it would not
            // submit a command and may not break the line in the pty.
            if shellLike {
                backend = .clipboard
            } else {
                let id = bundleID ?? ""
                if AXWriteCapabilityStore.swallowsSyntheticPaste(bundleID: id),
                   HIDKeyPoster.unicodeInsertEvents(for: text) != nil {
                    backend = .unicode
                } else {
                    backend = .clipboard
                }
            }
        }
        return DeliveryRoute(backend: backend, allowsCursorPlacement: true)
    }

    public static func insertAfterErase(
        bundleID: String?,
        text: String,
        shellLike: Bool = false,
        isRichPaste: Bool = false,
        policy: InjectionBackendMode = .auto
    ) -> AfterEraseInsert {
        deliveryRoute(
            bundleID: bundleID,
            text: text,
            shellLike: shellLike,
            isRichPaste: isRichPaste,
            underSecureInput: false,
            policy: policy
        ).backend
    }

    /// Whether this inject may touch the field through AX (range replace, then direct set) before
    /// falling back to the clipboard.
    ///
    /// Two exclusions, and they are the same for both AX write sites — which is why this is one
    /// function rather than a repeated `!a && !b` that can drift apart:
    ///
    /// - `shellLike`: a terminal's AX mirror is a rendered screen, not an editable field. A write
    ///   against it either fails or "succeeds" without reaching the pty.
    /// - `preferHID`: this `(bundle, role)` has been condemned as a false-success AX host.
    ///
    /// Terminals reaching the clipboard path is load-bearing beyond AX: the pasteboard payload is
    /// the snippet text byte for byte, because the terminal — not DevType — owns bracketed paste.
    public static func mayWriteViaAX(shellLike: Bool, preferHID: Bool) -> Bool {
        !shellLike && !preferHID
    }
}
