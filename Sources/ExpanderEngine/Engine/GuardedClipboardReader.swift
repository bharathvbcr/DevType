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
    public static func readString(
        from pasteboard: NSPasteboard = .general,
        rejectTransient: Bool = false
    ) -> String? {
        readString(
            types: declaredTypes(on: pasteboard),
            readString: { pasteboard.string(forType: .string) },
            rejectTransient: rejectTransient
        )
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
