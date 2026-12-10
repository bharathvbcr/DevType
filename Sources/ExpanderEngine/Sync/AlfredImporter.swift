import Compression
import Foundation

/// Imports Alfred `.alfredsnippets` ZIP archives using built-in macOS `Compression` APIs
/// with zero external SwiftPM dependencies.
///
/// Security boundaries:
/// - Reads archive via `SnippetImportLimits.boundedSourceData(at:)` and `ResourceBudget`.
/// - Rejects zip-slip path traversal (`..`, absolute paths, backslashes, NUL bytes).
/// - Rejects zip-bombs using streaming decompression capped by both
///   `SnippetImportLimits.maxSourceFileBytes` and `ResourceBudget.limits.maxAggregateBytes`.
/// - Enforces `ResourceBudget.registerFile`, `consumeBytes`, and `consumeSnippets`.
/// - Maps `{cursor}` -> `{{cursor}}` and `{clipboard}` -> `{{clipboard}}`.
public enum AlfredImporter {

    public struct ImportResult: Equatable {
        public let groups: [SnippetGroup]
        public let snippetCount: Int
        public let sourcePath: String
        public let skippedEmptyTrigger: Int
        public let skippedOversized: Int
        public let skippedInvalidEntries: Int
    }

    public enum ImportError: LocalizedError, Equatable {
        case pathNotFound(String)
        case invalidArchive(String)
        case unsafeArchivePath(String)

        public var errorDescription: String? {
            switch self {
            case .pathNotFound(let path):
                return "Alfred archive not found: \(path)"
            case .invalidArchive(let path):
                return "Could not read Alfred snippets archive at: \(path)"
            case .unsafeArchivePath(let path):
                return "Refused Alfred archive containing an unsafe entry path: \(path)"
            }
        }
    }

    private struct AlfredSnippetEnvelope: Decodable {
        let alfredsnippet: AlfredSnippetPayload
    }

    private struct AlfredSnippetPayload: Decodable {
        let snippet: String
        let uid: String?
        let name: String?
        let keyword: String?
        let dontautoexpand: Bool?
    }

    private struct ZipEntry {
        let fileName: String
        let compressionMethod: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    /// Converts Alfred placeholders to DevType Mustache macro syntax.
    public static func convertMacros(in text: String) -> String {
        text
            .replacingOccurrences(of: "{cursor}", with: "{{cursor}}")
            .replacingOccurrences(of: "{clipboard}", with: "{{clipboard}}")
    }

    public static func importArchive(
        _ url: URL,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> ImportResult {
        try importArchive(url, budget: SnippetImporter.ResourceBudget(limits: limits))
    }

    internal static func importArchive(
        _ url: URL,
        budget: SnippetImporter.ResourceBudget
    ) throws -> ImportResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ImportError.pathNotFound(url.path)
        }
        try budget.registerFile(url)

        guard let archiveData = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
            return ImportResult(
                groups: [],
                snippetCount: 0,
                sourcePath: url.path,
                skippedEmptyTrigger: 0,
                skippedOversized: 1,
                skippedInvalidEntries: 0
            )
        }
        try budget.consumeBytes(archiveData.count, from: url)

        let entries = try parseCentralDirectory(from: archiveData, archivePath: url.path)

        var keywordPrefix = ""
        var keywordSuffix = ""
        var extractedJSONEntries: [(entryName: String, data: Data)] = []
        var skippedInvalidEntries = 0
        var skippedOversized = 0

        let archiveVirtualRoot = url.standardizedFileURL

        for entry in entries {
            // Zip-slip check before registering or extracting.
            guard isSafeArchiveEntryPath(entry.fileName) else {
                throw ImportError.unsafeArchivePath(url.path)
            }

            // Skip directory entries.
            if entry.fileName.hasSuffix("/") {
                continue
            }

            let entryURL = archiveVirtualRoot.appendingPathComponent(entry.fileName)
            try budget.registerFile(entryURL)

            // Skip macOS AppleDouble / resource fork metadata entries.
            if isMacOSMetadataPath(entry.fileName) {
                continue
            }

            let lowerName = entry.fileName.lowercased()
            let isInfoPlist = lowerName == "info.plist" || lowerName.hasSuffix("/info.plist")
            let isJSON = lowerName.hasSuffix(".json")
            guard isInfoPlist || isJSON else {
                continue
            }

            // Check declared uncompressed size before allocating.
            let remainingBytes = max(0, budget.limits.maxAggregateBytes - budget.aggregateBytes)
            let perEntryCap = min(SnippetImporter.SnippetImportLimits.maxSourceFileBytes, remainingBytes)
            if entry.uncompressedSize > SnippetImporter.SnippetImportLimits.maxSourceFileBytes {
                skippedOversized += 1
                continue
            }
            if entry.uncompressedSize > remainingBytes {
                throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
            }

            let extracted: Data
            do {
                extracted = try extractEntry(
                    entry,
                    from: archiveData,
                    maxOutputBytes: perEntryCap,
                    archivePath: url.path
                )
            } catch let limitError as SnippetImporter.ImportError {
                throw limitError
            } catch {
                skippedInvalidEntries += 1
                continue
            }

            try budget.consumeBytes(extracted.count, from: entryURL)

            if isInfoPlist {
                if let plist = try? PropertyListSerialization.propertyList(
                    from: extracted,
                    options: [],
                    format: nil
                ) as? [String: Any] {
                    if let prefix = plist["snippetkeywordprefix"] as? String {
                        keywordPrefix = prefix
                    }
                    if let suffix = plist["snippetkeywordsuffix"] as? String {
                        keywordSuffix = suffix
                    }
                }
            } else if isJSON {
                extractedJSONEntries.append((entryName: entry.fileName, data: extracted))
            }
        }

