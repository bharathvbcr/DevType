import CryptoKit
import ExpanderEngine
import Foundation

public enum VoiceEvalCategory: String, Codable, CaseIterable, Sendable, Hashable {
    case clean
    case noisy
    case accent
    case technical
    case selfCorrection
    case silence
}

public enum VoiceEvalNoiseBand: String, Codable, CaseIterable, Sendable, Hashable {
    case silent
    case quiet
    case office
    case cafe
    case street
}

public enum VoiceEvalLengthBand: String, Codable, CaseIterable, Sendable, Hashable {
    case tooShort
    case short
    case medium
    case long
}

public struct VoiceEvalClip: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let audioFile: String
    public let sha256: String
    public let category: VoiceEvalCategory
    public let noiseBand: VoiceEvalNoiseBand
    public let lengthBand: VoiceEvalLengthBand
    public let locale: String
    public let accent: String
    public let durationSeconds: Double
    public let sampleRate: Int
    public let channelCount: Int
    public let frameCount: Int64
    public let byteCount: Int64
    public let referenceTranscript: String
    public let rawAsrExpected: String?
    public let expectedProtectedSpans: [String]
    public let dictionaryTerms: [String]
    public let dictionaryReplacements: [String: String]
    public let isSilentOrTooShort: Bool
    public let transcriptVerifiedBy: String
    public let license: String
    public let consentRecorded: Bool

    public init(
        id: String,
        audioFile: String,
        sha256: String,
        category: VoiceEvalCategory,
        noiseBand: VoiceEvalNoiseBand,
        lengthBand: VoiceEvalLengthBand,
        locale: String = "en-US",
        accent: String = "general-american",
        durationSeconds: Double,
        sampleRate: Int = 16_000,
        channelCount: Int = 1,
        frameCount: Int64,
        byteCount: Int64,
        referenceTranscript: String,
        rawAsrExpected: String? = nil,
        expectedProtectedSpans: [String] = [],
        dictionaryTerms: [String] = [],
        dictionaryReplacements: [String: String] = [:],
        isSilentOrTooShort: Bool = false,
        transcriptVerifiedBy: String = "human",
        license: String = "CC0-1.0",
        consentRecorded: Bool = true
    ) {
        self.id = id
        self.audioFile = audioFile
        self.sha256 = sha256
        self.category = category
        self.noiseBand = noiseBand
        self.lengthBand = lengthBand
        self.locale = locale
        self.accent = accent
        self.durationSeconds = durationSeconds
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.frameCount = frameCount
        self.byteCount = byteCount
        self.referenceTranscript = referenceTranscript
        self.rawAsrExpected = rawAsrExpected
        self.expectedProtectedSpans = expectedProtectedSpans
        self.dictionaryTerms = dictionaryTerms
        self.dictionaryReplacements = dictionaryReplacements
        self.isSilentOrTooShort = isSilentOrTooShort
        self.transcriptVerifiedBy = transcriptVerifiedBy
        self.license = license
        self.consentRecorded = consentRecorded
    }

    /// Reference string for raw ASR scoring (before deterministic/LLM correction).
    public var rawReference: String {
        rawAsrExpected ?? referenceTranscript
    }

    /// Builds an `AudioArtifact` suitable for `SpeechRequest` given the corpus base directory.
    public func audioArtifact(baseDirectory: URL) -> AudioArtifact {
        AudioArtifact(
            fileURL: baseDirectory.appendingPathComponent(audioFile),
            format: "wav",
            sampleRate: Double(sampleRate),
            channelCount: channelCount,
            frameCount: frameCount,
            durationSeconds: durationSeconds,
            byteCount: byteCount,
            sha256Hex: sha256,
            gapCount: 0
        )
    }

    /// Builds a `VocabularySnapshot` for this clip's expected dictionary terms and replacements.
    public var vocabularySnapshot: VocabularySnapshot {
        VocabularySnapshot(terms: dictionaryTerms, replacements: dictionaryReplacements)
    }
}

public struct VoiceEvalManifest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let corpusVersion: String
    public let license: String
    public let consentAttestation: String
    public let clips: [VoiceEvalClip]

    public init(
        schemaVersion: Int = 1,
        corpusVersion: String = "1.0.0",
        license: String = "CC0-1.0",
        consentAttestation: String,
        clips: [VoiceEvalClip]
    ) {
        self.schemaVersion = schemaVersion
        self.corpusVersion = corpusVersion
        self.license = license
        self.consentAttestation = consentAttestation
        self.clips = clips
    }
}

