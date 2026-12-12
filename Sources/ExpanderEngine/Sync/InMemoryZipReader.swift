import Compression
import Foundation

/// Pure-Swift, in-memory ZIP archive reader built on Apple's `Compression` framework.
/// Never spawns external processes, never touches the filesystem, validates every entry
/// against path traversal and symlinks, and enforces `SnippetImporter.ResourceBudget`
/// on both entry count and streaming decompressed bytes.
internal enum InMemoryZipReader {

    struct Entry: Equatable {
        let name: String
        let data: Data
    }

    private struct CentralDirectoryEntry {
        let name: String
        let compressionMethod: UInt16
        let crc32: UInt32
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
        let isDirectory: Bool
    }

    private static let eocdSignature: UInt32 = 0x0605_4b50
    private static let centralDirectorySignature: UInt32 = 0x0201_4b50
    private static let localFileHeaderSignature: UInt32 = 0x0403_4b50
    private static let eocdMinSize = 22
    private static let maxCommentSize = 65_535
    private static let centralHeaderFixedSize = 46
    private static let localHeaderFixedSize = 30
    private static let streamChunkSize = 65_536

    static func readEntries(
        from data: Data,
        sourcePath: String,
        budget: SnippetImporter.ResourceBudget
    ) throws -> [Entry] {
        guard data.count >= eocdMinSize else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }

