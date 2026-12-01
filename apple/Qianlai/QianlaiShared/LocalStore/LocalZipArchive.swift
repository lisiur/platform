//
//  LocalZipArchive.swift
//  Qianlai
//

import Compression
import Foundation

/// Minimal zip reader/writer for the transfer archive (data.json +
/// photos/) — the same container the server's export streams (zip.ts).
/// No external dependency: compression rides Apple's Compression
/// framework (raw DEFLATE, zip method 8), photos ride STORE (method 0 —
/// image bytes are already compressed), CRC32 is a 256-entry table.
///
/// Reader coverage (what yauzl reads server-side, mirrored):
/// - central directory parse (the authoritative sizes — local headers
///   under streaming writers carry zeros + a data descriptor, bit 3);
/// - methods 8 (deflate) and 0 (store); others refused;
/// - entry-name normalization + `..` traversal drop (zip.ts
///   `normalizeEntryName`);
/// - per-entry and total uncompressed size caps (zip.ts
///   `MAX_ARCHIVE_PHOTO_BYTES` / `MAX_ARCHIVE_TOTAL_BYTES`);
/// - encrypted entries (general-purpose bit 0) refused.
///
/// Writer output: standard seekable layout — local headers carry the
/// final CRC/sizes (no data descriptors), UTF-8 name flag set.
nonisolated enum LocalZipArchive {
    // MARK: - Limits (mirrors zip.ts)

    static let maxEntryBytes = 5 * 1024 * 1024
    static let maxTotalBytes = 64 * 1024 * 1024

    // MARK: - Reader

    /// One decompressed entry.
    struct Entry {
        var name: String
        var data: Data
    }

    enum ZipError: LocalizedError {
        case notAZip
        case corrupt(String)
        case unsupported(String)
        case entryTooLarge(String)
        case totalTooLarge

        var errorDescription: String? {
            switch self {
            case .notAZip: return "不是有效的 zip 文件"
            case .corrupt(let detail): return "压缩包已损坏（\(detail)）"
            case .unsupported(let detail): return "压缩包条目不受支持（\(detail)）"
            case .entryTooLarge(let name): return "条目 \(name) 超过大小上限"
            case .totalTooLarge: return "文件解压后超过大小上限"
            }
        }
    }

    /// Reads every non-directory entry, applying the size caps and the
    /// same name normalization the server import applies.
    static func readEntries(from data: Data) throws -> [Entry] {
        guard data.count > 4, data[data.startIndex] == 0x50, data[data.startIndex + 1] == 0x4B else {
            throw ZipError.notAZip
        }
        let eocd = try findEndOfCentralDirectory(data)
        let entryCount = Int(eocd.entryCount)
        var offset = Int(eocd.centralDirectoryOffset)
        var entries: [Entry] = []
        var totalUncompressed = 0
        for _ in 0..<entryCount {
            guard offset + 46 <= data.count, data.uint32(offset) == 0x02014b50 else {
                throw ZipError.corrupt("central directory")
            }
            let flags = data.uint16(offset + 8)
            let method = data.uint16(offset + 10)
            let compressedSize = Int(data.uint32(offset + 20))
            let uncompressedSize = Int(data.uint32(offset + 24))
            let nameLength = Int(data.uint16(offset + 28))
            let extraLength = Int(data.uint16(offset + 30))
            let commentLength = Int(data.uint16(offset + 32))
            let localOffset = Int(data.uint32(offset + 42))
            guard offset + 46 + nameLength + extraLength + commentLength <= data.count else {
                throw ZipError.corrupt("central directory bounds")
            }
            let nameData = data.subdata(in: (offset + 46)..<(offset + 46 + nameLength))
            let rawName = String(data: nameData, encoding: .utf8) ?? String(data: nameData, encoding: .isoLatin1) ?? ""
            offset += 46 + nameLength + extraLength + commentLength

            // Directories and traversal segments drop (zip.ts readEntries).
            guard let name = normalizeEntryName(rawName), !rawName.hasSuffix("/") else {
                continue
            }
            guard flags & 1 == 0 else {
                throw ZipError.unsupported("加密条目 \(name)")
            }
            guard method == 0 || method == 8 else {
                throw ZipError.unsupported("压缩方法 \(method)（\(name)）")
            }
            guard uncompressedSize <= maxTotalBytes else {
                throw ZipError.entryTooLarge(name)
            }
            let bytes = try readEntryData(
                data, localOffset: localOffset, method: method,
                compressedSize: compressedSize, uncompressedSize: uncompressedSize, name: name
            )
            totalUncompressed += uncompressedSize
            if totalUncompressed > maxTotalBytes {
                throw ZipError.totalTooLarge
            }
            entries.append(Entry(name: name, data: bytes))
        }
        return entries
    }

    /// `..` segments and leading slashes drop; backslashes fold to `/`
    /// (zip.ts `normalizeEntryName`).
    static func normalizeEntryName(_ name: String) -> String? {
        let normalized = name.replacingOccurrences(of: "\\", with: "/")
        var trimmed = Substring(normalized)
        while trimmed.hasPrefix("/") { trimmed = trimmed.dropFirst() }
        if trimmed.split(separator: "/").contains("..") { return nil }
        return String(trimmed)
    }

    private struct EndOfCentralDirectory {
        var entryCount: UInt16
        var centralDirectoryOffset: UInt32
    }

    private static func findEndOfCentralDirectory(_ data: Data) throws -> EndOfCentralDirectory {
        // EOCD is at least 22 bytes; scan back over at most a 64KB comment.
        let signature = Data([0x50, 0x4B, 0x05, 0x06])
        let lowest = max(0, data.count - 22 - 65_536)
        var index = data.count - 22
        while index >= lowest {
            if data.subdata(in: index..<(index + 4)) == signature {
                return EndOfCentralDirectory(
                    entryCount: data.uint16(index + 10),
                    centralDirectoryOffset: data.uint32(index + 16)
                )
            }
            index -= 1
        }
        throw ZipError.corrupt("end of central directory")
    }

    private static func readEntryData(
        _ data: Data,
        localOffset: Int,
        method: UInt16,
        compressedSize: Int,
        uncompressedSize: Int,
        name: String
    ) throws -> Data {
        guard localOffset + 30 <= data.count, data.uint32(localOffset) == 0x04034b50 else {
            throw ZipError.corrupt("local header（\(name)）")
        }
        let nameLength = Int(data.uint16(localOffset + 26))
        let extraLength = Int(data.uint16(localOffset + 28))
        let dataStart = localOffset + 30 + nameLength + extraLength
        let dataEnd = dataStart + compressedSize
        guard dataStart <= dataEnd, dataEnd <= data.count else {
            throw ZipError.corrupt("entry bounds（\(name)）")
        }
        let stored = data.subdata(in: dataStart..<dataEnd)
        let inflated: Data
        switch method {
        case 0:
            inflated = stored
        default:
            guard let decoded = inflate(stored, expectedSize: uncompressedSize) else {
                throw ZipError.corrupt("解压失败（\(name)）")
            }
            inflated = decoded
        }
        guard inflated.count == uncompressedSize else {
            throw ZipError.corrupt("解压大小不符（\(name)：\(inflated.count) ≠ \(uncompressedSize)）")
        }
        return inflated
    }

    /// Raw DEFLATE decode (Apple's `COMPRESSION_ZLIB` IS raw deflate —
    /// no zlib wrapper, exactly zip's method 8 payload).
    private static func inflate(_ source: Data, expectedSize: Int) -> Data? {
        guard expectedSize > 0 else { return Data() }
        var destination = Data(count: expectedSize)
        let decoded = destination.withUnsafeMutableBytes { destinationBuffer -> Int in
            source.withUnsafeBytes { sourceBuffer -> Int in
                guard let sourceBase = sourceBuffer.bindMemory(to: UInt8.self).baseAddress,
                      let destinationBase = destinationBuffer.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return compression_decode_buffer(
                    destinationBase, expectedSize,
                    sourceBase, source.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        guard decoded == expectedSize else { return nil }
        destination.count = decoded
        return destination
    }

    // MARK: - Writer

    /// One entry to store.
    struct WriteEntry {
        var name: String
        var data: Data
        /// Photos ride STORE (already-compressed image bytes); everything
        /// else deflates. Default: deflate.
        var store: Bool = false

        init(name: String, data: Data, store: Bool = false) {
            self.name = name
            self.data = data
            self.store = store
        }
    }

    /// Builds the archive: local headers + data, then the central
    /// directory and the EOCD. Names are ASCII by construction (the
    /// server's rule — `data.json`, `photos/E…`), UTF-8 flag set anyway.
    static func archive(_ entries: [WriteEntry]) -> Data {
        var out = Data()
        var central = Data()
        for entry in entries {
            let nameBytes = Array(entry.name.utf8)
            let crc = crc32(entry.data)
            let (method, payload): (UInt16, Data)
            if entry.store {
                (method, payload) = (0, entry.data)
            } else if let deflated = deflate(entry.data), deflated.count < entry.data.count {
                (method, payload) = (8, deflated)
            } else {
                (method, payload) = (0, entry.data)
            }
            let offset = UInt32(truncatingIfNeeded: out.count)
            // Local file header.
            out.appendLE(UInt32(0x04034b50))
            out.appendLE(UInt16(20))          // version needed
            out.appendLE(UInt16(0x0800))      // UTF-8 names, no descriptor
            out.appendLE(method)
            out.appendLE(UInt16(0))           // mod time (not carried)
            out.appendLE(UInt16(0x21))        // mod date (1980-01-01)
            out.appendLE(crc)
            out.appendLE(UInt32(truncatingIfNeeded: payload.count))
            out.appendLE(UInt32(truncatingIfNeeded: entry.data.count))
            out.appendLE(UInt16(nameBytes.count))
            out.appendLE(UInt16(0))           // extra
            out.append(contentsOf: nameBytes)
            out.append(payload)
            // Central directory record.
            central.appendLE(UInt32(0x02014b50))
            central.appendLE(UInt16(20))      // version made by
            central.appendLE(UInt16(20))      // version needed
            central.appendLE(UInt16(0x0800))
            central.appendLE(method)
            central.appendLE(UInt16(0))
            central.appendLE(UInt16(0x21))
            central.appendLE(crc)
            central.appendLE(UInt32(truncatingIfNeeded: payload.count))
            central.appendLE(UInt32(truncatingIfNeeded: entry.data.count))
            central.appendLE(UInt16(nameBytes.count))
            central.appendLE(UInt16(0))       // extra
            central.appendLE(UInt16(0))       // comment
            central.appendLE(UInt16(0))       // disk number
            central.appendLE(UInt16(0))       // internal attrs
            central.appendLE(UInt32(0))       // external attrs
            central.appendLE(offset)
            central.append(contentsOf: nameBytes)
        }
        let centralOffset = UInt32(truncatingIfNeeded: out.count)
        out.append(central)
        // EOCD.
        out.appendLE(UInt32(0x06054b50))
        out.appendLE(UInt16(0))               // disk
        out.appendLE(UInt16(0))               // disk with directory
        out.appendLE(UInt16(entries.count))
        out.appendLE(UInt16(entries.count))
        out.appendLE(UInt32(truncatingIfNeeded: central.count))
        out.appendLE(centralOffset)
        out.appendLE(UInt16(0))               // comment
        return out
    }

    /// Raw DEFLATE encode; nil when the compressor refuses (caller falls
    /// back to STORE).
    private static func deflate(_ source: Data) -> Data? {
        guard !source.isEmpty else { return Data() }
        let destinationCapacity = source.count
        var destination = Data(count: destinationCapacity)
        let encoded = destination.withUnsafeMutableBytes { destinationBuffer -> Int in
            source.withUnsafeBytes { sourceBuffer -> Int in
                guard let sourceBase = sourceBuffer.bindMemory(to: UInt8.self).baseAddress,
                      let destinationBase = destinationBuffer.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return compression_encode_buffer(
                    destinationBase, destinationCapacity,
                    sourceBase, source.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        guard encoded > 0 else { return nil }
        destination.count = encoded
        return destination
    }

    // MARK: - CRC32 (IEEE 802.3, the zip polynomial)

    private static let crcTable: [UInt32] = {
        (0..<256).map { index -> UInt32 in
            var value = UInt32(index)
            for _ in 0..<8 {
                value = (value & 1) != 0 ? (0xEDB8_8320 ^ (value >> 1)) : (value >> 1)
            }
            return value
        }
    }()

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { buffer in
            for byte in buffer.bindMemory(to: UInt8.self) {
                crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}

nonisolated private extension Data {
    func uint16(_ offset: Int) -> UInt16 {
        UInt16(self[startIndex + offset]) | (UInt16(self[startIndex + offset + 1]) << 8)
    }

    func uint32(_ offset: Int) -> UInt32 {
        UInt32(self[startIndex + offset])
            | (UInt32(self[startIndex + offset + 1]) << 8)
            | (UInt32(self[startIndex + offset + 2]) << 16)
            | (UInt32(self[startIndex + offset + 3]) << 24)
    }

    mutating func appendLE(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendLE(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}
