import Foundation
import CoreMedia

// MARK: - Identifiers & Generation

public struct VoiceSessionID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: UUID

    public init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }

    public var description: String {
        rawValue.uuidString
    }
}

public struct SessionGeneration: Hashable, Codable, Sendable, Comparable {
    public let rawValue: UInt64

    public init(rawValue: UInt64 = 0) {
        self.rawValue = rawValue
    }

    public func next() -> SessionGeneration {
        SessionGeneration(rawValue: rawValue + 1)
    }

    public static func < (lhs: SessionGeneration, rhs: SessionGeneration) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

// MARK: - Privacy Route

/// How capture is driven: hold the hotkey, or lock in for hands-free dictation.
public enum DictationMode: String, Codable, Equatable, Sendable {
    case hold
    case handsFree
}

public enum PrivacyRoute: String, Codable, Sendable {
    case onDeviceOnly
    case localNetworkOnly
    case cloudPermitted

    /// Whether a session on this route may use a provider declaring `providerRoute`.
    ///
    /// A provider may only ever be *narrower* than the session, never wider. This is the
    /// rule that keeps a stale preference or a mis-built snapshot from sending audio
    /// somewhere the user excluded, so it has exactly one implementation — both registries
    /// call this rather than each carrying a copy that could drift.
    public func permits(_ providerRoute: PrivacyRoute) -> Bool {
        switch self {
        case .onDeviceOnly:     return providerRoute == .onDeviceOnly
        case .localNetworkOnly: return providerRoute != .cloudPermitted
        case .cloudPermitted:   return true
        }
    }
}

// MARK: - Provider Descriptors & Evidence

/// Identity a privacy route can be recovered from. Speech and correction descriptors
/// both carry these two fields; the route lookup uses that and nothing else.
public protocol PrivacyIdentified: Sendable {
    var id: String { get }
    var privacyRoute: PrivacyRoute { get }
}

/// Probes a set of providers and returns the ones the session route permits, sorted by id.
///
/// Speech and correction registries keep their own resolution policy. This is only the
/// inventory loop they both used to copy.
public enum ProviderAvailability {
    public static func available<Provider, Descriptor: PrivacyIdentified>(
        _ providers: some Collection<Provider>,
        for privacyRoute: PrivacyRoute,
        descriptor: (Provider) -> Descriptor,
        probe: (Provider) async -> ProviderReadiness
    ) async -> [(descriptor: Descriptor, readiness: ProviderReadiness)] {
        var results: [(descriptor: Descriptor, readiness: ProviderReadiness)] = []
        for provider in providers where privacyRoute.permits(descriptor(provider).privacyRoute) {
            results.append((descriptor(provider), await probe(provider)))
        }
        return results.sorted { $0.descriptor.id < $1.descriptor.id }
    }

    public static func list<Provider, Descriptor: PrivacyIdentified>(
        _ providers: some Collection<Provider>,
        _ route: PrivacyRoute,
        _ descriptor: (Provider) -> Descriptor,
        _ probe: (Provider) async -> ProviderReadiness
    ) async -> [(descriptor: Descriptor, readiness: ProviderReadiness)] {
        await available(providers, for: route, descriptor: descriptor, probe: probe)
    }
}

public typealias SpeechProviderProbe = [(descriptor: SpeechProviderDescriptor, readiness: ProviderReadiness)]
public typealias CorrectionProviderProbe = [(descriptor: CorrectionProviderDescriptor, readiness: ProviderReadiness)]
public typealias SynthesisProviderProbe = [(descriptor: SynthesisProviderDescriptor, readiness: ProviderReadiness)]

public struct SpeechProviderDescriptor: Hashable, Codable, Sendable {
    public let id: String
    public let displayName: String
    public let modelVersion: String
    public let privacyRoute: PrivacyRoute
    public let supportsStreaming: Bool
    public let supportsContextualStrings: Bool

