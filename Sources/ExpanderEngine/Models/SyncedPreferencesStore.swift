import Foundation

/// Portable user preferences stored in `preferences.json` inside a `.devtype` package.
///
/// Strictly allowlisted: device-local state (`storeLocationPath`, Accessibility/Input Monitoring
/// permission hashes, onboarding checklist state, biometric/secret flags, cloud consents, local
/// server URLs, and login-item registration) MUST NEVER enter this payload.
public struct SyncedPreferencesSnapshot: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var updatedAt: Date
    public var expansionUndoEnabled: Bool?
    public var appLanguageRawValue: String?
    public var conflictDetectionEnabled: Bool?
    public var scriptMacrosTimeout: TimeInterval?
    public var voiceToneRawValue: String?
    public var voiceAutoPunctuate: Bool?
    public var voiceRemoveDisfluencies: Bool?
    public var voiceSoundFeedback: Bool?
    public var voiceVerbatimMode: Bool?
    public var voiceActivationModeRawValue: String?
    public var speechSynthesisEnabled: Bool?
    public var speechVoiceIdentifier: String?
    public var speechAutoDetectLanguage: Bool?
    public var speechRate: Float?
    public var speechPitch: Float?
    public var speechVolume: Float?
    public var voiceOverFeedbackRawValue: String?
    public var messageSpeechRawValue: String?
    public var macroCounters: [String: Int]?

    public init(
        schemaVersion: Int = SyncedPreferencesSnapshot.currentSchemaVersion,
        updatedAt: Date = Date(),
        expansionUndoEnabled: Bool? = nil,
        appLanguageRawValue: String? = nil,
        conflictDetectionEnabled: Bool? = nil,
        scriptMacrosTimeout: TimeInterval? = nil,
        voiceToneRawValue: String? = nil,
        voiceAutoPunctuate: Bool? = nil,
        voiceRemoveDisfluencies: Bool? = nil,
        voiceSoundFeedback: Bool? = nil,
        voiceVerbatimMode: Bool? = nil,
        voiceActivationModeRawValue: String? = nil,
        speechSynthesisEnabled: Bool? = nil,
        speechVoiceIdentifier: String? = nil,
        speechAutoDetectLanguage: Bool? = nil,
        speechRate: Float? = nil,
        speechPitch: Float? = nil,
        speechVolume: Float? = nil,
        voiceOverFeedbackRawValue: String? = nil,
        messageSpeechRawValue: String? = nil,
        macroCounters: [String: Int]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.expansionUndoEnabled = expansionUndoEnabled
        self.appLanguageRawValue = appLanguageRawValue
        self.conflictDetectionEnabled = conflictDetectionEnabled
        self.scriptMacrosTimeout = scriptMacrosTimeout
        self.voiceToneRawValue = voiceToneRawValue
        self.voiceAutoPunctuate = voiceAutoPunctuate
        self.voiceRemoveDisfluencies = voiceRemoveDisfluencies
        self.voiceSoundFeedback = voiceSoundFeedback
        self.voiceVerbatimMode = voiceVerbatimMode
        self.voiceActivationModeRawValue = voiceActivationModeRawValue
        self.speechSynthesisEnabled = speechSynthesisEnabled
        self.speechVoiceIdentifier = speechVoiceIdentifier
        self.speechAutoDetectLanguage = speechAutoDetectLanguage
        self.speechRate = speechRate
        self.speechPitch = speechPitch
        self.speechVolume = speechVolume
        self.voiceOverFeedbackRawValue = voiceOverFeedbackRawValue
        self.messageSpeechRawValue = messageSpeechRawValue
        self.macroCounters = macroCounters
    }
}

/// Typed diff emitted by `SyncedPreferencesStore` when `applySnapshot(_:persistToDisk:)` completes.
public struct SyncedPreferencesChange: Equatable, Sendable {
    public let snapshot: SyncedPreferencesSnapshot
    public let changedKeys: Set<String>

    public init(snapshot: SyncedPreferencesSnapshot, changedKeys: Set<String>) {
        self.snapshot = snapshot
        self.changedKeys = changedKeys
    }
}

/// Coordinates portable `preferences.json` reads and writes inside the active `.devtype` package
/// using `NSFileCoordinator`, watches for changes synced from another Mac, and enforces a strict
/// boundary keeping device-local keys out of synced storage.
public final class SyncedPreferencesStore {
    public static let shared = SyncedPreferencesStore()

