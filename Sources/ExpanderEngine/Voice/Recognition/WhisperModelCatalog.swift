import Foundation

/// Describes a curated, SHA-256-verified GGML model for `whisper.cpp`.
public struct WhisperModelDescriptor: Equatable, Sendable, Identifiable {
    public let id: String
    public let isEnglishOnly: Bool
    public let byteCount: Int
    public let sha256: String
    public let approximateSizeLabel: String
    public let localizationKey: String

    public init(
        id: String,
        isEnglishOnly: Bool,
        byteCount: Int,
        sha256: String,
        approximateSizeLabel: String,
        localizationKey: String
    ) {
        self.id = id
        self.isEnglishOnly = isEnglishOnly
        self.byteCount = byteCount
        self.sha256 = sha256
        self.approximateSizeLabel = approximateSizeLabel
        self.localizationKey = localizationKey
    }

    public var isMultilingual: Bool { !isEnglishOnly }

    public var filename: String {
        WhisperServerSetup.modelFilename(id)
    }

    public var sourceURL: URL {
        WhisperServerSetup.modelDownloadURL(id)
    }
}

/// Curated catalog of SHA-256-verified `whisper.cpp` GGML models pinned to
/// `WhisperServerSetup.verifiedModelRevision`.
public enum WhisperModelCatalog {

    /// Ordered from fastest/smallest to highest accuracy.
    public static let models: [WhisperModelDescriptor] = [
        WhisperModelDescriptor(
            id: "tiny.en",
            isEnglishOnly: true,
            byteCount: 77_704_715,
            sha256: "921e4cf8686fdd993dcd081a5da5b6c365bfde1162e72b08d75ac75289920b1f",
            approximateSizeLabel: "78 MB",
            localizationKey: "prefs.voice.whisper.model.tiny_en"
        ),
        WhisperModelDescriptor(
            id: "tiny",
            isEnglishOnly: false,
            byteCount: 77_691_713,
            sha256: "be07e048e1e599ad46341c8d2a135645097a538221678b7acdd1b1919c6e1b21",
            approximateSizeLabel: "78 MB",
            localizationKey: "prefs.voice.whisper.model.tiny"
        ),
        WhisperModelDescriptor(
            id: "base.en",
            isEnglishOnly: true,
            byteCount: 147_964_211,
            sha256: "a03779c86df3323075f5e796cb2ce5029f00ec8869eee3fdfb897afe36c6d002",
            approximateSizeLabel: "148 MB",
            localizationKey: "prefs.voice.whisper.model.base_en"
        ),
        WhisperModelDescriptor(
            id: "base",
            isEnglishOnly: false,
            byteCount: 147_951_465,
            sha256: "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe",
            approximateSizeLabel: "148 MB",
            localizationKey: "prefs.voice.whisper.model.base"
        ),
        WhisperModelDescriptor(
            id: "small.en",
            isEnglishOnly: true,
            byteCount: 487_614_201,
            sha256: "c6138d6d58ecc8322097e0f987c32f1be8bb0a18532a3f88f734d1bbf9c41e5d",
            approximateSizeLabel: "488 MB",
            localizationKey: "prefs.voice.whisper.model.small_en"
        ),
        WhisperModelDescriptor(
            id: "small",
            isEnglishOnly: false,
            byteCount: 487_601_967,
            sha256: "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b",
            approximateSizeLabel: "488 MB",
            localizationKey: "prefs.voice.whisper.model.small"
        ),
        WhisperModelDescriptor(
            id: "medium.en",
            isEnglishOnly: true,
            byteCount: 1_533_774_781,
            sha256: "cc37e93478338ec7700281a7ac30a10128929eb8f427dda2e865faa8f6da4356",
            approximateSizeLabel: "1.5 GB",
            localizationKey: "prefs.voice.whisper.model.medium_en"
        ),
        WhisperModelDescriptor(
            id: "medium",
            isEnglishOnly: false,
            byteCount: 1_533_763_059,
            sha256: "6c14d5adee5f86394037b4e4e8b59f1673b6cee10e3cf0b11bbdbee79c156208",
            approximateSizeLabel: "1.5 GB",
            localizationKey: "prefs.voice.whisper.model.medium"
        ),
        WhisperModelDescriptor(
            id: "large-v3-turbo-q5_0",
            isEnglishOnly: false,
            byteCount: 574_041_195,
            sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
            approximateSizeLabel: "574 MB",
            localizationKey: "prefs.voice.whisper.model.large_v3_turbo_q5_0"
        ),
        WhisperModelDescriptor(
            id: "large-v3-turbo",
            isEnglishOnly: false,
            byteCount: 1_624_555_275,
            sha256: "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69",
            approximateSizeLabel: "1.6 GB",
            localizationKey: "prefs.voice.whisper.model.large_v3_turbo"
        )
    ]

    private static let modelsByID: [String: WhisperModelDescriptor] = Dictionary(
        uniqueKeysWithValues: models.map { ($0.id, $0) }
    )

    public static func descriptor(for id: String) -> WhisperModelDescriptor? {
        modelsByID[id]
    }

    public static func isEnglishOnly(_ id: String) -> Bool {
        descriptor(for: id)?.isEnglishOnly ?? id.hasSuffix(".en")
    }

    /// True when the selected model only understands English but the user chose auto-detection
    /// or a non-English dictation language.
    public static func requiresMultilingualWarning(
        model: String,
        language: DictationLanguage,
        systemLocale: Locale = .current
    ) -> Bool {
        guard isEnglishOnly(model) else { return false }
        switch language {
        case .auto:
            return true
        case .system:
            return DictationLanguage.isoLanguageCode(for: systemLocale) != "en"
        default:
            return !language.isEnglish
        }
    }
}