    public init(
        id: String,
        displayName: String,
        modelVersion: String,
        privacyRoute: PrivacyRoute,
        supportsStreaming: Bool = false,
        supportsContextualStrings: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.modelVersion = modelVersion
        self.privacyRoute = privacyRoute
        self.supportsStreaming = supportsStreaming
        self.supportsContextualStrings = supportsContextualStrings
    }
}

extension SpeechProviderDescriptor: PrivacyIdentified {}

public struct CorrectionProviderDescriptor: Hashable, Codable, Sendable {
    public let id: String
    public let displayName: String
    public let modelVersion: String
    public let privacyRoute: PrivacyRoute
    public let supportsStructuredOutput: Bool

    public init(
        id: String,
        displayName: String,
        modelVersion: String,
        privacyRoute: PrivacyRoute,
        supportsStructuredOutput: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.modelVersion = modelVersion
        self.privacyRoute = privacyRoute
        self.supportsStructuredOutput = supportsStructuredOutput
    }
}

extension CorrectionProviderDescriptor: PrivacyIdentified {}

public struct SynthesisProviderDescriptor: Hashable, Codable, Sendable {
    public let id: String
    public let displayName: String
    public let modelVersion: String
    public let privacyRoute: PrivacyRoute
    public let supportsProgressCallbacks: Bool
    public let supportsVoiceCatalog: Bool
    public let supportsStreaming: Bool

    public init(
        id: String,
        displayName: String,
        modelVersion: String,
        privacyRoute: PrivacyRoute,
        supportsProgressCallbacks: Bool = true,
        supportsVoiceCatalog: Bool = false,
        supportsStreaming: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.modelVersion = modelVersion
        self.privacyRoute = privacyRoute
        self.supportsProgressCallbacks = supportsProgressCallbacks
        self.supportsVoiceCatalog = supportsVoiceCatalog
        self.supportsStreaming = supportsStreaming
    }
}

extension SynthesisProviderDescriptor: PrivacyIdentified {}

public struct ProviderEvidence: Hashable, Codable, Sendable {
    public let providerID: String
    public let modelVersion: String
    public let probeTimestamp: Date
    public let capabilities: [String]
    public let contextLimits: Int?

    public init(
        providerID: String,
        modelVersion: String,
        probeTimestamp: Date = Date(),
        capabilities: [String] = [],
        contextLimits: Int? = nil
    ) {
        self.providerID = providerID
        self.modelVersion = modelVersion
        self.probeTimestamp = probeTimestamp
        self.capabilities = capabilities
        self.contextLimits = contextLimits
    }
}

public enum VoicePermissionKind: String, Codable, Sendable, Equatable {
    case microphone
    case speechRecognition
    case accessibility
}

public enum ConfigurationRequirement: String, Codable, Sendable, Equatable {
    case missingAPIKey
    case missingEndpoint
    case missingModelDownload
    case invalidEndpointFormat
    /// The provider is switched off by a user preference (for example the AI master switch or
    /// "Proofread before insert"), not missing anything it could download or be given.
    case disabledInSettings
}

public enum ProviderReadiness: Sendable, Equatable {
    case ready(ProviderEvidence)
    case downloading(progress: Double?)
    case requiresPermission(VoicePermissionKind)
    case requiresConfiguration(ConfigurationRequirement)
    case temporarilyUnavailable(retryAfterSeconds: Double?, reason: FailureCode)
    case incompatible(reason: FailureCode)
    case corrupt(reason: FailureCode)
    case unsupported(reason: FailureCode)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}

// MARK: - Failure Taxonomy

public enum FailureStage: String, Codable, Sendable {
    case audioCapture
    case audioFinalization
    case recognition
    case rawValidation
    case correction
    case correctionValidation
    case persistence
    case delivery
    case synthesis
    case protocolViolation
}

public enum FailureCode: String, Codable, Sendable, CaseIterable {
    case noMicrophone
    case microphonePermissionDenied
    case accessibilityPermissionDenied
    case zeroFramesCaptured
    case captureBackpressure
    case deviceChangeInterrupted
    case diskFull
    case audioEncodingFailed
    case missingAPIKey
    case credentialUnavailable
    case cloudAudioConsentRequired
    case speechRecognitionPermissionDenied
    case authFailed
    case endpointUnreachable
    case noReadyProvider
    case modelNotFound
    case modelDigestMismatch
    case modelLoadFailed
    case rateLimited
    case quotaExhausted
    case requestTimeout
    case speechNoSpeech
    case speechCoverageGap
    case speechRepeatedLoop
    case speechProtocolViolation
    case correctionRefusal
    case correctionHallucination
    case correctionProtectedSpanAltered
    case correctionUnsupportedEdit
    case correctionTimeout
    case targetLeaseExpired
    case targetAppTerminated
    case secureInputActive
    case manifestWriteFailed
    case staleGeneration
    case buildLacksSpeechAnalyzer
    /// The input device is present but stopped sending audio (or never started).
    case microphoneStalled
    /// The capture path broke its own contract (inactive capture finalized, empty artifact).
    case captureProtocolViolation
    case synthesisDisabled
    case synthesisSecretRefused
    case synthesisInputTooLarge
    case synthesisVoiceNotPermitted
    case synthesisFailed
}

public enum RetryClass: String, Codable, Sendable {
    case none
    case immediateSameRoute
    case jitteredBackoff
    case afterUserAction
}

public enum ArtifactState: String, Codable, Sendable {
    case absent
    case partial
    case durable
    case corrupted
}

public enum UserAction: String, Codable, Sendable, CaseIterable {
    case grantMicrophonePermission
    case grantAccessibilityPermission
    case enterAPIKey
    case configureEndpoint
    case downloadModel
    case freeDiskSpace
    case retryWithOtherProvider
    case reviewInHistory

