import Foundation

/// Curated catalog of verified GGML models supported by the embedded `whisper.cpp` runtime
/// and the optional `whisper-server` fallback.
///
/// Every entry carries an audited byte length and SHA-256 digest pinned to an immutable
/// Hugging Face commit (`WhisperServerSetup.verifiedModelRevision`) so `WhisperModelDownloadPolicy`
/// can enforce the same supply-chain and integrity guarantees across the entire catalog.
public struct WhisperModelDescriptor: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let displayName: String
    public let byteCount: Int
    public let sha256: String
    public let isMultilingual: Bool
    /// Minimum estimated available RAM (in bytes) required before loading this model into memory.
    public let minimumAvailableRAMBytes: UInt64
    public let summaryLocalizationKey: String

    public init(
        id: String,
        displayName: String,
        byteCount: Int,
        sha256: String,
        isMultilingual: Bool,
        minimumAvailableRAMBytes: UInt64,
        summaryLocalizationKey: String
    ) {
        self.id = id
        self.displayName = displayName
        self.byteCount = byteCount
        self.sha256 = sha256
        self.isMultilingual = isMultilingual
        self.minimumAvailableRAMBytes = minimumAvailableRAMBytes
        self.summaryLocalizationKey = summaryLocalizationKey
    }

    public var filename: String {
        WhisperServerSetup.modelFilename(id)
    }

    public var sourceURL: URL {
        WhisperServerSetup.modelDownloadURL(id)
    }

    public var formattedSize: String {
        WhisperModelCatalog.formattedByteCount(Int64(byteCount))
    }

    var artifact: WhisperModelDownloadPolicy.Artifact {
        WhisperModelDownloadPolicy.Artifact(
            sourceURL: sourceURL,
            byteCount: byteCount,
            sha256: sha256
        )
    }
}

public enum WhisperModelCatalog {
    /// Curated English-only and multilingual GGML models verified at
    /// `ggerganov/whisper.cpp` commit `5359861c739e955e79d9a303bcbc70fb988958b1`.
    public static let models: [WhisperModelDescriptor] = [
        WhisperModelDescriptor(
            id: "tiny.en",
            displayName: "Tiny (English)",
            byteCount: 77_704_715,
            sha256: "921e4cf8686fdd993dcd081a5da5b6c365bfde1162e72b08d75ac75289920b1f",
            isMultilingual: false,
            minimumAvailableRAMBytes: 512 * 1_024 * 1_024,
            summaryLocalizationKey: "prefs.voice.whisper.model.tinyEn"
        ),
        WhisperModelDescriptor(
            id: "tiny",
            displayName: "Tiny (Multilingual)",
            byteCount: 77_691_713,
            sha256: "be07e048e1e599ad46341c8d2a135645097a538221678b7acdd1b1919c6e1b21",
            isMultilingual: true,
            minimumAvailableRAMBytes: 512 * 1_024 * 1_024,
            summaryLocalizationKey: "prefs.voice.whisper.model.tiny"
        ),
        WhisperModelDescriptor(
            id: "base.en",
            displayName: "Base (English)",
            byteCount: 147_964_211,
            sha256: "a03779c86df3323075f5e796cb2ce5029f00ec8869eee3fdfb897afe36c6d002",
            isMultilingual: false,
            minimumAvailableRAMBytes: 768 * 1_024 * 1_024,
            summaryLocalizationKey: "prefs.voice.whisper.model.baseEn"
        ),
        WhisperModelDescriptor(
            id: "base",
            displayName: "Base (Multilingual)",
            byteCount: 147_951_465,
            sha256: "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe",
            isMultilingual: true,
            minimumAvailableRAMBytes: 768 * 1_024 * 1_024,
            summaryLocalizationKey: "prefs.voice.whisper.model.base"
        ),
        WhisperModelDescriptor(
            id: "small.en",
            displayName: "Small (English)",
            byteCount: 487_614_201,
            sha256: "c6138d6d58ecc8322097e0f987c32f1be8bb0a18532a3f88f734d1bbf9c41e5d",
            isMultilingual: false,
            minimumAvailableRAMBytes: 1_536 * 1_024 * 1_024,
            summaryLocalizationKey: "prefs.voice.whisper.model.smallEn"
        ),
        WhisperModelDescriptor(
            id: "small",
            displayName: "Small (Multilingual)",
            byteCount: 487_601_967,
            sha256: "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b",
            isMultilingual: true,
            minimumAvailableRAMBytes: 1_536 * 1_024 * 1_024,
            summaryLocalizationKey: "prefs.voice.whisper.model.small"
        ),
        WhisperModelDescriptor(
            id: "medium",
            displayName: "Medium (Multilingual)",
            byteCount: 1_533_763_059,
            sha256: "6c14d5adee5f86394037b4e4e8b59f1673b6cee10e3cf0b11bbdbee79c156208",
            isMultilingual: true,
            minimumAvailableRAMBytes: 3_584 * 1_024 * 1_024,
            summaryLocalizationKey: "prefs.voice.whisper.model.medium"
        ),
        WhisperModelDescriptor(
            id: "large-v3-turbo-q5_0",
            displayName: "Large v3 Turbo Q5 (Multilingual)",
            byteCount: 574_041_195,
            sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
            isMultilingual: true,
            minimumAvailableRAMBytes: 2_048 * 1_024 * 1_024,
            summaryLocalizationKey: "prefs.voice.whisper.model.largeV3TurboQ5"
        )
    ]

