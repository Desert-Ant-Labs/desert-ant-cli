import Foundation

/// Cross-platform ZIP archive reader & surgical writer for OOXML (`.xlsx`, `.docx`, `.pptx`, `.odt`, `.ods`).
///
/// Untouched entries retain their exact original compressed bytes and metadata byte-for-byte,
/// so charts, images, themes, styles, and macros are never lost when editing a single XML part.
public struct OOXMLArchive: Sendable {
    public static let maxArchiveBytes = 100 * 1024 * 1024
    public static let maxEntryBytes = 64 * 1024 * 1024
    public static let maxEntries = 10_000

    public struct Entry: Sendable {
        public let name: String
        public let method: UInt16
        public let crc32: UInt32
        public let compressedSize: UInt32
        public let uncompressedSize: UInt32
        public let compressedData: Data
        public let modTime: UInt16
        public let modDate: UInt16
        public let externalAttrs: UInt32

        public init(
            name: String,
            method: UInt16,
            crc32: UInt32,
            compressedSize: UInt32,
            uncompressedSize: UInt32,
            compressedData: Data,
            modTime: UInt16 = 0,
            modDate: UInt16 = 0,
            externalAttrs: UInt32 = 0
        ) {
            self.name = name
            self.method = method
            self.crc32 = crc32
            self.compressedSize = compressedSize
            self.uncompressedSize = uncompressedSize
            self.compressedData = compressedData
            self.modTime = modTime
            self.modDate = modDate
            self.externalAttrs = externalAttrs
        }
    }

    private var entriesByName: [String: Entry]
    private var orderedNames: [String]

    public var entryNames: [String] { orderedNames }

    public init() {
        self.entriesByName = [:]
        self.orderedNames = []
    }

    public init(data: Data) throws {
        guard data.count <= Self.maxArchiveBytes else {
            throw DocumentError("Archive exceeds maximum supported size (\(Self.maxArchiveBytes) bytes).")
        }
        let parsed = try Self.parseZIP(data)
        self.entriesByName = [:]
        self.orderedNames = []
        for entry in parsed {
            if self.entriesByName[entry.name] != nil {
                throw DocumentError("Corrupt ZIP archive: duplicate entry '\(entry.name)'.")
            }
            self.orderedNames.append(entry.name)
            self.entriesByName[entry.name] = entry
        }
    }

    public init(url: URL) throws {
        let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        if vals?.isRegularFile == false {
            throw DocumentError("'\(url.lastPathComponent)' is not a regular file.")
        }
        if let size = vals?.fileSize, size > Self.maxArchiveBytes {
            throw DocumentError("Archive '\(url.lastPathComponent)' exceeds maximum supported size (\(Self.maxArchiveBytes) bytes).")
        }
        let data = try Data(contentsOf: url)
        try self.init(data: data)
    }

    public func contains(_ name: String) -> Bool {
        entriesByName[name] != nil
    }

    public func readEntry(_ name: String, maxBytes: Int = OOXMLArchive.maxEntryBytes) throws -> Data {
        guard let entry = entriesByName[name] else {
            throw DocumentError("Archive entry '\(name)' not found.")
        }
        let limit = max(1, min(maxBytes, Self.maxEntryBytes))
        guard Int(entry.uncompressedSize) <= limit else {
            throw DocumentError("Archive entry '\(name)' exceeds safe size limit (\(limit) bytes).")
        }
        let decoded: Data
        switch entry.method {
        case 0:
            guard entry.compressedData.count <= limit else {
                throw DocumentError("Archive entry '\(name)' exceeds safe size limit.")
            }
            decoded = entry.compressedData
        case 8:
            decoded = try DeflateCodec.inflate(
                entry.compressedData,
                expectedSize: min(Int(entry.uncompressedSize), limit),
                maxOutputBytes: limit
            )
        default:
            throw DocumentError("Unsupported ZIP compression method \(entry.method) for '\(name)'.")
        }
        guard decoded.count == Int(entry.uncompressedSize) else {
            throw DocumentError("Archive entry '\(name)' size mismatch (expected \(entry.uncompressedSize), got \(decoded.count)).")
        }
        guard CRC32.compute(decoded) == entry.crc32 else {
            throw DocumentError("Archive entry '\(name)' CRC32 checksum mismatch.")
        }
        return decoded
    }

    public func readUTF8(_ name: String) throws -> String {
        let data = try readEntry(name)
        return String(decoding: data, as: UTF8.self)
    }