    /// Whether performing this action makes a retry viable.
    ///
    /// `reviewInHistory` is the one that does not: it tells the user the audio survived and
    /// where to find it, not how to make the operation succeed. Everything else is a remedy —
    /// a grant, a key, an endpoint, a download, disk space, a different provider — and a
    /// failure that names one is recoverable once the user has acted on it.
    public var isRemedy: Bool {
        switch self {
        case .grantMicrophonePermission, .grantAccessibilityPermission, .enterAPIKey,
             .configureEndpoint, .downloadModel, .freeDiskSpace, .retryWithOtherProvider:
            return true
        case .reviewInHistory:
            return false
        }
    }

    /// Localisation key for the sentence that tells the user how to act on this.
    ///
    /// A failure that names a `userAction` knows the remedy; before this existed the remedy was
    /// computed and then dropped, so `manifestWriteFailed` — which carries `.freeDiskSpace` —
    /// reached the user as "Could not save the session" and nothing else. The fault was named;
    /// the fix was not.
    public var remedyKey: String {
        switch self {
        case .grantMicrophonePermission: return "voice.remedy.grantMicrophone"
        case .grantAccessibilityPermission: return "voice.remedy.grantAccessibility"
        case .enterAPIKey: return "voice.remedy.enterAPIKey"
        case .configureEndpoint: return "voice.remedy.configureEndpoint"
        case .downloadModel: return "voice.remedy.downloadModel"
        case .freeDiskSpace: return "voice.remedy.freeDiskSpace"
        case .retryWithOtherProvider: return "voice.remedy.otherProvider"
        case .reviewInHistory: return "voice.remedy.reviewInHistory"
        }
    }
}

public struct VoiceFailure: Error, Codable, Sendable, Equatable {
    public let stage: FailureStage
    public let code: FailureCode
    public let providerID: String?
    public let retryClass: RetryClass
    public let artifactState: ArtifactState
    public let userAction: UserAction?
    public let diagnosticID: UUID
    public let redactedDetail: String?

    public init(
        stage: FailureStage,
        code: FailureCode,
        providerID: String? = nil,
        retryClass: RetryClass = .none,
        artifactState: ArtifactState = .absent,
        userAction: UserAction? = nil,
        diagnosticID: UUID = UUID(),
        redactedDetail: String? = nil
    ) {
        self.stage = stage
        self.code = code
        self.providerID = providerID
        self.retryClass = retryClass
        self.artifactState = artifactState
        self.userAction = userAction
        self.diagnosticID = diagnosticID
        self.redactedDetail = redactedDetail
    }

