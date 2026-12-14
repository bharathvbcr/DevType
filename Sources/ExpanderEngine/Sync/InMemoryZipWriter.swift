import Compression
import Foundation

/// Pure-Swift, in-memory ZIP archive writer built on Apple's `Compression` framework.
/// Mirrors `InMemoryZipReader`: never spawns external processes, never touches the filesystem,
/// validates every entry path before writing, and produces standard ZIP32 archives readable
/// by `InMemoryZipReader` and macOS Archive Utility.
internal enum InMemoryZipWriter {

    struct Entry: Equatable {
        let name: String
        let data: Data
        let compress: Bool

        init(name: String, data: Data, compress: Bool = true) {
            self.name = name
            self.data = data
            self.compress = compress
        }
    }

    private static let localFileHeaderSignature: UInt32 = 0x0403_4b50
    private static let centralDirectorySignature: UInt32 = 0x0201_4b50
    private static let eocdSignature: UInt32 = 0x0605_4b50
    private static let versionNeeded: UInt16 = 20
    private static let versionMadeBy: UInt16 = (3 << 8) | 20 // Unix + ZIP 2.0
    private static let regularFileExternalAttributes: UInt32 = 0o100644 << 16

    static func writeArchive(entries: [Entry]) throws -> Data {
        guard entries.count <= Int(UInt16.max) else {
            throw SnippetExporter.ExportError.encodingFailed
        }

        var archive = Data()
        var centralDirectory = Data()

        for entry in entries {
            guard InMemoryZipReader.isSafeArchivePath(entry.name), !entry.name.hasSuffix("/") else {
                throw SnippetExporter.ExportError.encodingFailed
            }
            let nameData = Data(entry.name.utf8)
            guard nameData.count <= Int(UInt16.max),
                  entry.data.count <= Int(UInt32.max) else {
                throw SnippetExporter.ExportError.encodingFailed
            }

            let crc = InMemoryZipReader.crc32(of: entry.data)
            let method: UInt16
            let payload: Data

            if entry.compress,
               !entry.data.isEmpty,
               let deflated = rawDeflateIfSmaller(entry.data) {
                method = 8
                payload = deflated
            } else {
                method = 0
                payload = entry.data
            }

            guard payload.count <= Int(UInt32.max),
                  archive.count <= Int(UInt32.max) else {
                throw SnippetExporter.ExportError.encodingFailed
            }

            let localHeaderOffset = UInt32(archive.count)
            let compressedSize = UInt32(payload.count)
            let uncompressedSize = UInt32(entry.data.count)
            let nameLength = UInt16(nameData.count)

            // Local File Header
            appendUInt32(localFileHeaderSignature, to: &archive)
            appendUInt16(versionNeeded, to: &archive)
            appendUInt16(0, to: &archive) // general purpose bit flags
            appendUInt16(method, to: &archive)
            appendUInt16(0, to: &archive) // mod time
            appendUInt16(0, to: &archive) // mod date
            appendUInt32(crc, to: &archive)
            appendUInt32(compressedSize, to: &archive)
            appendUInt32(uncompressedSize, to: &archive)
            appendUInt16(nameLength, to: &archive)
            appendUInt16(0, to: &archive) // extra field length
            archive.append(nameData)
            archive.append(payload)

            // Central Directory Header
            appendUInt32(centralDirectorySignature, to: &centralDirectory)
            appendUInt16(versionMadeBy, to: &centralDirectory)
            appendUInt16(versionNeeded, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory) // general purpose bit flags
            appendUInt16(method, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory) // mod time
            appendUInt16(0, to: &centralDirectory) // mod date
            appendUInt32(crc, to: &centralDirectory)
            appendUInt32(compressedSize, to: &centralDirectory)
            appendUInt32(uncompressedSize, to: &centralDirectory)
            appendUInt16(nameLength, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory) // extra field length
            appendUInt16(0, to: &centralDirectory) // file comment length
            appendUInt16(0, to: &centralDirectory) // disk number start
            appendUInt16(0, to: &centralDirectory) // internal file attributes
            appendUInt32(regularFileExternalAttributes, to: &centralDirectory)
            appendUInt32(localHeaderOffset, to: &centralDirectory)
            centralDirectory.append(nameData)
        }

        guard archive.count <= Int(UInt32.max),
              centralDirectory.count <= Int(UInt32.max) else {
            throw SnippetExporter.ExportError.encodingFailed
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        let entryCount = UInt16(entries.count)
        archive.append(centralDirectory)

        // End of Central Directory Record
        appendUInt32(eocdSignature, to: &archive)
        appendUInt16(0, to: &archive) // disk number
        appendUInt16(0, to: &archive) // cd start disk
        appendUInt16(entryCount, to: &archive)
        appendUInt16(entryCount, to: &archive)
        appendUInt32(cdSize, to: &archive)
        appendUInt32(cdOffset, to: &archive)
        appendUInt16(0, to: &archive) // comment length

        return archive
    }

    /// Raw RFC 1951 deflate via `COMPRESSION_ZLIB`. Returns `nil` if the compressed output
    /// is not strictly smaller than the input so callers fall back to stored (method 0).
    private static func rawDeflateIfSmaller(_ input: Data) -> Data? {
        guard input.count > 1 else { return nil }
        let capacity = input.count
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { dst.deallocate() }

        let written: Int = input.withUnsafeBytes { rawBuffer in
            guard let src = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(dst, capacity, src, input.count, nil, COMPRESSION_ZLIB)
        }
        guard written > 0, written < input.count else { return nil }
        return Data(bytes: dst, count: written)
    }

    private static func appendUInt16(_ value: UInt16, to target: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { target.append(contentsOf: $0) }
    }

    private static func appendUInt32(_ value: UInt32, to target: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { target.append(contentsOf: $0) }
    }
}