        let defaultGroupName: String = {
            let base = url.deletingPathExtension().lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return base.isEmpty ? "Alfred" : base
        }()

        var snippets: [SnippetModel] = []
        var skippedEmptyTrigger = 0

        for item in extractedJSONEntries {
            guard let envelope = try? JSONDecoder().decode(AlfredSnippetEnvelope.self, from: item.data) else {
                skippedInvalidEntries += 1
                continue
            }
            let payload = envelope.alfredsnippet
            let rawKeyword = (payload.keyword ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawKeyword.isEmpty else {
                skippedEmptyTrigger += 1
                continue
            }

            let trigger = keywordPrefix + rawKeyword + keywordSuffix
            let replacement = convertMacros(in: payload.snippet)

            if SnippetImporter.SnippetImportLimits.isOversized(
                trigger: trigger,
                replacement: replacement
            ) {
                skippedOversized += 1
                continue
            }

            try budget.consumeSnippets(1)

            let title = (payload.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let enabled = !(payload.dontautoexpand ?? false)
            snippets.append(
                SnippetModel(
                    title: title.isEmpty ? trigger : title,
                    triggerKeyword: trigger,
                    replacementText: replacement,
                    isCaseSensitive: false,
                    requireWordBoundary: true,
                    isPlainText: true,
                    enabled: enabled
                )
            )
        }

        let groups: [SnippetGroup] = snippets.isEmpty
            ? []
            : [SnippetGroup(name: defaultGroupName, snippets: snippets)]

        return ImportResult(
            groups: groups,
            snippetCount: snippets.count,
            sourcePath: url.path,
            skippedEmptyTrigger: skippedEmptyTrigger,
            skippedOversized: skippedOversized,
            skippedInvalidEntries: skippedInvalidEntries
        )
    }

    // MARK: - Path Safety

    internal static func isSafeArchiveEntryPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        if path.contains("\0") || path.contains("\\") { return false }
        if path.hasPrefix("/") || path.hasPrefix("~") { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        for component in components {
            if component == ".." { return false }
        }
        return true
    }

    private static func isMacOSMetadataPath(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        if components.first == "__MACOSX" { return true }
        if let last = components.last, last.hasPrefix("._") { return true }
        return false
    }

    // MARK: - Minimal Bounded ZIP Reader

    private static let eocdSignature: UInt32 = 0x06054b50
    private static let centralDirSignature: UInt32 = 0x02014b50
    private static let localHeaderSignature: UInt32 = 0x04034b50

    private static func parseCentralDirectory(
        from data: Data,
        archivePath: String
    ) throws -> [ZipEntry] {
        guard data.count >= 22 else {
            throw ImportError.invalidArchive(archivePath)
        }

        // Locate End of Central Directory (EOCD) scanning backwards up to 65,557 bytes.
        let maxSearchBack = min(data.count, 65_557)
        let searchStart = data.count - maxSearchBack
        var eocdOffset: Int?

        var cursor = data.count - 22
        while cursor >= searchStart {
            if readUInt32LE(data, at: cursor) == eocdSignature {
                let commentLength = Int(readUInt16LE(data, at: cursor + 20))
                if cursor + 22 + commentLength == data.count {
                    eocdOffset = cursor
                    break
                }
            }
            if cursor == 0 { break }
            cursor -= 1
        }

        guard let eocd = eocdOffset else {
            throw ImportError.invalidArchive(archivePath)
        }

        let entryCount = Int(readUInt16LE(data, at: eocd + 10))
        let centralDirSize = Int(readUInt32LE(data, at: eocd + 12))
        let centralDirOffset = Int(readUInt32LE(data, at: eocd + 16))

        guard centralDirOffset >= 0,
              centralDirSize >= 0,
              centralDirOffset + centralDirSize <= eocd else {
            throw ImportError.invalidArchive(archivePath)
        }

        var entries: [ZipEntry] = []
        entries.reserveCapacity(min(entryCount, 256))
        var offset = centralDirOffset
        let centralDirEnd = centralDirOffset + centralDirSize

        for _ in 0..<entryCount {
            guard offset + 46 <= centralDirEnd,
                  readUInt32LE(data, at: offset) == centralDirSignature else {
                throw ImportError.invalidArchive(archivePath)
            }

            let compressionMethod = readUInt16LE(data, at: offset + 10)
            let compressedSize = Int(readUInt32LE(data, at: offset + 20))
            let uncompressedSize = Int(readUInt32LE(data, at: offset + 24))
            let fileNameLength = Int(readUInt16LE(data, at: offset + 28))
            let extraLength = Int(readUInt16LE(data, at: offset + 30))
            let commentLength = Int(readUInt16LE(data, at: offset + 32))
            let localHeaderOffset = Int(readUInt32LE(data, at: offset + 42))

            let nameStart = offset + 46
            let nextOffset = nameStart + fileNameLength + extraLength + commentLength
            guard nextOffset <= centralDirEnd else {
                throw ImportError.invalidArchive(archivePath)
            }

            let nameData = data.subdata(in: nameStart..<(nameStart + fileNameLength))
            guard let fileName = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1) else {
                throw ImportError.invalidArchive(archivePath)
            }

            entries.append(
                ZipEntry(
                    fileName: fileName,
                    compressionMethod: compressionMethod,
                    compressedSize: compressedSize,
                    uncompressedSize: uncompressedSize,
                    localHeaderOffset: localHeaderOffset
                )
            )
            offset = nextOffset
        }

        return entries
    }

