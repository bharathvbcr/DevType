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

/// Built-in keystroke and backspace pacing defaults for remote desktop and VM targets.
public struct KeystrokePacingPreset: Equatable, Sendable {
    public let keystrokeDelayMs: Int
    public let backspaceDelayMs: Int

    public init(keystrokeDelayMs: Int, backspaceDelayMs: Int) {
        self.keystrokeDelayMs = InjectTiming.clampedKeystrokeDelayMs(keystrokeDelayMs)
        self.backspaceDelayMs = InjectTiming.clampedBackspaceDelayMs(backspaceDelayMs)
    }
}

/// Global or per-app injection policy specifying backend mode, optional custom paste chord,
/// optional post-paste action mode for AX-unreadable pastes, optional plain-text override,
/// optional trigger delimiter expansion policy override, and optional keystroke/backspace
/// pacing delays.
public struct AppInjectionPolicy: Codable, Equatable, Sendable {
    public var backend: InjectionBackendMode
    public var pasteShortcut: PasteShortcut?
    /// `nil` inherits the global policy on per-app rules, and resolves to `.disabled` on the global
    /// policy: an unverified paste posts nothing after it unless the user opts in.
    public var postPasteActions: PostPasteActionMode?
    /// `nil` inherits the global policy on per-app rules, and resolves to `false` on the global
    /// policy: Markdown-formatted snippets emit rich representations unless forced to plain text.
    public var forcePlainText: Bool?
    /// `nil` inherits snippet/group delimiter defaults (or the global override when set).
    /// Non-nil overrides snippet and group `ExpansionPolicy` for this application.
    public var expansionPolicy: ExpansionPolicy?
    /// Optional inter-keystroke pacing delay in milliseconds (`0...50`) for synthetic Unicode
    /// typing. `nil` falls back to any built-in remote preset (or global default / `0`). An
    /// explicit `0` overrides a built-in remote preset for unpaced input.
    public var keystrokeDelayMs: Int?
    /// Optional inter-backspace pacing delay in milliseconds (`0...50`) for trigger erasure.
    /// `nil` falls back to any built-in remote preset (or global default / `0`). An explicit `0`
    /// overrides a built-in remote preset for unpaced input.
    public var backspaceDelayMs: Int?

    public init(
        backend: InjectionBackendMode = .auto,
        pasteShortcut: PasteShortcut? = nil,
        postPasteActions: PostPasteActionMode? = nil,
        forcePlainText: Bool? = nil,
        expansionPolicy: ExpansionPolicy? = nil,
        keystrokeDelayMs: Int? = nil,
        backspaceDelayMs: Int? = nil
    ) {
        self.backend = backend
        self.pasteShortcut = pasteShortcut?.isValid == true ? pasteShortcut : nil
        self.postPasteActions = postPasteActions
        self.forcePlainText = forcePlainText
        self.expansionPolicy = expansionPolicy
        self.keystrokeDelayMs = InjectTiming.clampedOptionalKeystrokeDelayMs(keystrokeDelayMs)
        self.backspaceDelayMs = InjectTiming.clampedOptionalBackspaceDelayMs(backspaceDelayMs)
    }

    public static let `default` = AppInjectionPolicy(
        backend: .auto,
        pasteShortcut: nil,
        postPasteActions: nil,
        forcePlainText: nil,
        expansionPolicy: nil,
        keystrokeDelayMs: nil,
        backspaceDelayMs: nil
    )

    public var isDefault: Bool {
        backend == .auto
            && pasteShortcut == nil
            && postPasteActions == nil
            && forcePlainText == nil
            && expansionPolicy == nil
            && keystrokeDelayMs == nil
            && backspaceDelayMs == nil
    }

    func sanitized() -> AppInjectionPolicy {
        AppInjectionPolicy(
            backend: backend,
            pasteShortcut: pasteShortcut?.isValid == true ? pasteShortcut : nil,
            postPasteActions: postPasteActions,
            forcePlainText: forcePlainText,
            expansionPolicy: expansionPolicy,
            keystrokeDelayMs: InjectTiming.clampedOptionalKeystrokeDelayMs(keystrokeDelayMs),
            backspaceDelayMs: InjectTiming.clampedOptionalBackspaceDelayMs(backspaceDelayMs)
        )
    }
}