public enum VoiceEvalCorpusError: Error, Equatable, LocalizedError, Sendable {
    case bundledManifestNotFound
    case insufficientClips(actual: Int, minimum: Int)
    case duplicateClipID(String)
    case missingRequiredCategories([VoiceEvalCategory])
    case missingAudioFixture(clipID: String, path: String)
    case audioDigestMismatch(clipID: String, expected: String, actual: String)
    case invalidWAVFormat(clipID: String, detail: String)
    case unverifiedTranscript(clipID: String, verifiedBy: String)
    case missingConsent(clipID: String)
    case nonPermissiveLicense(clipID: String, license: String)
    case inconsistentSilenceTranscript(clipID: String)

    public var errorDescription: String? {
        switch self {
        case .bundledManifestNotFound:
            return "Bundled VoiceEvalCore manifest.json could not be located."
        case .insufficientClips(let actual, let minimum):
            return "Voice eval corpus has \(actual) clips; at least \(minimum) are required."
        case .duplicateClipID(let id):
            return "Duplicate clip ID in voice eval manifest: \(id)"
        case .missingRequiredCategories(let categories):
            let names = categories.map(\.rawValue).sorted().joined(separator: ", ")
            return "Voice eval corpus is missing required categories: \(names)"
        case .missingAudioFixture(let clipID, let path):
            return "Missing audio fixture for clip '\(clipID)' at \(path)"
        case .audioDigestMismatch(let clipID, let expected, let actual):
            return "SHA-256 mismatch for clip '\(clipID)': expected \(expected), got \(actual)"
        case .invalidWAVFormat(let clipID, let detail):
            return "Invalid WAV format for clip '\(clipID)': \(detail)"
        case .unverifiedTranscript(let clipID, let verifiedBy):
            return "Clip '\(clipID)' transcript must be human-verified (found '\(verifiedBy)'); model pseudo-labels are forbidden."
        case .missingConsent(let clipID):
            return "Clip '\(clipID)' does not have recorded consent."
        case .nonPermissiveLicense(let clipID, let license):
            return "Clip '\(clipID)' uses non-permissive license '\(license)'."
        case .inconsistentSilenceTranscript(let clipID):
            return "Clip '\(clipID)' silence flag conflicts with its referenceTranscript."
        }
    }
}

public struct WAVHeaderInfo: Equatable, Sendable {
    public let sampleRate: Int
    public let channelCount: Int
    public let bitsPerSample: Int
    public let dataByteCount: Int
}

public struct VoiceEvalCorpus: Equatable, Sendable {
    public static let minimumClipCount = 15
    public static let requiredCategories: Set<VoiceEvalCategory> = [
        .clean,
        .noisy,
        .technical,
        .selfCorrection,
        .silence
    ]
    public static let permittedLicenses: Set<String> = [
        "CC0-1.0",
        "MIT",
        "Apache-2.0",
        "CC-BY-4.0"
    ]

    public let manifest: VoiceEvalManifest
    public let baseDirectory: URL

    public init(manifest: VoiceEvalManifest, baseDirectory: URL) {
        self.manifest = manifest
        self.baseDirectory = baseDirectory
    }

    public static func loadBundledDefault() throws -> VoiceEvalCorpus {
        guard let resourcesURL = Bundle.module.resourceURL else {
            throw VoiceEvalCorpusError.bundledManifestNotFound
        }
        let directURL = resourcesURL.appendingPathComponent("manifest.json")
        let nestedURL = resourcesURL.appendingPathComponent("Resources/manifest.json")
        if FileManager.default.fileExists(atPath: directURL.path) {
            return try load(manifestURL: directURL)
        }
        if FileManager.default.fileExists(atPath: nestedURL.path) {
            return try load(manifestURL: nestedURL)
        }
        throw VoiceEvalCorpusError.bundledManifestNotFound
    }

    public static func load(manifestURL: URL) throws -> VoiceEvalCorpus {
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(VoiceEvalManifest.self, from: data)
        return VoiceEvalCorpus(
            manifest: manifest,
            baseDirectory: manifestURL.deletingLastPathComponent()
        )
    }