    /// The retry class actually in force, reconciled against `userAction`.
    ///
    /// `retryClass` defaults to `.none` and `userAction` defaults to `nil`, independently, and
    /// nothing tied them together — so one failure could say "grant microphone permission" and
    /// "not recoverable" in the same breath. That combination reached a diagnostic report as
    /// `code=noMicrophone … recoverability=notRecoverable`, telling whoever read it that nothing
    /// could be done about a permission the user can grant in System Settings.
    ///
    /// Reconciled here rather than at the construction sites because the sites are where the
    /// mistake keeps being made — three of them had it, one with an explicit `.none` — and
    /// because this is the single value every consumer already reads. `.none` beside a
    /// non-remedy action stays `.none`.
    public var effectiveRetryClass: RetryClass {
        guard retryClass == .none, userAction?.isRemedy == true else { return retryClass }
        return .afterUserAction
    }
}

// MARK: - Speech Recognition Contracts

public struct AudioArtifact: Codable, Sendable, Equatable {
    public let fileURL: URL
    public let format: String
    public let sampleRate: Double
    public let channelCount: Int
    public let frameCount: Int64
    public let durationSeconds: Double
    public let byteCount: Int64
    public let sha256Hex: String
    public let gapCount: Int

    public init(
        fileURL: URL,
        format: String = "caf",
        sampleRate: Double = 16000,
        channelCount: Int = 1,
        // No defaults for the three measurements: a defaulted zero silently builds an artifact the
        // reducer rejects as unrecognizable, so every caller must state what it captured.
        frameCount: Int64,
        durationSeconds: Double,
        byteCount: Int64,
        sha256Hex: String = "",
        gapCount: Int = 0
    ) {
        self.fileURL = fileURL
        self.format = format
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.frameCount = frameCount
        self.durationSeconds = durationSeconds
        self.byteCount = byteCount
        self.sha256Hex = sha256Hex
        self.gapCount = gapCount
    }
}

public struct VocabularySnapshot: Codable, Sendable, Equatable {
    public let terms: [String]
    public let replacements: [String: String]
    public let hashValueHex: String

    public init(terms: [String] = [], replacements: [String: String] = [:]) {
        self.terms = terms
        self.replacements = replacements
        let sortedTerms = terms.sorted().joined(separator: "|")
        let sortedReplacements = replacements
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=>\($0.value)" }
            .joined(separator: "|")
        let joined = sortedReplacements.isEmpty
            ? sortedTerms
            : "\(sortedTerms)||\(sortedReplacements)"
        self.hashValueHex = String(joined.hashValue)
    }

    private enum CodingKeys: String, CodingKey {
        case terms
        case replacements
        case hashValueHex
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.terms = try container.decode([String].self, forKey: .terms)
        self.replacements = try container.decodeIfPresent([String: String].self, forKey: .replacements) ?? [:]
        self.hashValueHex = try container.decode(String.self, forKey: .hashValueHex)
    }
}

public struct SpeechRequest: Sendable {
    public let sessionID: VoiceSessionID
    public let generation: SessionGeneration
    public let audio: AudioArtifact
    public let locale: Locale
    public let dictationLanguage: DictationLanguage
    public let vocabulary: VocabularySnapshot
    public let tone: ToneCategory
    public let verbatim: Bool
    public let deadline: Date
    public let privacyRoute: PrivacyRoute
    /// The model the session manifest recorded for a model-selecting provider (embedded Whisper).
    /// `nil` lets the provider use its current selection (re-transcription, batch jobs).
    public let speechModelID: String?

    public init(
        sessionID: VoiceSessionID,
        generation: SessionGeneration,
        audio: AudioArtifact,
        locale: Locale = Locale.current,
        dictationLanguage: DictationLanguage = .system,
        vocabulary: VocabularySnapshot = VocabularySnapshot(),
        tone: ToneCategory = .neutral,
        verbatim: Bool = false,
        deadline: Date,
        privacyRoute: PrivacyRoute,
        speechModelID: String? = nil
    ) {
        self.sessionID = sessionID
        self.generation = generation
        self.audio = audio
        self.locale = locale
        self.dictationLanguage = dictationLanguage
        self.speechModelID = speechModelID
        self.vocabulary = vocabulary
        self.tone = tone
        self.verbatim = verbatim
        self.deadline = deadline
        self.privacyRoute = privacyRoute
    }
}

public enum Finality: String, Codable, Sendable {
    case volatile
    case final
}

public struct SpeechAlternative: Codable, Sendable, Equatable {
    public let text: String
    public let confidence: Double?