/// Effective injection policy for a target bundle ID after merging per-app, built-in remote
/// presets, and global defaults.
public struct ResolvedInjectionPolicy: Equatable, Sendable {
    public let backend: InjectionBackendMode
    /// `nil` means default layout-aware Command+V.
    public let pasteShortcut: PasteShortcut?
    /// Effective post-paste action mode for AX-unreadable pastes (defaults to `.disabled`).
    public let postPasteActions: PostPasteActionMode
    /// Effective plain-text override for Markdown-formatted snippets (defaults to `false`).
    public let forcePlainText: Bool
    /// Effective per-app or global trigger delimiter policy override (`nil` inherits snippet/group defaults).
    public let expansionPolicy: ExpansionPolicy?
    /// Effective inter-keystroke pacing delay in milliseconds (`0...50`, defaults to `0`).
    public let keystrokeDelayMs: Int
    /// Effective inter-backspace pacing delay in milliseconds (`0...50`, defaults to `0`).
    public let backspaceDelayMs: Int

    public init(
        backend: InjectionBackendMode,
        pasteShortcut: PasteShortcut?,
        postPasteActions: PostPasteActionMode = .disabled,
        forcePlainText: Bool = false,
        expansionPolicy: ExpansionPolicy? = nil,
        keystrokeDelayMs: Int = 0,
        backspaceDelayMs: Int = 0
    ) {
        self.backend = backend
        self.pasteShortcut = pasteShortcut?.isValid == true ? pasteShortcut : nil
        self.postPasteActions = postPasteActions
        self.forcePlainText = forcePlainText
        self.expansionPolicy = expansionPolicy
        self.keystrokeDelayMs = InjectTiming.clampedKeystrokeDelayMs(keystrokeDelayMs)
        self.backspaceDelayMs = InjectTiming.clampedBackspaceDelayMs(backspaceDelayMs)
    }
}

/// Portable delivery rules snapshot persisted as `injection-policies.json` inside a `.devtype`
/// package or local Application Support directory.
public struct AppInjectionPolicySnapshot: Codable, Equatable, Sendable {
    public var version: Int
    public var globalPolicy: AppInjectionPolicy
    public var appPolicies: [String: AppInjectionPolicy]

    public init(
        version: Int = AppInjectionPolicyStore.persistenceSchemaVersion,
        globalPolicy: AppInjectionPolicy = .default,
        appPolicies: [String: AppInjectionPolicy] = [:]
    ) {
        self.version = version
        self.globalPolicy = globalPolicy
        self.appPolicies = appPolicies
    }
}

/// Global and per-app injection policy store persisted under Application Support or inside
/// an active `.devtype` package.
public final class AppInjectionPolicyStore {
    public static let shared = AppInjectionPolicyStore(ruleStore: .shared)
    public static let persistenceFileName = LibraryPackage.injectionPoliciesFileName
    /// Stays 1: `postPasteActions`, `forcePlainText`, `expansionPolicy`, `keystrokeDelayMs`, and
    /// `backspaceDelayMs` are optional, additive fields that v1 decoding already tolerates. A bump
    /// would make every v1 reader (an older install, or a Mac receiving rules through a synced
    /// `.devtype` package) reject the file and fall back to empty rules.
    public static let persistenceSchemaVersion = 1

    private let backingRuleStore: AppRuleStore?
    private let explicitFileURL: URL?
    /// Where `injection-policies.json` lives whenever the library is not a `.devtype` package:
    /// the Application Support directory every earlier build used. A loose synced `.json` library
    /// never takes delivery rules with it, so an upgrade keeps reading the user's existing file.
    private let localDirectory: URL
    private var adoptedDirectory: URL?
    private let lock = NSLock()
    /// Serializes disk persistence so write order equals mutation order.
    private let persistenceQueue = DispatchQueue(label: "devtype.injectionpolicystore.persist", qos: .utility)
    private var document: AppInjectionPolicySnapshot
    private var listeners: [() -> Void] = []
    private var watcher: StoreWatching?

    /// Test seam: replaces the disk persistence step so ordering properties can be observed.
    var persistOverride: ((_ data: Data, _ fileURL: URL) -> Void)?

