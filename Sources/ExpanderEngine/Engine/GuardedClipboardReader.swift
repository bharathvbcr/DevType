import AppKit

/// Privacy-enforcing clipboard string reader.
///
/// Inspects declared nspasteboard.org privacy markers (`ClipboardPrivacyMarkers.from(types:)`)
/// *before* materializing any `.string` payload bytes. Always rejects `.concealed` payloads
/// (`org.nspasteboard.ConcealedType`), and optionally rejects `.transient` payloads
/// (`org.nspasteboard.TransientType`).
public enum GuardedClipboardReader {
    /// Reads plain text from `pasteboard` only if its declared types carry no disallowed privacy
    /// markers. Never materializes payload bytes when a disallowed marker is present.
    ///
    /// When `pasteboard` is `NSPasteboard.general`, delegates to
    /// `PasteboardBroker.shared.readUserClipboardString(rejectTransient:)` so active paste leases
    /// resolve the user's saved clipboard snapshot instead of DevType's in-flight expansion payload.
    public static func readString(
        from pasteboard: NSPasteboard = .general,
        rejectTransient: Bool = false
    ) -> String? {
        if pasteboard === NSPasteboard.general {
            return PasteboardBroker.shared.readUserClipboardString(rejectTransient: rejectTransient)
        }
        return readString(
            types: declaredTypes(on: pasteboard),
            readString: { pasteboard.string(forType: .string) },
            rejectTransient: rejectTransient
        )
    }

    /// Reads the user's plain-text clipboard through `broker`, resolving from `pendingTicket.oldItems`
    /// during an active paste lease and enforcing `ClipboardPrivacyMarkers` before materializing bytes.
    public static func readString(
        from broker: PasteboardBroker,
        rejectTransient: Bool = false
    ) -> String? {
        broker.readUserClipboardString(rejectTransient: rejectTransient)
    }

    /// Pure seam for unit tests: checks `types` with `ClipboardPrivacyMarkers.from(types:)` before
    /// invoking `readString`. When rejected, `readString` is never called.
    public static func readString(
        types: [NSPasteboard.PasteboardType]?,
        readString: () -> String?,
        rejectTransient: Bool = false
    ) -> String? {
        let markers = ClipboardPrivacyMarkers.from(types: types)
        if markers.isConcealed {
            return nil
        }
        if rejectTransient, markers.isTransient {
            return nil
        }
        return readString()
    }

    /// Collects all declared types across the pasteboard and its items without materializing bytes.
    public static func declaredTypes(on pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types = pasteboard.types ?? []
        if let items = pasteboard.pasteboardItems {
            for item in items {
                types.append(contentsOf: item.types)
            }
        }
        return types
    }
}