    public init(text: String, confidence: Double? = nil) {
        self.text = text
        self.confidence = confidence
    }
}

public struct SpeechSegment: Codable, Sendable, Equatable {
    // Provider-neutral storage budgets, shared with the native analyzer accumulator.
    static let maximumSegments = 4_096
    static let maximumTranscriptBytes = 1_048_576
    static let maximumResultBytes = 131_072
    static let maximumAlternatives = 32
    static let maximumIDBytes = 256

    public let segmentID: String
    public let revision: UInt64
    public let startSeconds: Double
    public let durationSeconds: Double
    public let text: String
    public let alternatives: [SpeechAlternative]
    public let confidence: Double?
    public let finality: Finality

    public init(
        segmentID: String,
        revision: UInt64 = 1,
        startSeconds: Double = 0,
        durationSeconds: Double = 0,
        text: String,
        alternatives: [SpeechAlternative] = [],
        confidence: Double? = nil,
        finality: Finality = .volatile
    ) {
        self.segmentID = segmentID
        self.revision = revision
        self.startSeconds = startSeconds
        self.durationSeconds = durationSeconds
        self.text = text
        self.alternatives = alternatives
        self.confidence = confidence
        self.finality = finality
    }

    /// Replays are idempotent. A final promotion at the same revision is supported for
    /// providers that finalize their last partial without incrementing its sequence number.
    func canReplace(revision previousRevision: UInt64, finality previousFinality: Finality) -> Bool {
        guard previousFinality != .final || finality == .final else { return false }
        return revision > previousRevision
            || (revision == previousRevision && previousFinality == .volatile && finality == .final)
    }

    /// Includes alternatives and identity, which also consume retained memory. Nil is an
    /// invalid provider result, never a zero-cost result that passed validation.
    var validatedStorageBytes: Int? {
        let idBytes = segmentID.utf8.count
        guard idBytes > 0, idBytes <= Self.maximumIDBytes,
              startSeconds.isFinite, startSeconds >= 0,
              durationSeconds.isFinite, durationSeconds >= 0,
              Self.validConfidence(confidence), alternatives.count <= Self.maximumAlternatives else { return nil }
        var bytes = text.utf8.count
        guard bytes <= Self.maximumResultBytes else { return nil }
        for alternative in alternatives {
            let additional = alternative.text.utf8.count
            guard Self.validConfidence(alternative.confidence),
                  additional <= Self.maximumResultBytes - bytes else { return nil }
            bytes += additional
        }
        return bytes + idBytes
    }

    private static func validConfidence(_ confidence: Double?) -> Bool {
        guard let confidence else { return true }
        return confidence.isFinite && (0...1).contains(confidence)
    }
}

public struct SpeechMetricsSample: Codable, Sendable, Equatable {
    public let audioLevel: Float
    public let processedFrames: Int64
    public let latencyMs: Double
    public let flacEncodeMs: Double?

    public init(
        audioLevel: Float,
        processedFrames: Int64,
        latencyMs: Double,
        flacEncodeMs: Double? = nil
    ) {
        self.audioLevel = audioLevel
        self.processedFrames = processedFrames
        self.latencyMs = latencyMs
        self.flacEncodeMs = flacEncodeMs
    }
}

public struct SpeechCompletion: Codable, Sendable, Equatable {
    public let rawTranscript: RawTranscript
    public let finalSegmentCount: Int
    public let totalDurationSeconds: Double

    public init(rawTranscript: RawTranscript, finalSegmentCount: Int, totalDurationSeconds: Double) {
        self.rawTranscript = rawTranscript
        self.finalSegmentCount = finalSegmentCount
        self.totalDurationSeconds = totalDurationSeconds
    }
}

public enum SpeechEvent: Sendable {
    case segment(SpeechSegment)
    case metrics(SpeechMetricsSample)
    case completed(SpeechCompletion)
}

public struct RawTranscript: Codable, Sendable, Equatable {
    public let text: String
    public let localeIdentifier: String
    public let confidence: Double?
    public let providerID: String
    public let modelVersion: String
    public let latencyMs: Double
    public let audioSHA256: String
    public let isFinal: Bool

