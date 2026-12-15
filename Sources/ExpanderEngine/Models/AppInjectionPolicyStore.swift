import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Explicit text delivery backend mode for global or per-app injection policies.
public enum InjectionBackendMode: String, Codable, CaseIterable, Equatable, Sendable {
    /// Preserve built-in heuristics (`shellLike`, `swallowsSyntheticPaste`, AX capability).
    case auto
    /// Type text directly via synthetic Unicode key events without touching the pasteboard.
    case unicode
    /// Deliver via pasteboard snapshot + synthetic paste chord.
    case clipboard
}

/// A synthetic paste shortcut consisting of a virtual key code and one or more modifier keys.
public struct PasteShortcut: Codable, Equatable, Hashable, Sendable {
    public struct Modifiers: OptionSet, Codable, Equatable, Hashable, Sendable {
        public let rawValue: UInt32

        public init(rawValue: UInt32) {
            self.rawValue = rawValue & Self.allMask
        }

        private static let allMask: UInt32 = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3)

        public static let command = Modifiers(rawValue: 1 << 0)
        public static let control = Modifiers(rawValue: 1 << 1)
        public static let option = Modifiers(rawValue: 1 << 2)
        public static let shift = Modifiers(rawValue: 1 << 3)
        public static let all: Modifiers = [.command, .control, .option, .shift]
    }

    public var keyCode: UInt32
    public var modifiers: Modifiers

    public init(keyCode: UInt32, modifiers: Modifiers) {
        self.keyCode = keyCode
        self.modifiers = modifiers.intersection(.all)
    }

    public init?(keyCode: UInt32, carbonModifiers: UInt32) {
        var resolved: Modifiers = []
        if carbonModifiers & UInt32(cmdKey) != 0 { resolved.insert(.command) }
        if carbonModifiers & UInt32(controlKey) != 0 { resolved.insert(.control) }
        if carbonModifiers & UInt32(optionKey) != 0 { resolved.insert(.option) }
        if carbonModifiers & UInt32(shiftKey) != 0 { resolved.insert(.shift) }
        guard !resolved.isEmpty else { return nil }
        self.init(keyCode: keyCode, modifiers: resolved)
    }

    public static let commandV = PasteShortcut(
        keyCode: UInt32(kVK_ANSI_V),
        modifiers: [.command]
    )

    /// A paste shortcut must include at least one modifier key so plain typing keys are rejected.
    public var hasModifier: Bool {
        !modifiers.isDisjoint(with: .all)
    }

    public var isValid: Bool {
        hasModifier
    }

    public var carbonModifiers: UInt32 {
        var mask: UInt32 = 0
        if modifiers.contains(.command) { mask |= UInt32(cmdKey) }
        if modifiers.contains(.control) { mask |= UInt32(controlKey) }
        if modifiers.contains(.option) { mask |= UInt32(optionKey) }
        if modifiers.contains(.shift) { mask |= UInt32(shiftKey) }
        return mask
    }

    public var cgEventFlags: CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        return flags
    }

    /// Ordered physical modifier keys for synthetic chord posting (Control, Option, Shift, Command).
    public var orderedModifierKeySpecs: [(keyCode: CGKeyCode, flag: CGEventFlags)] {
        var specs: [(keyCode: CGKeyCode, flag: CGEventFlags)] = []
        if modifiers.contains(.control) { specs.append((CGKeyCode(kVK_Control), .maskControl)) }
        if modifiers.contains(.option) { specs.append((CGKeyCode(kVK_Option), .maskAlternate)) }
        if modifiers.contains(.shift) { specs.append((CGKeyCode(kVK_Shift), .maskShift)) }
        if modifiers.contains(.command) { specs.append((CGKeyCode(kVK_Command), .maskCommand)) }
        return specs
    }
}

/// Policy controlling synthetic post-paste actions (cursor placement and trailing key macros)
/// after a clipboard paste whose delivery Accessibility cannot verify (`.axUnreadable`).
public enum PostPasteActionMode: String, Codable, CaseIterable, Equatable, Sendable {
    /// Never post synthetic cursor arrows or trailing keys on unverified pastes.
    case disabled
    /// Wait the host-aware settle delay and run bounded cursor placement; keep trailing keys blocked.
    case cursorOnly
    /// Wait the host-aware settle delay and run both bounded cursor placement and trailing key macros.
    case cursorAndTrailingKeys
}

/// Global or per-app injection policy specifying backend mode, optional custom paste chord,
/// and optional post-paste action mode for AX-unreadable pastes.
public struct AppInjectionPolicy: Codable, Equatable, Sendable {
    public var backend: InjectionBackendMode
    public var pasteShortcut: PasteShortcut?
    /// `nil` inherits the global policy on per-app rules, and resolves to `.cursorOnly` on the global policy.
    public var postPasteActions: PostPasteActionMode?

    public init(
        backend: InjectionBackendMode = .auto,
        pasteShortcut: PasteShortcut? = nil,
        postPasteActions: PostPasteActionMode? = nil
    ) {
        self.backend = backend
        self.pasteShortcut = pasteShortcut?.isValid == true ? pasteShortcut : nil
        self.postPasteActions = postPasteActions
    }