    public mutating func setEntry(_ name: String, data: Data, compress: Bool = true) {
        let crc = CRC32.compute(data)
        let method: UInt16
        let payload: Data
        if compress && data.count >= 64, let deflated = try? DeflateCodec.deflate(data), deflated.count < data.count {
            method = 8
            payload = deflated
        } else {
            method = 0
            payload = data
        }
        let existing = entriesByName[name]
        let entry = Entry(
            name: name,
            method: method,
            crc32: crc,
            compressedSize: UInt32(payload.count),
            uncompressedSize: UInt32(data.count),
            compressedData: payload,
            modTime: existing?.modTime ?? 0,
            modDate: existing?.modDate ?? 0x5421,
            externalAttrs: existing?.externalAttrs ?? 0
        )
        if existing == nil {
            orderedNames.append(name)
        }
        entriesByName[name] = entry
    }

    public mutating func setUTF8(_ name: String, text: String, compress: Bool = true) {
        setEntry(name, data: Data(text.utf8), compress: compress)
    }

    public mutating func removeEntry(_ name: String) {
        entriesByName.removeValue(forKey: name)
        orderedNames.removeAll { $0 == name }
    }

    public func serialize() -> Data {
        var out = Data()
        var centralDirectory = Data()
        var entryCount: UInt16 = 0

        for name in orderedNames {
            guard let entry = entriesByName[name] else { continue }
            let nameData = Data(entry.name.utf8)
            let localHeaderOffset = UInt32(out.count)

            // Local file header
            out.appendLE(UInt32(0x04034B50))
            out.appendLE(UInt16(20)) // version needed
            out.appendLE(UInt16(0x0800)) // UTF-8 flag
            out.appendLE(entry.method)
            out.appendLE(entry.modTime)
            out.appendLE(entry.modDate)
            out.appendLE(entry.crc32)
            out.appendLE(entry.compressedSize)
            out.appendLE(entry.uncompressedSize)
            out.appendLE(UInt16(nameData.count))
            out.appendLE(UInt16(0)) // extra length
            out.append(nameData)
            out.append(entry.compressedData)

            // Central directory header
            centralDirectory.appendLE(UInt32(0x02014B50))
            centralDirectory.appendLE(UInt16(20)) // version made by
            centralDirectory.appendLE(UInt16(20)) // version needed
            centralDirectory.appendLE(UInt16(0x0800)) // UTF-8 flag
            centralDirectory.appendLE(entry.method)
            centralDirectory.appendLE(entry.modTime)
            centralDirectory.appendLE(entry.modDate)
            centralDirectory.appendLE(entry.crc32)
            centralDirectory.appendLE(entry.compressedSize)
            centralDirectory.appendLE(entry.uncompressedSize)
            centralDirectory.appendLE(UInt16(nameData.count))
            centralDirectory.appendLE(UInt16(0)) // extra
            centralDirectory.appendLE(UInt16(0)) // comment
            centralDirectory.appendLE(UInt16(0)) // disk start
            centralDirectory.appendLE(UInt16(0)) // internal attrs
            centralDirectory.appendLE(entry.externalAttrs)
            centralDirectory.appendLE(localHeaderOffset)
            centralDirectory.append(nameData)
            entryCount &+= 1
        }

        let cdOffset = UInt32(out.count)
        let cdSize = UInt32(centralDirectory.count)
        out.append(centralDirectory)

        // End of central directory
        out.appendLE(UInt32(0x06054B50))
        out.appendLE(UInt16(0)) // disk number
        out.appendLE(UInt16(0)) // cd disk
        out.appendLE(entryCount)
        out.appendLE(entryCount)
        out.appendLE(cdSize)
        out.appendLE(cdOffset)
        out.appendLE(UInt16(0)) // comment length
        return out
    }

    // MARK: - ZIP Parser