        guard let eocdOffset = findEOCD(in: data) else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }

        let diskNumber = readUInt16(data, at: eocdOffset + 4)
        let cdStartDisk = readUInt16(data, at: eocdOffset + 6)
        let entriesOnDisk = Int(readUInt16(data, at: eocdOffset + 8))
        let totalEntries = Int(readUInt16(data, at: eocdOffset + 10))
        let cdSize = Int(readUInt32(data, at: eocdOffset + 12))
        let cdOffset = Int(readUInt32(data, at: eocdOffset + 16))

        guard diskNumber == 0,
              cdStartDisk == 0,
              entriesOnDisk == totalEntries,
              cdOffset >= 0,
              cdSize >= 0,
              cdOffset <= eocdOffset,
              cdSize <= eocdOffset - cdOffset else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }

        let cdEnd = cdOffset + cdSize
        var cursor = cdOffset
        var directoryEntries: [CentralDirectoryEntry] = []
        directoryEntries.reserveCapacity(min(totalEntries, budget.limits.maxFileCount))

        for _ in 0..<totalEntries {
            guard cursor <= cdEnd - centralHeaderFixedSize,
                  readUInt32(data, at: cursor) == centralDirectorySignature else {
                throw SnippetImporter.ImportError.malformedSource(sourcePath)
            }

            let compressionMethod = readUInt16(data, at: cursor + 10)
            let crc32 = readUInt32(data, at: cursor + 16)
            let compressedSize = Int(readUInt32(data, at: cursor + 20))
            let uncompressedSize = Int(readUInt32(data, at: cursor + 24))
            let nameLength = Int(readUInt16(data, at: cursor + 28))
            let extraLength = Int(readUInt16(data, at: cursor + 30))
            let commentLength = Int(readUInt16(data, at: cursor + 32))
            let externalAttributes = readUInt32(data, at: cursor + 38)
            let localHeaderOffset = Int(readUInt32(data, at: cursor + 42))

            let variableLength = nameLength + extraLength + commentLength
            guard cursor <= cdEnd - centralHeaderFixedSize - variableLength else {
                throw SnippetImporter.ImportError.malformedSource(sourcePath)
            }

            let nameStart = cursor + centralHeaderFixedSize
            let nameEnd = nameStart + nameLength
            guard let name = String(data: data[nameStart..<nameEnd], encoding: .utf8) else {
                throw SnippetImporter.ImportError.malformedSource(sourcePath)
            }

            // Reject path traversal and symlinks on every entry, even directories or ignored files.
            guard isSafeArchivePath(name), !isSymlink(externalAttributes: externalAttributes) else {
                throw SnippetImporter.ImportError.unsafeArchiveEntry
            }

            try budget.registerVirtualEntry("zip:\(sourcePath)#\(name)")

            let isDirectory = name.hasSuffix("/")
            if !isDirectory {
                if uncompressedSize > SnippetImporter.SnippetImportLimits.maxSourceFileBytes {
                    throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
                }
                directoryEntries.append(CentralDirectoryEntry(
                    name: name,
                    compressionMethod: compressionMethod,
                    crc32: crc32,
                    compressedSize: compressedSize,
                    uncompressedSize: uncompressedSize,
                    localHeaderOffset: localHeaderOffset,
                    isDirectory: false
                ))
            }

            cursor = nameEnd + extraLength + commentLength
        }

        // Extract payloads in deterministic name order.
        directoryEntries.sort { $0.name < $1.name }

        var entries: [Entry] = []
        entries.reserveCapacity(directoryEntries.count)

        for meta in directoryEntries {
            let payload = try extractEntry(meta, from: data, sourcePath: sourcePath, budget: budget)
            entries.append(Entry(name: meta.name, data: payload))
        }

        return entries
    }

    // MARK: - Path and symlink validation

    internal static func isSafeArchivePath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        if path.contains("\0") || path.contains("\\") { return false }
        if path.hasPrefix("/") { return false }
        // Reject Windows drive-letter style paths (e.g. "C:/...").
        if path.count >= 2 && path[path.index(after: path.startIndex)] == ":" {
            return false
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        for (idx, component) in components.enumerated() {
            if component == ".." { return false }
            // Allow a single trailing empty component only for directory markers ("dir/").
            if component.isEmpty && idx != components.count - 1 {
                return false
            }
        }
        return true
    }

    private static func isSymlink(externalAttributes: UInt32) -> Bool {
        let unixMode = (externalAttributes >> 16) & 0o170000
        return unixMode == 0o120000
    }

    // MARK: - Extraction & decompression

    private static func extractEntry(
        _ meta: CentralDirectoryEntry,
        from archive: Data,
        sourcePath: String,
        budget: SnippetImporter.ResourceBudget
    ) throws -> Data {
        let lfh = meta.localHeaderOffset
        guard lfh >= 0,
              lfh <= archive.count - localHeaderFixedSize,
              readUInt32(archive, at: lfh) == localFileHeaderSignature else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }

        let lfhNameLength = Int(readUInt16(archive, at: lfh + 26))
        let lfhExtraLength = Int(readUInt16(archive, at: lfh + 28))
        let headerTotal = localHeaderFixedSize + lfhNameLength + lfhExtraLength
        guard lfh <= archive.count - headerTotal else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }

        let dataStart = lfh + headerTotal
        guard meta.compressedSize >= 0,
              dataStart <= archive.count - meta.compressedSize else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }
        let compressedSlice = Data(archive[dataStart..<(dataStart + meta.compressedSize)])

        let decompressed: Data
        switch meta.compressionMethod {
        case 0:
            guard meta.compressedSize == meta.uncompressedSize else {
                throw SnippetImporter.ImportError.malformedSource(sourcePath)
            }
            guard compressedSlice.count <= SnippetImporter.SnippetImportLimits.maxSourceFileBytes else {
                throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
            }
            try budget.consumeAdditionalBytes(compressedSlice.count)
            decompressed = compressedSlice

        case 8:
            decompressed = try inflateRawDeflate(
                compressedSlice,
                maxEntryBytes: SnippetImporter.SnippetImportLimits.maxSourceFileBytes,
                sourcePath: sourcePath,
                budget: budget
            )

        default:
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }

        guard crc32(of: decompressed) == meta.crc32 else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }

        return decompressed
    }

    private static func inflateRawDeflate(
        _ compressed: Data,
        maxEntryBytes: Int,
        sourcePath: String,
        budget: SnippetImporter.ResourceBudget
    ) throws -> Data {
        guard !compressed.isEmpty else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }

        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }

        let initStatus = compression_stream_init(
            streamPtr,
            COMPRESSION_STREAM_DECODE,
            COMPRESSION_ZLIB
        )
        guard initStatus == COMPRESSION_STATUS_OK else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }
        defer { compression_stream_destroy(streamPtr) }

        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: streamChunkSize)
        defer { dstBuffer.deallocate() }

        var output = Data()

        try compressed.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                throw SnippetImporter.ImportError.malformedSource(sourcePath)
            }
            streamPtr.pointee.src_ptr = baseAddress
            streamPtr.pointee.src_size = compressed.count

            let finalizeFlag = Int32(COMPRESSION_STREAM_FINALIZE.rawValue)

            while true {
                streamPtr.pointee.dst_ptr = dstBuffer
                streamPtr.pointee.dst_size = streamChunkSize

                let status = compression_stream_process(streamPtr, finalizeFlag)
                let produced = streamChunkSize - streamPtr.pointee.dst_size

                if produced > 0 {
                    guard output.count <= maxEntryBytes - produced else {
                        throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
                    }
                    try budget.consumeAdditionalBytes(produced)
                    output.append(dstBuffer, count: produced)
                }

                switch status {
                case COMPRESSION_STATUS_OK:
                    if produced == 0 && streamPtr.pointee.src_size == 0 {
                        throw SnippetImporter.ImportError.malformedSource(sourcePath)
                    }
                case COMPRESSION_STATUS_END:
                    return
                default:
                    throw SnippetImporter.ImportError.malformedSource(sourcePath)
                }
            }
        }

        return output
    }

    // MARK: - Little-endian readers & EOCD

    private static func findEOCD(in data: Data) -> Int? {
        let minOffset = max(0, data.count - eocdMinSize - maxCommentSize)
        var offset = data.count - eocdMinSize
        while offset >= minOffset {
            if readUInt32(data, at: offset) == eocdSignature {
                let commentLength = Int(readUInt16(data, at: offset + 20))
                if offset + eocdMinSize + commentLength == data.count {
                    return offset
                }
            }
            offset -= 1
        }
        return nil
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        let b0 = UInt16(data[base])
        let b1 = UInt16(data[base + 1])
        return b0 | (b1 << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        let b0 = UInt32(data[base])
        let b1 = UInt32(data[base + 1])
        let b2 = UInt32(data[base + 2])
        let b3 = UInt32(data[base + 3])
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }

    // MARK: - IEEE CRC-32

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    internal static func crc32(of data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            let index = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = crc32Table[index] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}