    public func validate(
        minimumClips: Int = VoiceEvalCorpus.minimumClipCount,
        verifyDigests: Bool = true
    ) throws {
        guard manifest.clips.count >= minimumClips else {
            throw VoiceEvalCorpusError.insufficientClips(
                actual: manifest.clips.count,
                minimum: minimumClips
            )
        }

        var seenIDs = Set<String>()
        var seenCategories = Set<VoiceEvalCategory>()

        for clip in manifest.clips {
            if !seenIDs.insert(clip.id).inserted {
                throw VoiceEvalCorpusError.duplicateClipID(clip.id)
            }
            seenCategories.insert(clip.category)

            guard clip.transcriptVerifiedBy.lowercased() == "human" else {
                throw VoiceEvalCorpusError.unverifiedTranscript(
                    clipID: clip.id,
                    verifiedBy: clip.transcriptVerifiedBy
                )
            }
            guard clip.consentRecorded else {
                throw VoiceEvalCorpusError.missingConsent(clipID: clip.id)
            }
            guard Self.permittedLicenses.contains(clip.license) else {
                throw VoiceEvalCorpusError.nonPermissiveLicense(
                    clipID: clip.id,
                    license: clip.license
                )
            }

            let trimmedReference = clip.referenceTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if clip.isSilentOrTooShort, !trimmedReference.isEmpty {
                throw VoiceEvalCorpusError.inconsistentSilenceTranscript(clipID: clip.id)
            }
            if !clip.isSilentOrTooShort, trimmedReference.isEmpty {
                throw VoiceEvalCorpusError.inconsistentSilenceTranscript(clipID: clip.id)
            }

            let audioURL = baseDirectory.appendingPathComponent(clip.audioFile)
            guard FileManager.default.fileExists(atPath: audioURL.path) else {
                throw VoiceEvalCorpusError.missingAudioFixture(
                    clipID: clip.id,
                    path: audioURL.path
                )
            }

            let audioData = try Data(contentsOf: audioURL)
            let wav = try Self.parseWAVHeader(data: audioData, clipID: clip.id)
            guard wav.sampleRate == 16_000, wav.channelCount == 1, wav.bitsPerSample == 16 else {
                throw VoiceEvalCorpusError.invalidWAVFormat(
                    clipID: clip.id,
                    detail: "expected 16000 Hz mono 16-bit PCM, got \(wav.sampleRate) Hz \(wav.channelCount)ch \(wav.bitsPerSample)-bit"
                )
            }

            if verifyDigests {
                let actualDigest = Self.sha256Hex(data: audioData)
                if actualDigest != clip.sha256.lowercased() {
                    throw VoiceEvalCorpusError.audioDigestMismatch(
                        clipID: clip.id,
                        expected: clip.sha256,
                        actual: actualDigest
                    )
                }
            }
        }

        let missingCategories = Self.requiredCategories.subtracting(seenCategories)
        if !missingCategories.isEmpty {
            throw VoiceEvalCorpusError.missingRequiredCategories(Array(missingCategories))
        }
    }

    public static func sha256Hex(data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func parseWAVHeader(data: Data, clipID: String) throws -> WAVHeaderInfo {
        guard data.count >= 44 else {
            throw VoiceEvalCorpusError.invalidWAVFormat(
                clipID: clipID,
                detail: "file too small (\(data.count) bytes)"
            )
        }
        let riff = String(bytes: data.subdata(in: 0..<4), encoding: .utf8)
        let wave = String(bytes: data.subdata(in: 8..<12), encoding: .utf8)
        guard riff == "RIFF", wave == "WAVE" else {
            throw VoiceEvalCorpusError.invalidWAVFormat(
                clipID: clipID,
                detail: "missing RIFF/WAVE header"
            )
        }

        var offset = 12
        var sampleRate: Int?
        var channelCount: Int?
        var bitsPerSample: Int?
        var dataByteCount: Int?

        while offset + 8 <= data.count {
            let chunkID = String(bytes: data.subdata(in: offset..<(offset + 4)), encoding: .utf8) ?? ""
            let chunkSize = Int(readUInt32LE(data, at: offset + 4))
            let payloadStart = offset + 8
            guard payloadStart + chunkSize <= data.count else {
                throw VoiceEvalCorpusError.invalidWAVFormat(
                    clipID: clipID,
                    detail: "truncated chunk '\(chunkID)'"
                )
            }
            if chunkID == "fmt ", chunkSize >= 16 {
                let audioFormat = readUInt16LE(data, at: payloadStart)
                guard audioFormat == 1 else {
                    throw VoiceEvalCorpusError.invalidWAVFormat(
                        clipID: clipID,
                        detail: "unsupported WAV audio format \(audioFormat) (expected PCM 1)"
                    )
                }
                channelCount = Int(readUInt16LE(data, at: payloadStart + 2))
                sampleRate = Int(readUInt32LE(data, at: payloadStart + 4))
                bitsPerSample = Int(readUInt16LE(data, at: payloadStart + 14))
            } else if chunkID == "data" {
                dataByteCount = chunkSize
            }
            offset = payloadStart + chunkSize + (chunkSize % 2)
        }

        guard let sr = sampleRate, let ch = channelCount, let bps = bitsPerSample, let bytes = dataByteCount else {
            throw VoiceEvalCorpusError.invalidWAVFormat(
                clipID: clipID,
                detail: "missing fmt or data chunk"
            )
        }

        return WAVHeaderInfo(
            sampleRate: sr,
            channelCount: ch,
            bitsPerSample: bps,
            dataByteCount: bytes
        )
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