    public init(
        text: String,
        localeIdentifier: String,
        confidence: Double? = nil,
        providerID: String,
        modelVersion: String,
        latencyMs: Double = 0,
        audioSHA256: String = "",
        isFinal: Bool = true
    ) {
        self.text = text
        self.localeIdentifier = localeIdentifier
        self.confidence = confidence
        self.providerID = providerID
        self.modelVersion = modelVersion
        self.latencyMs = latencyMs
        self.audioSHA256 = audioSHA256
        self.isFinal = isFinal
    }
}

// MARK: - Correction Contracts

public enum CorrectionTone: String, Codable, Sendable, CaseIterable {
    case exact
    case standard
    case professional
    case casual
    case code
}

public struct CorrectionPolicy: Codable, Sendable, Equatable {
    public let tone: CorrectionTone
    public let allowDisfluencyRemoval: Bool
    public let allowFalseStartRemoval: Bool
    public let allowSpokenPunctuation: Bool
    public let allowNumberFormatting: Bool
    public let preserveProtectedSpans: Bool
    public let maxAdditionRatio: Double
    public let maxDeletionRatio: Double

    /// The most of a transcript a correction may remove and still be called a correction.
    ///
    /// Named because two components enforce it: `CorrectionValidator`, against the raw
    /// transcript, and `VoiceInsertionService`, against the text already on the user's
    /// screen. Both must mean the same thing by "this is a proofread, not a loss".
    public static let defaultMaxDeletionRatio = 0.40

    public init(
        tone: CorrectionTone = .standard,
        allowDisfluencyRemoval: Bool = true,
        allowFalseStartRemoval: Bool = true,
        allowSpokenPunctuation: Bool = true,
        allowNumberFormatting: Bool = true,
        preserveProtectedSpans: Bool = true,
        maxAdditionRatio: Double = 0.25,
        maxDeletionRatio: Double = CorrectionPolicy.defaultMaxDeletionRatio
    ) {
        self.tone = tone
        self.allowDisfluencyRemoval = allowDisfluencyRemoval
        self.allowFalseStartRemoval = allowFalseStartRemoval
        self.allowSpokenPunctuation = allowSpokenPunctuation
        self.allowNumberFormatting = allowNumberFormatting
        self.preserveProtectedSpans = preserveProtectedSpans
        self.maxAdditionRatio = maxAdditionRatio
        self.maxDeletionRatio = maxDeletionRatio
    }
}

public enum ProtectedSpanKind: String, Codable, Sendable {
    case url
    case email
    case filePath
    case shellFlag
    case codeIdentifier
    case numberWithUnit
    case dateTime
    case currency
    case versionNumber
    case customDictionary
    case quotedLiteral
}

public struct ProtectedSpan: Codable, Sendable, Equatable {
    public let kind: ProtectedSpanKind
    public let originalText: String
    public let canonicalForm: String
    public let utf16RangeStart: Int
    public let utf16RangeLength: Int

    public init(
        kind: ProtectedSpanKind,
        originalText: String,
        canonicalForm: String,
        utf16RangeStart: Int,
        utf16RangeLength: Int
    ) {
        self.kind = kind
        self.originalText = originalText
        self.canonicalForm = canonicalForm
        self.utf16RangeStart = utf16RangeStart
        self.utf16RangeLength = utf16RangeLength
    }
}

public enum CorrectionEditKind: String, Codable, Sendable {
    case punctuation
    case capitalization
    case whitespace
    case disfluencyRemoval
    case falseStartRemoval
    case numberFormatting
    case dictionaryReplacement
    case unsupported
}

public struct CorrectionEdit: Codable, Sendable, Equatable {
    public let kind: CorrectionEditKind
    public let utf16Start: Int
    public let utf16Length: Int
    public let before: String
    public let after: String