    private static let modelsByID: [String: WhisperModelDescriptor] = Dictionary(
        uniqueKeysWithValues: models.map { ($0.id, $0) }
    )

    public static func descriptor(for id: String) -> WhisperModelDescriptor? {
        modelsByID[id]
    }

    public static var defaultDescriptor: WhisperModelDescriptor {
        modelsByID[WhisperServerSetup.defaultModel] ?? models[0]
    }

    /// The Base model that suits `language`: English-only for English, multilingual for anything
    /// else, "auto" included. The English-only models decode all speech as English.
    public static func recommendedModelID(
        for language: DictationLanguage,
        systemLocale: Locale = .current
    ) -> String {
        language.whisperLanguageCode(systemLocale: systemLocale) == "en" ? "base.en" : "base"
    }

    public static func fileURL(
        for modelID: String,
        in directory: URL = WhisperServerSetup.suggestedModelDirectoryURL
    ) -> URL {
        directory.appendingPathComponent(WhisperServerSetup.modelFilename(modelID))
    }

    /// Fast on-disk presence check for UI summaries. Full SHA-256 verification is still
    /// performed asynchronously by `WhisperServerSetup.inspectModel` and `WhisperRuntimeActor`
    /// before loading any model file.
    public static func installedModelIDs(
        in directory: URL = WhisperServerSetup.suggestedModelDirectoryURL
    ) -> Set<String> {
        var installed = Set<String>()
        let fileManager = FileManager.default
        for model in models {
            let url = fileURL(for: model.id, in: directory)
            if let attributes = try? fileManager.attributesOfItem(atPath: url.path),
               let fileSize = attributes[.size] as? NSNumber,
               fileSize.int64Value == Int64(model.byteCount) {
                installed.insert(model.id)
            }
        }
        return installed
    }

    /// Total bytes occupied on disk by catalog GGML files present in `directory`.
    public static func totalDiskUsageBytes(
        in directory: URL = WhisperServerSetup.suggestedModelDirectoryURL
    ) -> Int64 {
        let fileManager = FileManager.default
        var total: Int64 = 0
        for model in models {
            let url = fileURL(for: model.id, in: directory)
            if let attributes = try? fileManager.attributesOfItem(atPath: url.path),
               let fileSize = attributes[.size] as? NSNumber {
                total += max(0, fileSize.int64Value)
            }
        }
        return total
    }

    public static func formattedByteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: max(0, bytes))
    }
}