    public static let `default` = AppInjectionPolicy(
        backend: .auto,
        pasteShortcut: nil,
        postPasteActions: nil
    )

    public var isDefault: Bool {
        backend == .auto && pasteShortcut == nil && postPasteActions == nil
    }

    func sanitized() -> AppInjectionPolicy {
        AppInjectionPolicy(
            backend: backend,
            pasteShortcut: pasteShortcut?.isValid == true ? pasteShortcut : nil,
            postPasteActions: postPasteActions
        )
    }
}

/// Effective injection policy for a target bundle ID after merging per-app and global defaults.
public struct ResolvedInjectionPolicy: Equatable, Sendable {
    public let backend: InjectionBackendMode
    /// `nil` means default layout-aware Command+V.
    public let pasteShortcut: PasteShortcut?
    /// Effective post-paste action mode for AX-unreadable pastes (defaults to `.cursorOnly`).
    public let postPasteActions: PostPasteActionMode

    public init(
        backend: InjectionBackendMode,
        pasteShortcut: PasteShortcut?,
        postPasteActions: PostPasteActionMode = .cursorOnly
    ) {
        self.backend = backend
        self.pasteShortcut = pasteShortcut?.isValid == true ? pasteShortcut : nil
        self.postPasteActions = postPasteActions
    }
}

/// Local-first global and per-app injection policy store persisted under Application Support.
public final class AppInjectionPolicyStore {
    public static let shared = AppInjectionPolicyStore()
    public static let persistenceFileName = "injection-policies.json"
    public static let persistenceSchemaVersion = 2

    private struct PersistedDocument: Codable, Equatable {
        var version: Int
        var globalPolicy: AppInjectionPolicy
        var appPolicies: [String: AppInjectionPolicy]

        init(
            version: Int = AppInjectionPolicyStore.persistenceSchemaVersion,
            globalPolicy: AppInjectionPolicy = .default,
            appPolicies: [String: AppInjectionPolicy] = [:]
        ) {
            self.version = version
            self.globalPolicy = globalPolicy
            self.appPolicies = appPolicies
        }
    }

    private let fileURL: URL
    private let lock = NSLock()
    /// Serializes disk persistence so write order equals mutation order.
    private let persistenceQueue = DispatchQueue(label: "devtype.injectionpolicystore.persist", qos: .utility)
    private var document: PersistedDocument
    private var listeners: [() -> Void] = []

    /// Test seam: replaces the disk persistence step so ordering properties can be observed.
    var persistOverride: ((_ data: Data, _ fileURL: URL) -> Void)?

    /// Test seam: supplies DevType's own bundle identifier for self-exclusion checks.
    var selfBundleIdentifierProvider: () -> String? = { Bundle.main.bundleIdentifier }

    /// Ceiling on the synchronous wait for a policy write (mirrors `AppMuteStore.persistTimeout`).
    static let persistTimeout: TimeInterval = 2.0

    public init(fileURL: URL? = nil) {
        if let fileURL {
            let parent = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            self.fileURL = fileURL
        } else {
            let dir = SupportDirectory.devType
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.fileURL = dir.appendingPathComponent(Self.persistenceFileName)
        }
        document = Self.loadFromDisk(fileURL: self.fileURL)
    }

    public func addListener(_ listener: @escaping () -> Void) {
        lock.lock()
        listeners.append(listener)
        lock.unlock()
    }

    public static func normalizeBundleID(_ bundleID: String) -> String? {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return AXWriteCapabilityStore.canonicalBundleID(trimmed)
    }

    public func isSelfBundleIdentifier(_ bundleID: String) -> Bool {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let selfID = selfBundleIdentifierProvider()?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !selfID.isEmpty else {
            return false
        }
        return trimmed.caseInsensitiveCompare(selfID) == .orderedSame
    }

    // MARK: - Queries

    public func globalPolicy() -> AppInjectionPolicy {
        lock.lock()
        defer { lock.unlock() }
        return document.globalPolicy
    }

    public func policy(for bundleID: String) -> AppInjectionPolicy? {
        guard let canonical = Self.normalizeBundleID(bundleID) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return lockedPolicy(forCanonical: canonical)
    }

    public func allAppPolicies() -> [(bundleID: String, policy: AppInjectionPolicy)] {
        lock.lock()
        let snapshot = document.appPolicies
        lock.unlock()
        return snapshot
            .map { (bundleID: $0.key, policy: $0.value) }
            .sorted { $0.bundleID.localizedCaseInsensitiveCompare($1.bundleID) == .orderedAscending }
    }