    private static func extractEntry(
        _ entry: ZipEntry,
        from data: Data,
        maxOutputBytes: Int,
        archivePath: String
    ) throws -> Data {
        let lfh = entry.localHeaderOffset
        guard lfh >= 0,
              lfh + 30 <= data.count,
              readUInt32LE(data, at: lfh) == localHeaderSignature else {
            throw ImportError.invalidArchive(archivePath)
        }

        let localNameLen = Int(readUInt16LE(data, at: lfh + 26))
        let localExtraLen = Int(readUInt16LE(data, at: lfh + 28))
        let payloadStart = lfh + 30 + localNameLen + localExtraLen
        let payloadEnd = payloadStart + entry.compressedSize

        guard payloadStart >= lfh + 30,
              payloadEnd <= data.count else {
            throw ImportError.invalidArchive(archivePath)
        }

        let compressedPayload = data.subdata(in: payloadStart..<payloadEnd)

        switch entry.compressionMethod {
        case 0: // STORE (uncompressed)
            guard compressedPayload.count <= maxOutputBytes else {
                throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
            }
            return compressedPayload

        case 8: // DEFLATE (raw RFC 1951 -> COMPRESSION_ZLIB in Apple Compression)
            return try inflateRawDeflate(
                compressedPayload,
                maxOutputBytes: maxOutputBytes,
                archivePath: archivePath
            )

        default:
            throw ImportError.invalidArchive(archivePath)
        }
    }

    private static func inflateRawDeflate(
        _ compressed: Data,
        maxOutputBytes: Int,
        archivePath: String
    ) throws -> Data {
        if compressed.isEmpty {
            return Data()
        }

        let dummyPointer = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummyPointer.deallocate() }

        var stream = compression_stream(
            dst_ptr: dummyPointer,
            dst_size: 0,
            src_ptr: UnsafePointer(dummyPointer),
            src_size: 0,
            state: nil
        )
        let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        guard initStatus == COMPRESSION_STATUS_OK else {
            throw ImportError.invalidArchive(archivePath)
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 64 * 1024
        var chunkBuffer = [UInt8](repeating: 0, count: chunkSize)
        var output = Data()

        try compressed.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                return
            }
            stream.src_ptr = baseAddress
            stream.src_size = compressed.count

            while true {
                let status: compression_status = chunkBuffer.withUnsafeMutableBufferPointer { dstBuf in
                    stream.dst_ptr = dstBuf.baseAddress!
                    stream.dst_size = chunkSize
                    return compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                }

                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    // Zip-bomb guard: stop immediately if decompressed output exceeds cap.
                    if output.count + produced > maxOutputBytes {
                        throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
                    }
                    output.append(chunkBuffer, count: produced)
                }

                switch status {
                case COMPRESSION_STATUS_OK:
                    if produced == 0 && stream.src_size == 0 {
                        throw ImportError.invalidArchive(archivePath)
                    }
                case COMPRESSION_STATUS_END:
                    return
                default:
                    throw ImportError.invalidArchive(archivePath)
                }
            }
        }

        return output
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