    /// Explicit allowlist of `UserDefaults` keys permitted to round-trip through `preferences.json`.
    public static let portableDefaultsKeys: Set<String> = [
        TextInjectionPipeline.expansionUndoEnabledDefaultsKey,
        LocalizationManager.deviceKey,
        SnippetStore.conflictDetectionDisabledDefaultsKey,
        ScriptMacroPreferences.timeoutKey,
        VoicePreferences.toneKey,
        VoicePreferences.autoPunctuateKey,
        VoicePreferences.removeDisfluenciesKey,
        VoicePreferences.soundFeedbackKey,
        VoicePreferences.verbatimModeKey,
        VoicePreferences.activationModeKey,
        VoicePreferences.ttsEnabledKey,
        VoicePreferences.ttsVoiceIdentifierKey,
        VoicePreferences.ttsAutoDetectLanguageKey,
        VoicePreferences.ttsRateKey,
        VoicePreferences.ttsPitchKey,
        VoicePreferences.ttsVolumeKey,
        VoiceOverFeedbackVerbosity.defaultsKey,
        AccessibilityDisplayPreferences.messageSpeechKey,
        MacroCounterStore.defaultDefaultsKey
    ]

    /// Explicitly excluded device-local keys that must never enter `preferences.json`.
    public static let excludedDeviceLocalKeys: Set<String> = [
        SnippetStore.DeviceStateKey.storeLocationPath,
        "devtype.permissions.accessibilityHash",
        "devtype.permissions.inputMonitoringHash",
        "devtype.onboarding.completed",
        "devtype.onboarding.dismissed",
        VoicePreferences.cloudAudioConsentKey,
        VoicePreferences.localLLMEndpointKey,
        VoicePreferences.whisperEndpointKey,
        VoicePreferences.ttsLocalVoiceOverrideKey,
        TypedRepetitionPreferences.consentKey,
        ScriptMacroPreferences.enabledKey,
        ScriptMacroPreferences.requireBiometryKey,
        // Text size, contrast and message timing depend on the display in front of the user.
        AccessibilityDisplayPreferences.textScaleKey,
        AccessibilityDisplayPreferences.increaseContrastKey,
        AccessibilityDisplayPreferences.reduceMotionKey,
        AccessibilityDisplayPreferences.reduceTransparencyKey,
        AccessibilityDisplayPreferences.differentiateWithoutColorKey,
        AccessibilityDisplayPreferences.messageDurationKey
    ]

    private let explicitFileURL: URL?
    /// Where `preferences.json` resolves when the library is not a `.devtype` package. Nothing is
    /// written there: outside a package the portable preferences stay in `UserDefaults` only, as
    /// in every earlier build (`syncCurrentDefaultsToPackageIfActive` writes only into a package).
    private let localDirectory: URL
    private let defaults: UserDefaults
    private let counterStore: MacroCounterStore
    private let lock = NSLock()
    private let persistenceQueue = DispatchQueue(label: "devtype.syncedprefs.persist", qos: .utility)
    private var adoptedDirectory: URL?
    private var lastAppliedSnapshot: SyncedPreferencesSnapshot?
    private var watcher: StoreWatching?
    private var listeners: [(token: UUID, handler: (SyncedPreferencesChange) -> Void)] = []
    private var preferencesObserver: NSObjectProtocol?
    private var countersObserver: NSObjectProtocol?