    public init(
        kind: CorrectionEditKind,
        utf16Start: Int,
        utf16Length: Int,
        before: String,
        after: String
    ) {
        self.kind = kind
        self.utf16Start = utf16Start
        self.utf16Length = utf16Length
        self.before = before
        self.after = after
    }
}

public struct CorrectionRequest: Sendable {
    public let sessionID: VoiceSessionID
    public let generation: SessionGeneration
    public let rawTranscript: String
    public let locale: Locale
    public let dictationLanguage: DictationLanguage
    public let policy: CorrectionPolicy
    public let protectedSpans: [ProtectedSpan]
    public let vocabulary: VocabularySnapshot
    public let deadline: Date
    public let privacyRoute: PrivacyRoute

    public init(
        sessionID: VoiceSessionID,
        generation: SessionGeneration,
        rawTranscript: String,
        locale: Locale = Locale.current,
        dictationLanguage: DictationLanguage = .system,
        policy: CorrectionPolicy = CorrectionPolicy(),
        protectedSpans: [ProtectedSpan] = [],
        vocabulary: VocabularySnapshot = VocabularySnapshot(),
        deadline: Date,
        privacyRoute: PrivacyRoute
    ) {
        self.sessionID = sessionID
        self.generation = generation
        self.rawTranscript = rawTranscript
        self.locale = locale
        self.dictationLanguage = dictationLanguage
        self.policy = policy
        self.protectedSpans = protectedSpans
        self.vocabulary = vocabulary
        self.deadline = deadline
        self.privacyRoute = privacyRoute
    }
}

public struct CorrectionCandidate: Codable, Sendable, Equatable {
    public let text: String
    public let providerID: String
    public let modelVersion: String
    public let edits: [CorrectionEdit]
    public let latencyMs: Double
    public let promptVersion: String
    public let refusalDetected: Bool
    /// False when the provider stopped for a reason other than a finished `stop`
    /// (length cap, omitted reason, filter, or Ollama `done: false`).
    /// Missing on older payloads, which were stored before this was observed.
    public let modelStopIsComplete: Bool
    /// Total chunks processed to produce this candidate (1 for unchunked requests).
    public let totalChunks: Int
    /// Number of chunks that fell back to raw text due to model failure or deadline expiry.
    public let fallbackChunks: Int

    /// Alias for chunks that degraded to raw fallback text.
    public var degradedChunks: Int { fallbackChunks }

    /// Whether any chunk fell back to raw text instead of being corrected by the model.
    public var isDegraded: Bool { fallbackChunks > 0 }

    public init(
        text: String,
        providerID: String,
        modelVersion: String,
        edits: [CorrectionEdit] = [],
        latencyMs: Double = 0,
        promptVersion: String = "1.0",
        refusalDetected: Bool = false,
        modelStopIsComplete: Bool = true,
        totalChunks: Int = 1,
        fallbackChunks: Int = 0
    ) {
        self.text = text
        self.providerID = providerID
        self.modelVersion = modelVersion
        self.edits = edits
        self.latencyMs = latencyMs
        self.promptVersion = promptVersion
        self.refusalDetected = refusalDetected
        self.modelStopIsComplete = modelStopIsComplete
        self.totalChunks = totalChunks
        self.fallbackChunks = fallbackChunks
    }