    /// Test seam: supplies DevType's own bundle identifier for self-exclusion checks.
    var selfBundleIdentifierProvider: () -> String? = { Bundle.main.bundleIdentifier }

    /// Ceiling on the synchronous wait for a policy write (mirrors `AppMuteStore.persistTimeout`).
    static let persistTimeout: TimeInterval = 2.0

    /// True when this facade delegates all reads and writes to an `AppRuleStore`.
    var isBackedByRuleStore: Bool { backingRuleStore != nil }

    /// Creates a compatibility facade backed by `ruleStore`.
    public init(ruleStore: AppRuleStore) {
        self.backingRuleStore = ruleStore
        self.explicitFileURL = nil
        self.localDirectory = SupportDirectory.devType
        self.document = AppInjectionPolicySnapshot()
    }

    public init(fileURL: URL? = nil, localDirectory: URL = SupportDirectory.devType) {
        self.backingRuleStore = nil
        self.localDirectory = localDirectory
        if let fileURL {
            let parent = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            self.explicitFileURL = fileURL
        } else {
            self.explicitFileURL = nil
        }
        // `document` is not initialized yet, so resolve without calling instance methods.
        let initialURL = explicitFileURL
            ?? Self.defaultDirectory(localDirectory: localDirectory)
            .appendingPathComponent(LibraryPackage.injectionPoliciesFileName)
        if explicitFileURL == nil {
            try? FileManager.default.createDirectory(
                at: initialURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        }
        if explicitFileURL == nil,
           let seeded = Self.seedPackageFromLocalRulesIfAbsent(
               packageFileURL: initialURL,
               localDirectory: localDirectory
           ) {
            document = seeded
        } else {
            document = Self.loadSnapshotFromDisk(fileURL: initialURL) ?? AppInjectionPolicySnapshot()
        }
    }

    /// Builds before delivery rules travelled in `.devtype` packages kept them only in
    /// `localDirectory`. When the active package has no `injection-policies.json` yet, carry the
    /// local rules into it once, so upgrading with a package library does not silently switch the
    /// user to empty defaults. Returns the seeded rules, or `nil` when nothing was seeded (not a
    /// package, the package already has the file, or there are no local rules).
    private static func seedPackageFromLocalRulesIfAbsent(
        packageFileURL: URL,
        localDirectory: URL
    ) -> AppInjectionPolicySnapshot? {
        let packageDirectory = packageFileURL.deletingLastPathComponent()
        guard LibraryPackage.isPackageURL(packageDirectory),
              packageDirectory.standardizedFileURL != localDirectory.standardizedFileURL,
              !FileManager.default.fileExists(atPath: packageFileURL.path) else {
            return nil
        }
        let localURL = localDirectory.appendingPathComponent(LibraryPackage.injectionPoliciesFileName)
        guard let local = loadSnapshotFromDisk(fileURL: localURL) else { return nil }
        saveToDisk(local, fileURL: packageFileURL, override: nil)
        DevTypeLog.store.info("[Store] Seeded the library package's delivery rules from the local file")
        return local
    }

    deinit {
        watcher?.stop()
    }

    public var activeFileURL: URL {
        if let backingRuleStore { return backingRuleStore.activeFileURL }
        return resolvedFileURL()
    }

    /// The active library's `.devtype` package when there is one, otherwise `localDirectory`.
    private func defaultDirectory() -> URL {
        Self.defaultDirectory(localDirectory: localDirectory)
    }

    private static func defaultDirectory(localDirectory: URL) -> URL {
        if let active = SnippetStore.activeLibraryDirectory, LibraryPackage.isPackageURL(active) {
            return active
        }
        return localDirectory
    }

    /// True while delivery rules are read from and written to a `.devtype` package.
    public var isFollowingLibraryPackage: Bool {
        if let backingRuleStore { return backingRuleStore.isFollowingLibraryPackage }
        return explicitFileURL == nil && LibraryPackage.isPackageURL(resolvedFileURL().deletingLastPathComponent())
    }

    private func resolvedFileURL() -> URL {
        lock.lock()
        let pinned = explicitFileURL
        let adopted = adoptedDirectory
        lock.unlock()

        if let pinned { return pinned }
        if let adopted {
            return adopted.appendingPathComponent(LibraryPackage.injectionPoliciesFileName)
        }
        return defaultDirectory().appendingPathComponent(LibraryPackage.injectionPoliciesFileName)
    }

    /// The library left its `.devtype` package (Stop Syncing, or a link to a loose `.json`).
    /// Delivery rules return to `localDirectory`, carrying the package's current rules there so
    /// edits made while syncing are kept. A store that was not following a package is untouched.
    public func releaseLibraryPackage() {
        if let backingRuleStore {
            backingRuleStore.releaseLibraryPackage()
            return
        }
        guard isFollowingLibraryPackage else { return }
        adoptLibraryDirectory(localDirectory, migrateExisting: true)
    }

    /// Switches the active policy store to `directory` (typically a `.devtype` package or the
    /// default local support directory). Pinned test instances ignore relocation.
    ///
    /// - Parameters:
    ///   - directory: Target directory containing `injection-policies.json`.
    ///   - migrateExisting: When `true` (Move / Stop Syncing), writes the current in-memory rules
    ///     into `directory/injection-policies.json`. When `false` (Link), adopts whatever
    ///     `directory/injection-policies.json` holds on disk.
    public func adoptLibraryDirectory(_ directory: URL, migrateExisting: Bool = true) {
        if let backingRuleStore {
            backingRuleStore.adoptLibraryDirectory(directory, migrateExisting: migrateExisting)
            return
        }
        lock.lock()
        guard explicitFileURL == nil else {
            lock.unlock()
            return
        }
        let targetURL = directory.appendingPathComponent(LibraryPackage.injectionPoliciesFileName)
        adoptedDirectory = directory
        let currentSnapshot = document
        let currentListeners = listeners
        let override = persistOverride
        lock.unlock()

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // A linked package written before delivery rules travelled has no file: keep the current
        // rules and write them into it once, rather than adopting empty defaults.
        let seedsAbsentPackage = !migrateExisting
            && LibraryPackage.isPackageURL(directory)
            && !FileManager.default.fileExists(atPath: targetURL.path)

        if migrateExisting || seedsAbsentPackage {
            let written = DispatchSemaphore(value: 0)
            persistenceQueue.async {
                Self.saveToDisk(currentSnapshot, fileURL: targetURL, override: override)
                written.signal()
            }
            _ = written.wait(timeout: .now() + Self.persistTimeout)
        } else {
            let loaded = Self.loadSnapshotFromDisk(fileURL: targetURL).map { sanitizeExcludingSelf($0) }
                ?? AppInjectionPolicySnapshot()
            lock.lock()
            document = loaded
            lock.unlock()
        }

        restartWatcherIfNeeded(for: directory)
        currentListeners.forEach { $0() }
    }

    /// Reloads `injection-policies.json` from disk through `NSFileCoordinator` and `O_NOFOLLOW`,
    /// rejecting future schema versions and symlinks, sanitizing bundle IDs, and notifying
    /// listeners on the main thread when the snapshot changed.
    public func reloadFromDisk() {
        if let backingRuleStore {
            backingRuleStore.reloadFromDisk()
            return
        }
        let url = resolvedFileURL()
        guard let loaded = Self.loadSnapshotFromDisk(fileURL: url) else {
            return
        }
        let sanitized = sanitizeExcludingSelf(loaded)
        lock.lock()
        let changed = sanitized != document
        if changed {
            document = sanitized
        }
        let currentListeners = listeners
        lock.unlock()
        if changed {
            if Thread.isMainThread {
                currentListeners.forEach { $0() }
            } else {
                DispatchQueue.main.async {
                    currentListeners.forEach { $0() }
                }
            }
        }
    }

    private func restartWatcherIfNeeded(for directory: URL) {
        lock.lock()
        watcher?.stop()
        if LibraryPackage.isPackageURL(directory) {
            let newWatcher = DirectoryWatcher(directoryURL: directory)
            newWatcher.onChange = { [weak self] in
                self?.reloadFromDisk()
            }
            newWatcher.start()
            watcher = newWatcher
        } else {
            watcher = nil
        }
        lock.unlock()
    }

    public func addListener(_ listener: @escaping () -> Void) {
        if let backingRuleStore {
            backingRuleStore.addListener(listener)
            return
        }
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
        if let backingRuleStore {
            return backingRuleStore.isSelfBundleIdentifier(bundleID)
        }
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

    public func currentSnapshot() -> AppInjectionPolicySnapshot {
        if let backingRuleStore { return backingRuleStore.injectionPolicySnapshot() }
        lock.lock()
        defer { lock.unlock() }
        return document
    }

    public func globalPolicy() -> AppInjectionPolicy {
        if let backingRuleStore { return backingRuleStore.globalInjectionPolicy() }
        lock.lock()
        defer { lock.unlock() }
        return document.globalPolicy
    }

    public func policy(for bundleID: String) -> AppInjectionPolicy? {
        if let backingRuleStore { return backingRuleStore.injectionPolicy(for: bundleID) }
        guard let canonical = Self.normalizeBundleID(bundleID) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return lockedPolicy(forCanonical: canonical)
    }

    public func allAppPolicies() -> [(bundleID: String, policy: AppInjectionPolicy)] {
        if let backingRuleStore { return backingRuleStore.allInjectionPolicies() }
        lock.lock()
        let snapshot = document.appPolicies
        lock.unlock()
        return snapshot
            .map { (bundleID: $0.key, policy: $0.value) }
            .sorted { $0.bundleID.localizedCaseInsensitiveCompare($1.bundleID) == .orderedAscending }
    }

    /// Built-in pacing preset for known remote desktop and virtual machine bundle IDs.
    /// Returns `nil` for local apps so they stay at zero inter-keystroke delay.
    public static func builtInPacingPreset(for bundleID: String?) -> KeystrokePacingPreset? {
        guard let bundleID, let canonical = normalizeBundleID(bundleID) else { return nil }
        let lower = canonical.lowercased()

        // Citrix Workspace / Receiver (higher default pacing for ICA virtual channels)
        if lower == "com.citrix.receiver.nomas"
            || lower == "com.citrix.receiver.icaviewer.mac"
            || lower == "com.citrix.workspace"
            || lower.hasPrefix("com.citrix.receiver.")
            || lower.hasPrefix("com.citrix.workspace.") {
            return KeystrokePacingPreset(keystrokeDelayMs: 12, backspaceDelayMs: 16)
        }

        // Microsoft Remote Desktop / Windows App and VNC / remote desktop clients
        if lower == "com.microsoft.rdc.macos"
            || lower == "com.microsoft.rdc.mac"
            || lower == "com.microsoft.rdc.osx.beta"
            || lower == "com.microsoft.windowsapp"
            || lower == "com.apple.screensharing"
            || lower == "com.apple.remotedesktop"
            || lower == "com.realvnc.vncviewer"
            || lower == "com.edovia.screens.mac"
            || lower == "com.edovia.screens5.mac"
            || lower == "com.p5sys.jump.mac.viewer"
            || lower == "com.p5sys.jump.mac.viewer.web"
            || lower == "com.teamviewer.teamviewer"
            || lower == "com.philandro.anydesk"
            || lower == "com.carriez.flutter_hbb"
            || lower == "tv.parsec.www"
            || lower == "com.moonlight-stream.moonlight"
            || lower == "com.nomachine.nxdock" {
            return KeystrokePacingPreset(keystrokeDelayMs: 8, backspaceDelayMs: 12)
        }

        // Local hypervisors and virtual machines (Parallels, VMware, UTM, VirtualBox)
        if lower == "com.parallels.desktop.console"
            || lower.hasPrefix("com.parallels.desktop.")
            || lower.hasPrefix("com.parallels.winapp.")
            || lower == "com.vmware.fusion"
            || lower == "com.vmware.horizon"
            || lower == "com.omnissa.horizon.client.mac"
            || lower == "com.utmapp.utm"
            || lower == "org.virtualbox.app.virtualbox"
            || lower == "org.virtualbox.app.virtualboxvm" {
            return KeystrokePacingPreset(keystrokeDelayMs: 6, backspaceDelayMs: 10)
        }

        return nil
    }

    /// The policy for `bundleID`. A per-app entry is authoritative for the backend, including
    /// `.auto`: an app rule set to Auto means "use DevType's built-in heuristics for this app"
    /// even when the global default forces Unicode Typing or Clipboard Paste. `pasteShortcut`,
    /// `postPasteActions`, and `forcePlainText` inherit when `nil` on the per-app rule (with
    /// global `postPasteActions` defaulting to `.disabled` and global `forcePlainText` defaulting
    /// to `false`). `keystrokeDelayMs` and `backspaceDelayMs` prefer an explicit per-app value
    /// (including `0` ms to opt out of pacing), then any built-in remote/VM preset, then the
    /// global default, and finally `0` ms for local apps.
    public func resolvedPolicy(for bundleID: String?) -> ResolvedInjectionPolicy {
        resolvedPolicy(for: bundleID, windowTitle: nil, browserURL: nil)
    }

    /// Context-aware overload resolving URL and window-title context rules when backed by `AppRuleStore`.
    public func resolvedPolicy(
        for bundleID: String?,
        windowTitle: String?,
        browserURL: String?
    ) -> ResolvedInjectionPolicy {
        if let backingRuleStore {
            return backingRuleStore.resolvedInjectionPolicy(
                for: bundleID,
                windowTitle: windowTitle,
                browserURL: browserURL
            )
        }
        lock.lock()
        let global = document.globalPolicy
        let appPolicy: AppInjectionPolicy?
        if let bundleID, let canonical = Self.normalizeBundleID(bundleID) {
            appPolicy = lockedPolicy(forCanonical: canonical)
        } else {
            appPolicy = nil
        }
        lock.unlock()
        return Self.resolve(global: global, appPolicy: appPolicy, bundleID: bundleID)
    }

    /// The one merge of a global policy and an optional per-app policy into the effective policy
    /// for `bundleID`, documented on `resolvedPolicy(for:)`. `AppRuleStore` resolves through this
    /// too, so the rule-store-backed `shared` store and a standalone store cannot drift apart.
    static func resolve(
        global: AppInjectionPolicy,
        appPolicy: AppInjectionPolicy?,
        bundleID: String?
    ) -> ResolvedInjectionPolicy {
        let preset = Self.builtInPacingPreset(for: bundleID)
        let globalPostPaste = global.postPasteActions ?? .disabled
        let globalForcePlainText = global.forcePlainText ?? false
        let resolvedKeystrokeDelayMs = appPolicy?.keystrokeDelayMs
            ?? preset?.keystrokeDelayMs
            ?? global.keystrokeDelayMs
            ?? 0
        let resolvedBackspaceDelayMs = appPolicy?.backspaceDelayMs
            ?? preset?.backspaceDelayMs
            ?? global.backspaceDelayMs
            ?? 0

        if let appPolicy {
            return ResolvedInjectionPolicy(
                backend: appPolicy.backend,
                pasteShortcut: appPolicy.pasteShortcut ?? global.pasteShortcut,
                postPasteActions: appPolicy.postPasteActions ?? globalPostPaste,
                forcePlainText: appPolicy.forcePlainText ?? globalForcePlainText,
                expansionPolicy: appPolicy.expansionPolicy ?? global.expansionPolicy,
                keystrokeDelayMs: resolvedKeystrokeDelayMs,
                backspaceDelayMs: resolvedBackspaceDelayMs
            )
        }
        return ResolvedInjectionPolicy(
            backend: global.backend,
            pasteShortcut: global.pasteShortcut,
            postPasteActions: globalPostPaste,
            forcePlainText: globalForcePlainText,
            expansionPolicy: global.expansionPolicy,
            keystrokeDelayMs: resolvedKeystrokeDelayMs,
            backspaceDelayMs: resolvedBackspaceDelayMs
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
        if let backingRuleStore {
            backingRuleStore.setGlobalInjectionPolicy(policy)
            return
        }
        let clean = policy.sanitized()
        persistSynchronized { doc in
            doc.globalPolicy = clean
        }
    }

    public func setPolicy(_ policy: AppInjectionPolicy, for bundleID: String) {
        if let backingRuleStore {
            backingRuleStore.setInjectionPolicy(policy, for: bundleID)
            return
        }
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
        if let backingRuleStore {
            backingRuleStore.removeInjectionPolicy(for: bundleID)
            return
        }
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

    /// Replaces all global and per-app policies (used when importing a `.devtype` package backup).
    public func replaceAll(_ snapshot: AppInjectionPolicySnapshot) {
        if let backingRuleStore {
            backingRuleStore.replaceInjectionPolicies(snapshot)
            return
        }
        let sanitized = sanitizeExcludingSelf(snapshot)
        persistSynchronized { doc in
            doc = sanitized
        }
    }

    public func reset() {
        if let backingRuleStore {
            backingRuleStore.resetInjectionPolicies()
            return
        }
        persistSynchronized { doc in
            doc = AppInjectionPolicySnapshot()
        }
    }

    // MARK: - Persistence

    private func sanitizeExcludingSelf(_ snapshot: AppInjectionPolicySnapshot) -> AppInjectionPolicySnapshot {
        var canonicalPolicies: [String: AppInjectionPolicy] = [:]
        for rawKey in snapshot.appPolicies.keys.sorted() {
            guard let rawPolicy = snapshot.appPolicies[rawKey],
                  let canonical = Self.normalizeBundleID(rawKey),
                  !isSelfBundleIdentifier(canonical) else {
                continue
            }
            let staleKeys = canonicalPolicies.keys.filter {
                $0 != canonical && $0.caseInsensitiveCompare(canonical) == .orderedSame
            }
            for staleKey in staleKeys {
                canonicalPolicies.removeValue(forKey: staleKey)
            }
            canonicalPolicies[canonical] = rawPolicy.sanitized()
        }
        return AppInjectionPolicySnapshot(
            version: Self.persistenceSchemaVersion,
            globalPolicy: snapshot.globalPolicy.sanitized(),
            appPolicies: canonicalPolicies
        )
    }

    private func persistSynchronized(_ mutate: (inout AppInjectionPolicySnapshot) -> Void) {
        let written = DispatchSemaphore(value: 0)
        lock.lock()
        mutate(&document)
        let snapshot = document
        let currentListeners = listeners
        let override = persistOverride
        let url: URL
        if let pinned = explicitFileURL {
            url = pinned
        } else if let adopted = adoptedDirectory {
            url = adopted.appendingPathComponent(LibraryPackage.injectionPoliciesFileName)
        } else {
            url = defaultDirectory().appendingPathComponent(LibraryPackage.injectionPoliciesFileName)
        }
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

    public static func encodeSnapshot(_ snapshot: AppInjectionPolicySnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(snapshot)
    }

    public static func decodeSnapshot(from data: Data) throws -> AppInjectionPolicySnapshot {
        let decoded = try JSONDecoder().decode(AppInjectionPolicySnapshot.self, from: data)
        guard decoded.version <= persistenceSchemaVersion else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        var canonicalPolicies: [String: AppInjectionPolicy] = [:]
        for rawKey in decoded.appPolicies.keys.sorted() {
            guard let rawPolicy = decoded.appPolicies[rawKey],
                  let canonical = normalizeBundleID(rawKey) else {
                continue
            }
            let staleKeys = canonicalPolicies.keys.filter {
                $0 != canonical && $0.caseInsensitiveCompare(canonical) == .orderedSame
            }
            for staleKey in staleKeys {
                canonicalPolicies.removeValue(forKey: staleKey)
            }
            canonicalPolicies[canonical] = rawPolicy.sanitized()
        }
        return AppInjectionPolicySnapshot(
            version: persistenceSchemaVersion,
            globalPolicy: decoded.globalPolicy.sanitized(),
            appPolicies: canonicalPolicies
        )
    }

    private static func loadSnapshotFromDisk(fileURL: URL) -> AppInjectionPolicySnapshot? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        do {
            let data = try LibraryPackage.coordinatedReadMember(
                at: fileURL,
                maxBytes: LibraryPackage.maxSidecarBytes
            )
            guard !data.isEmpty else { return nil }
            return try decodeSnapshot(from: data)
        } catch {
            DevTypeLog.store.error(
                "[Store] Failed to read injection policies \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return nil
        }
    }

    private static func saveToDisk(
        _ document: AppInjectionPolicySnapshot,
        fileURL: URL,
        override: ((_ data: Data, _ fileURL: URL) -> Void)?
    ) {
        let data: Data
        do {
            data = try encodeSnapshot(document)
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
            try LibraryPackage.coordinatedWriteMember(data, to: fileURL)
        } catch {
            DevTypeLog.store.error(
                "[Store] Failed to save injection policies \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
        }
    }
}