    /// The policy for `bundleID`. A per-app entry is authoritative for the backend, including
    /// `.auto`: an app rule set to Auto means "use DevType's built-in heuristics for this app"
    /// even when the global default forces Unicode Typing or Clipboard Paste. Both `pasteShortcut`
    /// and `postPasteActions` inherit when `nil` on the per-app rule (with global `postPasteActions`
    /// defaulting to `.cursorOnly`).
    public func resolvedPolicy(for bundleID: String?) -> ResolvedInjectionPolicy {
        lock.lock()
        let global = document.globalPolicy
        let appPolicy: AppInjectionPolicy?
        if let bundleID, let canonical = Self.normalizeBundleID(bundleID) {
            appPolicy = lockedPolicy(forCanonical: canonical)
        } else {
            appPolicy = nil
        }
        lock.unlock()

        let globalPostPaste = global.postPasteActions ?? .cursorOnly
        if let appPolicy {
            return ResolvedInjectionPolicy(
                backend: appPolicy.backend,
                pasteShortcut: appPolicy.pasteShortcut ?? global.pasteShortcut,
                postPasteActions: appPolicy.postPasteActions ?? globalPostPaste
            )
        }
        return ResolvedInjectionPolicy(
            backend: global.backend,
            pasteShortcut: global.pasteShortcut,
            postPasteActions: globalPostPaste
        )
    }

    private func lockedPolicy(forCanonical canonical: String) -> AppInjectionPolicy? {
        if let exact = document.appPolicies[canonical] {
            return exact
        }
        return document.appPolicies.first {
            $0.key.caseInsensitiveCompare(canonical) == .orderedSame
        }?.value
    }

    // MARK: - Mutations

    public func setGlobalPolicy(_ policy: AppInjectionPolicy) {
        let clean = policy.sanitized()
        persistSynchronized { doc in
            doc.globalPolicy = clean
        }
    }

    public func setPolicy(_ policy: AppInjectionPolicy, for bundleID: String) {
        guard let canonical = Self.normalizeBundleID(bundleID),
              !isSelfBundleIdentifier(canonical) else {
            return
        }
        let clean = policy.sanitized()
        persistSynchronized { doc in
            let staleKeys = doc.appPolicies.keys.filter {
                $0 != canonical && $0.caseInsensitiveCompare(canonical) == .orderedSame
            }
            for staleKey in staleKeys {
                doc.appPolicies.removeValue(forKey: staleKey)
            }
            doc.appPolicies[canonical] = clean
        }
    }

    public func removePolicy(for bundleID: String) {
        guard let canonical = Self.normalizeBundleID(bundleID) else { return }
        persistSynchronized { doc in
            let matchingKeys = doc.appPolicies.keys.filter {
                $0.caseInsensitiveCompare(canonical) == .orderedSame
            }
            for key in matchingKeys {
                doc.appPolicies.removeValue(forKey: key)
            }
        }
    }

    public func reset() {
        persistSynchronized { doc in
            doc = PersistedDocument()
        }
    }

    // MARK: - Persistence

    private func persistSynchronized(_ mutate: (inout PersistedDocument) -> Void) {
        let written = DispatchSemaphore(value: 0)
        lock.lock()
        mutate(&document)
        let snapshot = document
        let currentListeners = listeners
        let override = persistOverride
        let url = fileURL
        persistenceQueue.async {
            Self.saveToDisk(snapshot, fileURL: url, override: override)
            written.signal()
        }
        lock.unlock()

        if written.wait(timeout: .now() + Self.persistTimeout) == .timedOut {
            DevTypeLog.app.error(
                "[InjectionPolicy] persist did not land within \(Self.persistTimeout, privacy: .public)s — the in-memory change stands, the file is behind"
            )
        }
        currentListeners.forEach { $0() }
    }

    private static func loadFromDisk(fileURL: URL) -> PersistedDocument {
        let outcome = PersistedFileLoader.load(store: "AppInjectionPolicyStore", fileURL: fileURL) { data in
            let decoded = try JSONDecoder().decode(PersistedDocument.self, from: data)
            guard decoded.version <= persistenceSchemaVersion else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            return decoded
        }
        guard let decoded = outcome.value else {
            return PersistedDocument()
        }
        var canonicalPolicies: [String: AppInjectionPolicy] = [:]
        for (rawKey, rawPolicy) in decoded.appPolicies {
            guard let canonical = normalizeBundleID(rawKey) else { continue }
            canonicalPolicies[canonical] = rawPolicy.sanitized()
        }
        return PersistedDocument(
            version: persistenceSchemaVersion,
            globalPolicy: decoded.globalPolicy.sanitized(),
            appPolicies: canonicalPolicies
        )
    }

    private static func saveToDisk(
        _ document: PersistedDocument,
        fileURL: URL,
        override: ((_ data: Data, _ fileURL: URL) -> Void)?
    ) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(document)
        } catch {
            DevTypeLog.store.error(
                "[Store] Failed to encode injection policies \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return
        }
        if let override {
            override(data, fileURL)
            return
        }
        guard PersistedFileLoader.permitWrite(store: "AppInjectionPolicyStore", fileURL: fileURL) else { return }
        do {
            try data.write(to: fileURL, options: .atomic)
        } catch {
            DevTypeLog.store.error(
                "[Store] Failed to save injection policies \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
        }
    }
}