    public init(
        fileURL: URL? = nil,
        defaults: UserDefaults = .standard,
        localDirectory: URL = SupportDirectory.devType,
        counterStore: MacroCounterStore = .shared
    ) {
        self.explicitFileURL = fileURL
        self.localDirectory = localDirectory
        self.defaults = defaults
        self.counterStore = counterStore
        if let fileURL {
            try? FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if let loaded = Self.loadFromDisk(fileURL: fileURL) {
                lastAppliedSnapshot = loaded
            }
        }
        preferencesObserver = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.syncCurrentDefaultsToPackageIfActive()
        }
        // Counter changes arrive on their own coalesced notification, posted off the expansion
        // thread, so a burst of `%counter%` expansions costs one package write.
        countersObserver = NotificationCenter.default.addObserver(
            forName: .devTypeMacroCountersChanged,
            object: counterStore,
            queue: nil
        ) { [weak self] _ in
            self?.syncCurrentDefaultsToPackageIfActive()
        }
    }

    deinit {
        if let preferencesObserver {
            NotificationCenter.default.removeObserver(preferencesObserver)
        }
        if let countersObserver {
            NotificationCenter.default.removeObserver(countersObserver)
        }
        watcher?.stop()
    }

    public var activeFileURL: URL {
        resolvedFileURL()
    }

    @discardableResult
    public func addListener(_ listener: @escaping () -> Void) -> UUID {
        addChangeListener { _ in listener() }
    }

    @discardableResult
    public func addChangeListener(_ listener: @escaping (SyncedPreferencesChange) -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        listeners.append((token: token, handler: listener))
        lock.unlock()
        return token
    }

    public func removeListener(_ token: UUID) {
        lock.lock()
        listeners.removeAll { $0.token == token }
        lock.unlock()
    }

    private func resolvedFileURL() -> URL {
        lock.lock()
        let pinned = explicitFileURL
        let adopted = adoptedDirectory
        lock.unlock()

        if let pinned { return pinned }
        if let adopted {
            return adopted.appendingPathComponent(LibraryPackage.preferencesFileName)
        }
        if let active = SnippetStore.activeLibraryDirectory, LibraryPackage.isPackageURL(active) {
            return active.appendingPathComponent(LibraryPackage.preferencesFileName)
        }
        return localDirectory.appendingPathComponent(LibraryPackage.preferencesFileName)
    }

    /// True while portable preferences are synced through a `.devtype` package.
    public var isFollowingLibraryPackage: Bool {
        explicitFileURL == nil && LibraryPackage.isPackageURL(resolvedFileURL().deletingLastPathComponent())
    }

    /// The library left its `.devtype` package. Preferences stop syncing: the store points back
    /// at `localDirectory` and stops watching, and `UserDefaults` keeps the values already applied.
    public func releaseLibraryPackage() {
        lock.lock()
        guard explicitFileURL == nil else {
            lock.unlock()
            return
        }
        adoptedDirectory = localDirectory
        lock.unlock()
        restartWatcherIfNeeded(for: localDirectory)
    }

    /// Captures only allowlisted portable preferences from `defaults`.
    public func currentSnapshot(now: Date = Date()) -> SyncedPreferencesSnapshot {
        let expansionUndo: Bool?
        if defaults.object(forKey: TextInjectionPipeline.expansionUndoEnabledDefaultsKey) != nil {
            expansionUndo = defaults.bool(forKey: TextInjectionPipeline.expansionUndoEnabledDefaultsKey)
        } else {
            expansionUndo = nil
        }

        let conflictEnabled: Bool?
        if defaults.object(forKey: SnippetStore.conflictDetectionDisabledDefaultsKey) != nil {
            conflictEnabled = !defaults.bool(forKey: SnippetStore.conflictDetectionDisabledDefaultsKey)
        } else {
            conflictEnabled = nil
        }

        let scriptTimeout: TimeInterval?
        if defaults.object(forKey: ScriptMacroPreferences.timeoutKey) != nil {
            scriptTimeout = ScriptMacroPreferences.clampTimeout(
                defaults.double(forKey: ScriptMacroPreferences.timeoutKey)
            )
        } else {
            scriptTimeout = nil
        }

        let autoPunctuate: Bool? = defaults.object(forKey: VoicePreferences.autoPunctuateKey) != nil
            ? defaults.bool(forKey: VoicePreferences.autoPunctuateKey) : nil
        let removeDisfluencies: Bool? = defaults.object(forKey: VoicePreferences.removeDisfluenciesKey) != nil
            ? defaults.bool(forKey: VoicePreferences.removeDisfluenciesKey) : nil
        let soundFeedback: Bool? = defaults.object(forKey: VoicePreferences.soundFeedbackKey) != nil
            ? defaults.bool(forKey: VoicePreferences.soundFeedbackKey) : nil
        let verbatimMode: Bool? = defaults.object(forKey: VoicePreferences.verbatimModeKey) != nil
            ? defaults.bool(forKey: VoicePreferences.verbatimModeKey) : nil
        let macroCounters: [String: Int]?
        if let rawCounters = defaults.dictionary(forKey: MacroCounterStore.defaultDefaultsKey) as? [String: Int] {
            macroCounters = MacroCounterStore.normalizeCounters(rawCounters)
        } else {
            macroCounters = nil
        }

        let speechEnabled: Bool = defaults.object(forKey: VoicePreferences.ttsEnabledKey) != nil
            ? defaults.bool(forKey: VoicePreferences.ttsEnabledKey) : true
        let speechVoiceIdentifier: String
        if let rawVoiceID = defaults.string(forKey: VoicePreferences.ttsVoiceIdentifierKey) {
            let trimmed = rawVoiceID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty,
               OnDeviceVoiceFilter.isPermittedIdentifier(trimmed, privacyRoute: .onDeviceOnly) {
                speechVoiceIdentifier = trimmed
            } else {
                speechVoiceIdentifier = ""
            }
        } else {
            speechVoiceIdentifier = ""
        }
        let speechAutoDetect: Bool = defaults.object(forKey: VoicePreferences.ttsAutoDetectLanguageKey) != nil
            ? defaults.bool(forKey: VoicePreferences.ttsAutoDetectLanguageKey) : true
        let speechRate: Float = defaults.object(forKey: VoicePreferences.ttsRateKey) != nil
            ? VoicePreferences.clampSpeechRate(defaults.float(forKey: VoicePreferences.ttsRateKey))
            : VoicePreferences.defaultSpeechRate
        let speechPitch: Float = defaults.object(forKey: VoicePreferences.ttsPitchKey) != nil
            ? VoicePreferences.clampSpeechPitch(defaults.float(forKey: VoicePreferences.ttsPitchKey))
            : VoicePreferences.defaultSpeechPitch
        let speechVolume: Float = defaults.object(forKey: VoicePreferences.ttsVolumeKey) != nil
            ? VoicePreferences.clampSpeechVolume(defaults.float(forKey: VoicePreferences.ttsVolumeKey))
            : VoicePreferences.defaultSpeechVolume

        return SyncedPreferencesSnapshot(
            schemaVersion: SyncedPreferencesSnapshot.currentSchemaVersion,
            updatedAt: now,
            expansionUndoEnabled: expansionUndo,
            appLanguageRawValue: defaults.string(forKey: LocalizationManager.deviceKey),
            conflictDetectionEnabled: conflictEnabled,
            scriptMacrosTimeout: scriptTimeout,
            voiceToneRawValue: defaults.string(forKey: VoicePreferences.toneKey),
            voiceAutoPunctuate: autoPunctuate,
            voiceRemoveDisfluencies: removeDisfluencies,
            voiceSoundFeedback: soundFeedback,
            voiceVerbatimMode: verbatimMode,
            voiceActivationModeRawValue: defaults.string(forKey: VoicePreferences.activationModeKey),
            speechSynthesisEnabled: speechEnabled,
            speechVoiceIdentifier: speechVoiceIdentifier,
            speechAutoDetectLanguage: speechAutoDetect,
            speechRate: speechRate,
            speechPitch: speechPitch,
            speechVolume: speechVolume,
            voiceOverFeedbackRawValue: defaults.string(forKey: VoiceOverFeedbackVerbosity.defaultsKey),
            messageSpeechRawValue: defaults.string(forKey: AccessibilityDisplayPreferences.messageSpeechKey),
            macroCounters: macroCounters
        )
    }

    /// Applies an allowlisted portable snapshot to `defaults`, leaving all device-local keys untouched.
    public func applySnapshot(_ snapshot: SyncedPreferencesSnapshot, persistToDisk: Bool = false) {
        let beforeState = effectivePortableState()

        if let expansionUndo = snapshot.expansionUndoEnabled {
            defaults.set(expansionUndo, forKey: TextInjectionPipeline.expansionUndoEnabledDefaultsKey)
        }
        if let lang = snapshot.appLanguageRawValue, AppLanguage(rawValue: lang) != nil {
            defaults.set(lang, forKey: LocalizationManager.deviceKey)
        }
        if let conflictEnabled = snapshot.conflictDetectionEnabled {
            defaults.set(!conflictEnabled, forKey: SnippetStore.conflictDetectionDisabledDefaultsKey)
        }
        if let timeout = snapshot.scriptMacrosTimeout {
            ScriptMacroPreferences.setTimeout(timeout, defaults: defaults)
        }
        if let tone = snapshot.voiceToneRawValue {
            defaults.set(tone, forKey: VoicePreferences.toneKey)
        }
        if let autoPunctuate = snapshot.voiceAutoPunctuate {
            defaults.set(autoPunctuate, forKey: VoicePreferences.autoPunctuateKey)
        }
        if let removeDisfluencies = snapshot.voiceRemoveDisfluencies {
            defaults.set(removeDisfluencies, forKey: VoicePreferences.removeDisfluenciesKey)
        }
        if let soundFeedback = snapshot.voiceSoundFeedback {
            defaults.set(soundFeedback, forKey: VoicePreferences.soundFeedbackKey)
        }
        if let verbatimMode = snapshot.voiceVerbatimMode {
            defaults.set(verbatimMode, forKey: VoicePreferences.verbatimModeKey)
        }
        if let mode = snapshot.voiceActivationModeRawValue, VoicePreferences.ActivationMode(rawValue: mode) != nil {
            defaults.set(mode, forKey: VoicePreferences.activationModeKey)
        }
        if let speechEnabled = snapshot.speechSynthesisEnabled {
            defaults.set(speechEnabled, forKey: VoicePreferences.ttsEnabledKey)
        }
        if let voiceID = snapshot.speechVoiceIdentifier {
            if voiceID.isEmpty {
                defaults.removeObject(forKey: VoicePreferences.ttsVoiceIdentifierKey)
            } else if OnDeviceVoiceFilter.isPermittedIdentifier(voiceID, privacyRoute: .onDeviceOnly) {
                defaults.set(voiceID, forKey: VoicePreferences.ttsVoiceIdentifierKey)
            }
        }
        if let autoDetect = snapshot.speechAutoDetectLanguage {
            defaults.set(autoDetect, forKey: VoicePreferences.ttsAutoDetectLanguageKey)
        }
        if let rate = snapshot.speechRate {
            defaults.set(VoicePreferences.clampSpeechRate(rate), forKey: VoicePreferences.ttsRateKey)
        }
        if let pitch = snapshot.speechPitch {
            defaults.set(VoicePreferences.clampSpeechPitch(pitch), forKey: VoicePreferences.ttsPitchKey)
        }
        if let volume = snapshot.speechVolume {
            defaults.set(VoicePreferences.clampSpeechVolume(volume), forKey: VoicePreferences.ttsVolumeKey)
        }
        if let verbosity = snapshot.voiceOverFeedbackRawValue, VoiceOverFeedbackVerbosity(rawValue: verbosity) != nil {
            defaults.set(verbosity, forKey: VoiceOverFeedbackVerbosity.defaultsKey)
        }
        if let messageSpeech = snapshot.messageSpeechRawValue,
           MessageSpeechPreference(rawValue: messageSpeech) != nil {
            defaults.set(messageSpeech, forKey: AccessibilityDisplayPreferences.messageSpeechKey)
        }
        if let counters = snapshot.macroCounters {
            let normalized = MacroCounterStore.normalizeCounters(counters)
            if normalized.isEmpty {
                defaults.removeObject(forKey: MacroCounterStore.defaultDefaultsKey)
            } else {
                defaults.set(normalized, forKey: MacroCounterStore.defaultDefaultsKey)
            }
            counterStore.reloadFromDefaults()
        }

        let afterState = effectivePortableState()
        let change = SyncedPreferencesChange(
            snapshot: snapshot,
            changedKeys: beforeState.changedKeys(comparedTo: afterState)
        )

        lock.lock()
        lastAppliedSnapshot = snapshot
        let currentListeners = listeners.map(\.handler)
        lock.unlock()

        if persistToDisk {
            saveSnapshot(snapshot)
        }

        if Thread.isMainThread {
            currentListeners.forEach { $0(change) }
        } else {
            DispatchQueue.main.async {
                currentListeners.forEach { $0(change) }
            }
        }
    }

    private struct EffectivePortableState {
        let expansionUndoEnabled: Bool
        let appLanguageRawValue: String
        let conflictDetectionDisabled: Bool
        let scriptMacrosTimeout: TimeInterval
        let voiceToneRawValue: String
        let voiceAutoPunctuate: Bool
        let voiceRemoveDisfluencies: Bool
        let voiceSoundFeedback: Bool
        let voiceVerbatimMode: Bool
        let voiceActivationModeRawValue: String
        let speechSynthesisEnabled: Bool
        let speechVoiceIdentifier: String
        let speechAutoDetectLanguage: Bool
        let speechRate: Float
        let speechPitch: Float
        let speechVolume: Float
        let voiceOverFeedbackRawValue: String
        let messageSpeechRawValue: String
        let macroCounters: [String: Int]

        func changedKeys(comparedTo after: EffectivePortableState) -> Set<String> {
            var changed: Set<String> = []
            if expansionUndoEnabled != after.expansionUndoEnabled {
                changed.insert(TextInjectionPipeline.expansionUndoEnabledDefaultsKey)
            }
            if appLanguageRawValue != after.appLanguageRawValue {
                changed.insert(LocalizationManager.deviceKey)
            }
            if conflictDetectionDisabled != after.conflictDetectionDisabled {
                changed.insert(SnippetStore.conflictDetectionDisabledDefaultsKey)
            }
            if scriptMacrosTimeout != after.scriptMacrosTimeout {
                changed.insert(ScriptMacroPreferences.timeoutKey)
            }
            if voiceToneRawValue != after.voiceToneRawValue {
                changed.insert(VoicePreferences.toneKey)
            }
            if voiceAutoPunctuate != after.voiceAutoPunctuate {
                changed.insert(VoicePreferences.autoPunctuateKey)
            }
            if voiceRemoveDisfluencies != after.voiceRemoveDisfluencies {
                changed.insert(VoicePreferences.removeDisfluenciesKey)
            }
            if voiceSoundFeedback != after.voiceSoundFeedback {
                changed.insert(VoicePreferences.soundFeedbackKey)
            }
            if voiceVerbatimMode != after.voiceVerbatimMode {
                changed.insert(VoicePreferences.verbatimModeKey)
            }
            if voiceActivationModeRawValue != after.voiceActivationModeRawValue {
                changed.insert(VoicePreferences.activationModeKey)
            }
            if speechSynthesisEnabled != after.speechSynthesisEnabled {
                changed.insert(VoicePreferences.ttsEnabledKey)
            }
            if speechVoiceIdentifier != after.speechVoiceIdentifier {
                changed.insert(VoicePreferences.ttsVoiceIdentifierKey)
            }
            if speechAutoDetectLanguage != after.speechAutoDetectLanguage {
                changed.insert(VoicePreferences.ttsAutoDetectLanguageKey)
            }
            if speechRate != after.speechRate {
                changed.insert(VoicePreferences.ttsRateKey)
            }
            if speechPitch != after.speechPitch {
                changed.insert(VoicePreferences.ttsPitchKey)
            }
            if speechVolume != after.speechVolume {
                changed.insert(VoicePreferences.ttsVolumeKey)
            }
            if voiceOverFeedbackRawValue != after.voiceOverFeedbackRawValue {
                changed.insert(VoiceOverFeedbackVerbosity.defaultsKey)
            }
            if messageSpeechRawValue != after.messageSpeechRawValue {
                changed.insert(AccessibilityDisplayPreferences.messageSpeechKey)
            }
            if macroCounters != after.macroCounters {
                changed.insert(MacroCounterStore.defaultDefaultsKey)
            }
            return changed
        }
    }

    private func effectivePortableState() -> EffectivePortableState {
        let expansionUndoEnabled = defaults.object(forKey: TextInjectionPipeline.expansionUndoEnabledDefaultsKey) == nil
            || defaults.bool(forKey: TextInjectionPipeline.expansionUndoEnabledDefaultsKey)
        let appLanguageRawValue = defaults.string(forKey: LocalizationManager.deviceKey)
            .flatMap(AppLanguage.init(rawValue:))?.rawValue
            ?? AppLanguage.system.rawValue
        let conflictDetectionDisabled = defaults.bool(forKey: SnippetStore.conflictDetectionDisabledDefaultsKey)
        let scriptMacrosTimeout = ScriptMacroPreferences.timeout(defaults: defaults)
        let voiceToneRawValue = defaults.string(forKey: VoicePreferences.toneKey)
            .flatMap(DictationTone.init(rawValue:))?.rawValue
            ?? DictationTone.natural.rawValue
        let voiceAutoPunctuate = defaults.object(forKey: VoicePreferences.autoPunctuateKey) == nil
            || defaults.bool(forKey: VoicePreferences.autoPunctuateKey)
        let voiceRemoveDisfluencies = defaults.object(forKey: VoicePreferences.removeDisfluenciesKey) == nil
            || defaults.bool(forKey: VoicePreferences.removeDisfluenciesKey)
        let voiceSoundFeedback = defaults.object(forKey: VoicePreferences.soundFeedbackKey) == nil
            || defaults.bool(forKey: VoicePreferences.soundFeedbackKey)
        let voiceVerbatimMode = defaults.bool(forKey: VoicePreferences.verbatimModeKey)
        let voiceActivationModeRawValue = defaults.string(forKey: VoicePreferences.activationModeKey)
            .flatMap(VoicePreferences.ActivationMode.init(rawValue:))?.rawValue
            ?? VoicePreferences.ActivationMode.hybrid.rawValue
        let speechSynthesisEnabled = defaults.object(forKey: VoicePreferences.ttsEnabledKey) == nil
            || defaults.bool(forKey: VoicePreferences.ttsEnabledKey)

        let speechVoiceIdentifier: String
        if let rawVoiceID = defaults.string(forKey: VoicePreferences.ttsVoiceIdentifierKey) {
            let trimmed = rawVoiceID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty,
               OnDeviceVoiceFilter.isPermittedIdentifier(trimmed, privacyRoute: .onDeviceOnly) {
                speechVoiceIdentifier = trimmed
            } else {
                speechVoiceIdentifier = ""
            }
        } else {
            speechVoiceIdentifier = ""
        }

        let speechAutoDetectLanguage = defaults.object(forKey: VoicePreferences.ttsAutoDetectLanguageKey) == nil
            || defaults.bool(forKey: VoicePreferences.ttsAutoDetectLanguageKey)
        let speechRate: Float = defaults.object(forKey: VoicePreferences.ttsRateKey) != nil
            ? VoicePreferences.clampSpeechRate(defaults.float(forKey: VoicePreferences.ttsRateKey))
            : VoicePreferences.defaultSpeechRate
        let speechPitch: Float = defaults.object(forKey: VoicePreferences.ttsPitchKey) != nil
            ? VoicePreferences.clampSpeechPitch(defaults.float(forKey: VoicePreferences.ttsPitchKey))
            : VoicePreferences.defaultSpeechPitch
        let speechVolume: Float = defaults.object(forKey: VoicePreferences.ttsVolumeKey) != nil
            ? VoicePreferences.clampSpeechVolume(defaults.float(forKey: VoicePreferences.ttsVolumeKey))
            : VoicePreferences.defaultSpeechVolume

        let macroCounters: [String: Int]
        if let rawCounters = defaults.dictionary(forKey: MacroCounterStore.defaultDefaultsKey) as? [String: Int] {
            macroCounters = MacroCounterStore.normalizeCounters(rawCounters)
        } else {
            macroCounters = [:]
        }

        let voiceOverFeedbackRawValue = defaults.string(forKey: VoiceOverFeedbackVerbosity.defaultsKey)
            .flatMap(VoiceOverFeedbackVerbosity.init(rawValue:))?.rawValue
            ?? VoiceOverFeedbackVerbosity.all.rawValue
        let messageSpeechRawValue = defaults.string(forKey: AccessibilityDisplayPreferences.messageSpeechKey)
            .flatMap(MessageSpeechPreference.init(rawValue:))?.rawValue
            ?? MessageSpeechPreference.all.rawValue

        return EffectivePortableState(
            expansionUndoEnabled: expansionUndoEnabled,
            appLanguageRawValue: appLanguageRawValue,
            conflictDetectionDisabled: conflictDetectionDisabled,
            scriptMacrosTimeout: scriptMacrosTimeout,
            voiceToneRawValue: voiceToneRawValue,
            voiceAutoPunctuate: voiceAutoPunctuate,
            voiceRemoveDisfluencies: voiceRemoveDisfluencies,
            voiceSoundFeedback: voiceSoundFeedback,
            voiceVerbatimMode: voiceVerbatimMode,
            voiceActivationModeRawValue: voiceActivationModeRawValue,
            speechSynthesisEnabled: speechSynthesisEnabled,
            speechVoiceIdentifier: speechVoiceIdentifier,
            speechAutoDetectLanguage: speechAutoDetectLanguage,
            speechRate: speechRate,
            speechPitch: speechPitch,
            speechVolume: speechVolume,
            voiceOverFeedbackRawValue: voiceOverFeedbackRawValue,
            messageSpeechRawValue: messageSpeechRawValue,
            macroCounters: macroCounters
        )
    }

    /// Writes `snapshot` to the active `preferences.json` via `NSFileCoordinator`.
    public func saveSnapshot(_ snapshot: SyncedPreferencesSnapshot) {
        let url = resolvedFileURL()
        let written = DispatchSemaphore(value: 0)
        lock.lock()
        lastAppliedSnapshot = snapshot
        lock.unlock()
        persistenceQueue.async {
            Self.saveToDisk(snapshot, fileURL: url)
            written.signal()
        }
        _ = written.wait(timeout: .now() + 2.0)
    }

    /// Points the store at `directory` (a `.devtype` package or local support directory).
    /// When `migrateExisting` is true, writes the current portable preferences to disk;
    /// when false (linking an existing package), loads and applies `preferences.json` from disk.
    public func adoptLibraryDirectory(_ directory: URL, migrateExisting: Bool = true) {
        lock.lock()
        guard explicitFileURL == nil else {
            lock.unlock()
            return
        }
        adoptedDirectory = directory
        lock.unlock()

        let targetURL = directory.appendingPathComponent(LibraryPackage.preferencesFileName)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        if migrateExisting {
            let snapshot = currentSnapshot()
            saveSnapshot(snapshot)
        } else if let loaded = Self.loadFromDisk(fileURL: targetURL) {
            applySnapshot(loaded, persistToDisk: false)
        }

        restartWatcherIfNeeded(for: directory)
    }

    /// Reloads `preferences.json` from disk via `NSFileCoordinator` and applies any portable changes.
    public func reloadFromDisk() {
        let url = resolvedFileURL()
        guard FileManager.default.fileExists(atPath: url.path),
              let loaded = Self.loadFromDisk(fileURL: url) else {
            return
        }
        lock.lock()
        let previous = lastAppliedSnapshot
        lock.unlock()
        guard loaded != previous else { return }
        applySnapshot(loaded, persistToDisk: false)
    }

    private func syncCurrentDefaultsToPackageIfActive() {
        let url = resolvedFileURL()
        guard LibraryPackage.isPackageURL(url.deletingLastPathComponent()) || explicitFileURL != nil else {
            return
        }
        let snapshot = currentSnapshot()
        lock.lock()
        let previous = lastAppliedSnapshot
        lock.unlock()
        if let previous, Self.samePortableValues(previous, snapshot) {
            return
        }
        saveSnapshot(snapshot)
    }

    private static func samePortableValues(
        _ lhs: SyncedPreferencesSnapshot,
        _ rhs: SyncedPreferencesSnapshot
    ) -> Bool {
        lhs.expansionUndoEnabled == rhs.expansionUndoEnabled
            && lhs.appLanguageRawValue == rhs.appLanguageRawValue
            && lhs.conflictDetectionEnabled == rhs.conflictDetectionEnabled
            && lhs.scriptMacrosTimeout == rhs.scriptMacrosTimeout
            && lhs.voiceToneRawValue == rhs.voiceToneRawValue
            && lhs.voiceAutoPunctuate == rhs.voiceAutoPunctuate
            && lhs.voiceRemoveDisfluencies == rhs.voiceRemoveDisfluencies
            && lhs.voiceSoundFeedback == rhs.voiceSoundFeedback
            && lhs.voiceVerbatimMode == rhs.voiceVerbatimMode
            && lhs.voiceActivationModeRawValue == rhs.voiceActivationModeRawValue
            && lhs.speechSynthesisEnabled == rhs.speechSynthesisEnabled
            && lhs.speechVoiceIdentifier == rhs.speechVoiceIdentifier
            && lhs.speechAutoDetectLanguage == rhs.speechAutoDetectLanguage
            && lhs.speechRate == rhs.speechRate
            && lhs.speechPitch == rhs.speechPitch
            && lhs.speechVolume == rhs.speechVolume
            && lhs.voiceOverFeedbackRawValue == rhs.voiceOverFeedbackRawValue
            && lhs.messageSpeechRawValue == rhs.messageSpeechRawValue
            && lhs.macroCounters == rhs.macroCounters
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

    public static func encodeSnapshot(_ snapshot: SyncedPreferencesSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(snapshot)
    }

    public static func decodeSnapshot(from data: Data) throws -> SyncedPreferencesSnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SyncedPreferencesSnapshot.self, from: data)
    }

    private static func loadFromDisk(fileURL: URL) -> SyncedPreferencesSnapshot? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            let data = try LibraryPackage.coordinatedReadMember(
                at: fileURL,
                maxBytes: LibraryPackage.maxSidecarBytes
            )
            return try decodeSnapshot(from: data)
        } catch {
            DevTypeLog.store.error(
                "[Store] Failed to read synced preferences \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return nil
        }
    }

    private static func saveToDisk(_ snapshot: SyncedPreferencesSnapshot, fileURL: URL) {
        do {
            let data = try encodeSnapshot(snapshot)
            try LibraryPackage.coordinatedWriteMember(data, to: fileURL)
        } catch {
            DevTypeLog.store.error(
                "[Store] Failed to save synced preferences \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
        }
    }
}
