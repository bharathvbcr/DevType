# Data Model

## 1. Entities & Types

No database. The entities are Swift types and the files they persist under the support directory.

| Entity | Defined in | Notes |
| :--- | :--- | :--- |
| `Snippet`, `SnippetGroup` and related | `Sources/ExpanderEngine/Models/SnippetModel.swift` | Trigger, replacement, kind (text, image, template, AI action), per-app include and exclude, case and word-boundary options; later schema fields decode with `decodeIfPresent`. |
| `SecretModel` | `Sources/ExpanderEngine/Models/SecretModel.swift` | Name, tags and enabled flag only; there is no field for a value, a trigger or a group. |
| `SecretStore` | `Sources/ExpanderEngine/Models/SecretStore.swift` | Holds secret values apart from the library; metadata is in the library's `secrets` collection (schema 3). |
| `SnippetStore` | `Sources/ExpanderEngine/Models/SnippetStore.swift` and `SnippetStore+*.swift` | Atomic load, save, import, conflict and relocation owner. |
| `TypeAheadBuffer`, `AbbreviationMatcher`, `TriggerPrefixIndex` | `Sources/ExpanderEngine/Engine/TypeAheadBuffer.swift`, `Sources/ExpanderEngine/Matching/` | Keystroke ring and trigger lookup. |
| `NestedSnippetResolver`, `SnippetMatchSnapshot` | `Sources/ExpanderEngine/Matching/` | Resolve `{{snippet:...}}` references; drop secrets unconditionally. |
| `MacroDocument`, `MacroRenderer` | `Sources/ExpanderEngine/Macros/` | Parse and render the template grammar. |
| `TextInjectionPipeline`, `DeliveryVerifier`, `PasteboardBroker` | `Sources/ExpanderEngine/Engine/` | Delivery and verification. |
| `SecretClipboard` | `Sources/ExpanderEngine/Engine/SecretClipboard.swift` | Concealed deliberate copy with `defaultClearAfter` of 90 seconds. |
| `AppMuteStore`, `UsageStatsStore`, `LibraryBackupStore` | `Sources/ExpanderEngine/Models/` | Per-app mute list, usage counters, backups. |
| `DevTypeCLI` command surface | `Sources/DevTypeCLI/`, `Sources/DevTypeCLIApp/main.swift` | JSON objects with `ok`; exit 2 for usage, exit 1 otherwise. |

## 2. Invariants

- A secret value never appears in a library file, an export, a diagnostic or CLI output.
- A secret is excluded from typed-trigger matching at the engine's setter.
- An unreadable or unknown-schema library is never treated as an empty library that authorises cleanup; its raw bytes stay intact.
- Hostile or unconfirmable delivery never restores the clipboard immediately.
- The CLI uses an in-memory secret backing store, never the keychain, and refuses to set, remove or expand a secret id.