    private static func parseZIP(_ data: Data) throws -> [Entry] {
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else {
            throw DocumentError("Not a valid ZIP/OOXML file (too small).")
        }
        let minOffset = max(0, bytes.count - 65_557)
        var eocdOffset: Int? = nil
        var idx = bytes.count - 22
        while idx >= minOffset {
            if bytes[idx] == 0x50 && bytes[idx + 1] == 0x4B && bytes[idx + 2] == 0x05 && bytes[idx + 3] == 0x06 {
                let commentLen = Int(readU16(bytes, idx + 20))
                if idx + 22 + commentLen == bytes.count {
                    eocdOffset = idx
                    break
                }
            }
            idx -= 1
        }
        guard let eocd = eocdOffset else {
            throw DocumentError("Not a valid ZIP/OOXML file (missing central directory).")
        }

        let totalEntriesU16 = readU16(bytes, eocd + 10)
        let cdSizeU32 = readU32(bytes, eocd + 12)
        let cdOffsetU32 = readU32(bytes, eocd + 16)
        if totalEntriesU16 == 0xFFFF || cdSizeU32 == 0xFFFF_FFFF || cdOffsetU32 == 0xFFFF_FFFF {
            throw DocumentError("ZIP64 archives are not supported.")
        }
        let totalEntries = Int(totalEntriesU16)
        guard totalEntries <= Self.maxEntries else {
            throw DocumentError("ZIP archive exceeds maximum entry count (\(Self.maxEntries)).")
        }
        let cdSize = Int(cdSizeU32)
        let cdOffset = Int(cdOffsetU32)
        guard cdOffset >= 0, cdSize >= 0, cdOffset + cdSize <= bytes.count else {
            throw DocumentError("Corrupt ZIP central directory bounds.")
        }

        var entries: [Entry] = []
        entries.reserveCapacity(min(totalEntries, 1024))
        var pos = cdOffset
        let cdEnd = cdOffset + cdSize
        var totalUncompressedBudget: Int64 = 0

        while pos + 46 <= cdEnd && entries.count < totalEntries {
            guard readU32(bytes, pos) == 0x02014B50 else {
                throw DocumentError("Corrupt ZIP central directory signature.")
            }
            let method = readU16(bytes, pos + 10)
            let modTime = readU16(bytes, pos + 12)
            let modDate = readU16(bytes, pos + 14)
            let crc = readU32(bytes, pos + 16)
            let compSize = readU32(bytes, pos + 20)
            let uncompSize = readU32(bytes, pos + 24)
            if compSize == 0xFFFF_FFFF || uncompSize == 0xFFFF_FFFF {
                throw DocumentError("ZIP64 entry sizes are not supported.")
            }
            let nameLen = Int(readU16(bytes, pos + 28))
            let extraLen = Int(readU16(bytes, pos + 30))
            let commentLen = Int(readU16(bytes, pos + 32))
            let externalAttrs = readU32(bytes, pos + 38)
            let localOffset = Int(readU32(bytes, pos + 42))

            let nameStart = pos + 46
            let nextPos = nameStart + nameLen + extraLen + commentLen
            guard nameStart + nameLen <= cdEnd, nextPos <= cdEnd else {
                throw DocumentError("Truncated ZIP central directory record.")
            }
            let name = String(decoding: bytes[nameStart..<(nameStart + nameLen)], as: UTF8.self)
            guard isSafeEntryName(name) else {
                throw DocumentError("Unsafe ZIP entry name '\(name)'.")
            }
            pos = nextPos

            totalUncompressedBudget += Int64(uncompSize)
            guard totalUncompressedBudget <= Int64(256 * 1024 * 1024) else {
                throw DocumentError("ZIP archive total uncompressed size exceeds safe limit (256 MB).")
            }

            // Read local header to find exact payload offset
            guard localOffset >= 0, localOffset + 30 <= bytes.count, readU32(bytes, localOffset) == 0x04034B50 else {
                throw DocumentError("Corrupt local file header for '\(name)'.")
            }
            let localNameLen = Int(readU16(bytes, localOffset + 26))
            let localExtraLen = Int(readU16(bytes, localOffset + 28))
            let payloadStart = localOffset + 30 + localNameLen + localExtraLen
            let payloadEnd = payloadStart + Int(compSize)
            guard payloadStart >= 0, payloadEnd >= payloadStart, payloadEnd <= bytes.count else {
                throw DocumentError("Truncated ZIP entry payload for '\(name)'.")
            }
            let compressed = Data(bytes[payloadStart..<payloadEnd])
            entries.append(Entry(
                name: name,
                method: method,
                crc32: crc,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                compressedData: compressed,
                modTime: modTime,
                modDate: modDate,
                externalAttrs: externalAttrs
            ))
        }
        return entries
    }

    private static func isSafeEntryName(_ name: String) -> Bool {
        guard !name.isEmpty, !name.contains("\0") else { return false }
        if name.hasPrefix("/") || name.hasPrefix("\\") { return false }
        for part in name.split(whereSeparator: { $0 == "/" || $0 == "\\" }) {
            if part == ".." { return false }
        }
        return true
    }

    private static func readU16(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
    }

    private static func readU32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }
}

private extension Data {
    mutating func appendLE(_ v: UInt16) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ v: UInt32) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