    private enum CodingKeys: String, CodingKey {
        case text
        case providerID
        case modelVersion
        case edits
        case latencyMs
        case promptVersion
        case refusalDetected
        case modelStopIsComplete
        case totalChunks
        case fallbackChunks
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        providerID = try container.decode(String.self, forKey: .providerID)
        modelVersion = try container.decode(String.self, forKey: .modelVersion)
        edits = try container.decode([CorrectionEdit].self, forKey: .edits)
        latencyMs = try container.decode(Double.self, forKey: .latencyMs)
        promptVersion = try container.decode(String.self, forKey: .promptVersion)
        refusalDetected = try container.decode(Bool.self, forKey: .refusalDetected)
        modelStopIsComplete = try container.decodeIfPresent(Bool.self, forKey: .modelStopIsComplete) ?? true
        totalChunks = try container.decodeIfPresent(Int.self, forKey: .totalChunks) ?? 1
        fallbackChunks = try container.decodeIfPresent(Int.self, forKey: .fallbackChunks) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        try container.encode(providerID, forKey: .providerID)
        try container.encode(modelVersion, forKey: .modelVersion)
        try container.encode(edits, forKey: .edits)
        try container.encode(latencyMs, forKey: .latencyMs)
        try container.encode(promptVersion, forKey: .promptVersion)
        try container.encode(refusalDetected, forKey: .refusalDetected)
        try container.encode(modelStopIsComplete, forKey: .modelStopIsComplete)
        try container.encode(totalChunks, forKey: .totalChunks)
        try container.encode(fallbackChunks, forKey: .fallbackChunks)
    }
}

public enum ValidationOutcome: Codable, Sendable, Equatable {
    case accepted(metrics: [String: Double])
    case rejected(reasons: [FailureCode])
    case fallbackToRaw(reason: FailureCode)
    case notApplicable
}

public struct FinalTranscript: Codable, Sendable, Equatable {
    public let text: String
    public let rawTranscript: RawTranscript
    public let correctionCandidate: CorrectionCandidate?
    public let validationOutcome: ValidationOutcome
    public let timestamp: Date

    public init(
        text: String,
        rawTranscript: RawTranscript,
        correctionCandidate: CorrectionCandidate? = nil,
        validationOutcome: ValidationOutcome,
        timestamp: Date = Date()
    ) {
        self.text = text
        self.rawTranscript = rawTranscript
        self.correctionCandidate = correctionCandidate
        self.validationOutcome = validationOutcome
        self.timestamp = timestamp
    }
}

// MARK: - Target Lease & Delivery

public struct TargetLease: Codable, Sendable, Equatable {
    public let bundleIdentifier: String?
    public let processIdentifier: Int32
    public let targetElementDescription: String?
    public let acquiredAt: Date

    public init(
        bundleIdentifier: String?,
        processIdentifier: Int32,
        targetElementDescription: String? = nil,
        acquiredAt: Date = Date()
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.processIdentifier = processIdentifier
        self.targetElementDescription = targetElementDescription
        self.acquiredAt = acquiredAt
    }
}

public enum DeliveryEvidenceQuality: String, Codable, Sendable {
    case verifiedDirectAX
    case settledUnverifiedPaste
    case clipboardOnly
    case targetMismatch
    case secureInputRefused
    case permissionDenied
    case timedOut
    case cancelled
    case failed
}

public struct DeliveryReceipt: Codable, Sendable, Equatable {
    public let sessionID: VoiceSessionID
    public let generation: SessionGeneration
    public let targetLease: TargetLease
    public let deliveredTextLength: Int
    public let evidenceQuality: DeliveryEvidenceQuality
    public let deliveredAt: Date
    public let latencyMs: Double

    public init(
        sessionID: VoiceSessionID,
        generation: SessionGeneration,
        targetLease: TargetLease,
        deliveredTextLength: Int,
        evidenceQuality: DeliveryEvidenceQuality,
        deliveredAt: Date = Date(),
        latencyMs: Double = 0
    ) {
        self.sessionID = sessionID
        self.generation = generation
        self.targetLease = targetLease
        self.deliveredTextLength = deliveredTextLength
        self.evidenceQuality = evidenceQuality
        self.deliveredAt = deliveredAt
        self.latencyMs = latencyMs
    }
}

// MARK: - Session Phases & Commands

public enum SessionPhase: Codable, Sendable, Equatable {
    case preparing
    case capturing(mode: DictationMode)
    case finalizingAudio
    case recognizing
    case validatingRaw
    case correcting
    case validatingCorrection
    case readyForDelivery
    case delivering
    case completed(SessionOutcome)
    case failed(VoiceFailure)
    case cancelled
    case recoverable(lastPhase: String)
}

public enum SavedNotInsertedCause: String, Codable, Sendable, Equatable {
    case targetChanged
    case deliveryRefused
}

public enum SessionOutcome: Codable, Sendable, Equatable {
    case inserted(DeliveryReceipt)
    case savedButNotInserted(reason: String, cause: SavedNotInsertedCause = .deliveryRefused)
    case copiedToClipboard(characterCount: Int)
    case voiceCommandExecuted(command: String)
}
