import Foundation

/// Metadata describing a bundled, opt-in curated starter pack backed by a `SnippetDocument` JSON resource.
public struct StarterPackDescriptor: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    /// Resource filename (without `.json` extension) under `StarterPacks/Packs/`.
    public let resourceName: String
    public let titleKey: String
    public let descriptionKey: String
    public let symbol: String
    public let fallbackTitle: String
    public let fallbackDescription: String

    public init(
        id: String,
        resourceName: String,
        titleKey: String,
        descriptionKey: String,
        symbol: String,
        fallbackTitle: String,
        fallbackDescription: String
    ) {
        self.id = id
        self.resourceName = resourceName
        self.titleKey = titleKey
        self.descriptionKey = descriptionKey
        self.symbol = symbol
        self.fallbackTitle = fallbackTitle
        self.fallbackDescription = fallbackDescription
    }
}

/// Curated opt-in starter packs (Common English Typos, Symbols, Emoji) shipped as bundled
/// `SnippetDocument` JSON resources and loaded through `DevTypeJSONImporter`.
public enum StarterPackCatalog {
    public enum LoadError: LocalizedError, Equatable {
        case missingResource(String)

        public var errorDescription: String? {
            switch self {
            case .missingResource(let name):
                return "Bundled starter pack resource '\(name).json' could not be found."
            }
        }
    }

    public static let englishTypos = StarterPackDescriptor(
        id: "starter.english-typos",
        resourceName: "common-english-typos",
        titleKey: "manager.starterPack.typos.title",
        descriptionKey: "manager.starterPack.typos.description",
        symbol: "textformat.abc.dottedunderline",
        fallbackTitle: "Common English Typos",
        fallbackDescription: "Automatically fixes frequent English spelling mistakes in prose apps."
    )

    public static let symbols = StarterPackDescriptor(
        id: "starter.symbols",
        resourceName: "symbols",
        titleKey: "manager.starterPack.symbols.title",
        descriptionKey: "manager.starterPack.symbols.description",
        symbol: "command",
        fallbackTitle: "Symbols",
        fallbackDescription: "Quick shortcuts for arrows, typography, math, and macOS keycap symbols."
    )

    public static let emoji = StarterPackDescriptor(
        id: "starter.emoji",
        resourceName: "emoji",
        titleKey: "manager.starterPack.emoji.title",
        descriptionKey: "manager.starterPack.emoji.description",
        symbol: "face.smiling",
        fallbackTitle: "Emoji",
        fallbackDescription: "Handy colon-delimited shortcuts for everyday reaction and status emoji."
    )

    public static let all: [StarterPackDescriptor] = [
        englishTypos,
        symbols,
        emoji
    ]

    public static func descriptor(id: String) -> StarterPackDescriptor? {
        all.first { $0.id == id }
    }

    public static func resourceURL(
        for descriptor: StarterPackDescriptor,
        bundle: Bundle = .module
    ) -> URL? {
        bundle.url(
            forResource: descriptor.resourceName,
            withExtension: "json",
            subdirectory: "Packs"
        ) ?? bundle.url(
            forResource: descriptor.resourceName,
            withExtension: "json"
        )
    }

    /// Loads the starter pack's `SnippetGroup` array through `DevTypeJSONImporter`, ensuring
    /// every returned group is stamped with `descriptor.id`.
    public static func loadGroups(
        for descriptor: StarterPackDescriptor,
        bundle: Bundle = .module
    ) throws -> [SnippetGroup] {
        guard let url = resourceURL(for: descriptor, bundle: bundle) else {
            throw LoadError.missingResource(descriptor.resourceName)
        }
        let imported = try DevTypeJSONImporter.importFile(url)
        return imported.groups.map { group in
            var copy = group
            if copy.starterPackID == nil || copy.starterPackID?.isEmpty == true {
                copy.starterPackID = descriptor.id
            }
            return copy
        }
    }

    public static func snippetCount(
        for descriptor: StarterPackDescriptor,
        bundle: Bundle = .module
    ) -> Int {
        guard let groups = try? loadGroups(for: descriptor, bundle: bundle) else {
            return 0
        }
        return groups.reduce(0) { $0 + $1.snippets.count }
    }

    public static func previewSnippets(
        for descriptor: StarterPackDescriptor,
        limit: Int = 5,
        bundle: Bundle = .module
    ) -> [SnippetModel] {
        guard limit > 0, let groups = try? loadGroups(for: descriptor, bundle: bundle) else {
            return []
        }
        return Array(groups.flatMap(\.snippets).prefix(limit))
    }
}
