import Foundation
#if canImport(Compression)
import Compression
#endif

// MARK: - CRC32

public enum CRC32 {
    private static let table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    public static func compute(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = table[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}

// MARK: - Cross-Platform RFC 1951 Deflate/Inflate Codec

public enum DeflateCodec {
    public static let defaultMaxOutputBytes = 64 * 1024 * 1024

    public static func inflate(
        _ data: Data,
        expectedSize: Int = 0,
        maxOutputBytes: Int = DeflateCodec.defaultMaxOutputBytes
    ) throws -> Data {
        if data.isEmpty { return Data() }
        let limit = max(1, min(maxOutputBytes, 128 * 1024 * 1024))
        #if canImport(Compression)
        switch appleInflate(data, expectedSize: expectedSize, maxOutputBytes: limit) {
        case .ok(let fast):
            try checkRatio(compressedCount: data.count, inflatedCount: fast.count)
            return fast
        case .tooLarge:
            throw DocumentError("Decompressed stream exceeds safe limit (\(limit) bytes).")
        case .fallback:
            break
        }
        #endif
        let decoded = try pureInflate(data, expectedSize: expectedSize, maxOutputBytes: limit)
        try checkRatio(compressedCount: data.count, inflatedCount: decoded.count)
        return decoded
    }

    private static func checkRatio(compressedCount: Int, inflatedCount: Int) throws {
        // Reject extreme zip bombs (>100:1 ratio when output exceeds 2 MB).
        if inflatedCount > 2 * 1024 * 1024 && compressedCount > 0 && (inflatedCount / compressedCount) > 100 {
            throw DocumentError("Decompressed stream rejected due to excessive compression ratio.")
        }
    }

    public static func deflate(_ data: Data) throws -> Data {
        if data.isEmpty { return Data() }
        #if canImport(Compression)
        if let fast = appleDeflate(data) {
            return fast
        }
        #endif
        return pureDeflateFixedHuffman(data)
    }

    /// Inflates a zlib-wrapped stream (RFC 1950: 2-byte header + raw DEFLATE + 4-byte Adler32), used by PDF FlateDecode.
    public static func inflateZlib(_ data: Data, maxOutputBytes: Int = 32 * 1024 * 1024) throws -> Data {
        guard data.count >= 6 else { throw DocumentError("Truncated zlib stream.") }
        let bytes = [UInt8](data)
        let cmf = bytes[0]
        let flg = bytes[1]
        guard (cmf & 0x0F) == 8, ((Int(cmf) << 8) + Int(flg)) % 31 == 0 else {
            throw DocumentError("Invalid zlib header.")
        }
        let hasDict = (flg & 0x20) != 0
        let start = hasDict ? 6 : 2
        guard start < bytes.count else { throw DocumentError("Invalid zlib payload offset.") }
        let raw = Data(bytes[start..<bytes.count])
        return try inflate(raw, expectedSize: min(maxOutputBytes, max(256, data.count * 4)), maxOutputBytes: maxOutputBytes)
    }

    #if canImport(Compression)
    private enum AppleInflateResult {
        case ok(Data)
        case tooLarge
        case fallback
    }

    private static func appleInflate(_ data: Data, expectedSize: Int, maxOutputBytes: Int) -> AppleInflateResult {
        let clampedExpected = max(0, min(expectedSize, maxOutputBytes))
        var cap = min(maxOutputBytes + 1, max(clampedExpected + 64, max(min(data.count * 4, maxOutputBytes), 4096)))
        for _ in 0..<12 {
            var dst = [UInt8](repeating: 0, count: cap)
            let decodedCount: Int = data.withUnsafeBytes { rawSrc in
                guard let srcPtr = rawSrc.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(&dst, cap, srcPtr, data.count, nil, COMPRESSION_ZLIB)
            }
            if decodedCount > 0 && decodedCount < cap {
                if decodedCount > maxOutputBytes { return .tooLarge }
                return .ok(Data(dst[0..<decodedCount]))
            }
            if decodedCount == 0 {
                return .fallback
            }
            if cap >= maxOutputBytes + 1 {
                return .tooLarge
            }
            cap = min(maxOutputBytes + 1, cap * 2)
        }
        return .tooLarge
    }

    private static func appleDeflate(_ data: Data) -> Data? {
        let cap = max(data.count + 512, 4096)
        var dst = [UInt8](repeating: 0, count: cap)
        let encodedCount: Int = data.withUnsafeBytes { rawSrc in
            guard let srcPtr = rawSrc.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(&dst, cap, srcPtr, data.count, nil, COMPRESSION_ZLIB)
        }
        guard encodedCount > 0 else { return nil }
        return Data(dst[0..<encodedCount])
    }
    #endif

    // MARK: - Pure-Swift RFC 1951 Inflate (macOS/Linux/Windows)

    private struct BitReader {
        let bytes: [UInt8]
        var bytePos: Int = 0
        var bitBuf: UInt32 = 0
        var bitCount: Int = 0

        mutating func ensure(_ n: Int) throws {
            while bitCount < n {
                guard bytePos < bytes.count else {
                    throw DocumentError("Unexpected end of DEFLATE stream.")
                }
                bitBuf |= UInt32(bytes[bytePos]) << bitCount
                bytePos += 1
                bitCount += 8
            }
        }

        mutating func readBits(_ n: Int) throws -> Int {
            if n == 0 { return 0 }
            try ensure(n)
            let val = Int(bitBuf & ((UInt32(1) << n) - 1))
            bitBuf >>= n
            bitCount -= n
            return val
        }

        mutating func alignToByte() {
            let drop = bitCount & 7
            bitBuf >>= drop
            bitCount -= drop
        }

        mutating func readByteAlignedU16() throws -> UInt16 {
            alignToByte()
            let lo = try readBits(8)
            let hi = try readBits(8)
            return UInt16(lo | (hi << 8))
        }
    }

    private struct HuffmanTable {
        let counts: [Int]
        let symbols: [Int]
        let maxBits: Int

        init(lengths: [Int]) throws {
            let maxB = lengths.max() ?? 0
            self.maxBits = maxB
            var counts = [Int](repeating: 0, count: max(16, maxB + 1))
            for len in lengths where len > 0 {
                counts[len] += 1
            }
            var offsets = [Int](repeating: 0, count: counts.count)
            var sum = 0
            for bits in 1..<counts.count {
                offsets[bits] = sum
                sum += counts[bits]
            }
            var symbols = [Int](repeating: 0, count: sum)
            for (sym, len) in lengths.enumerated() where len > 0 {
                symbols[offsets[len]] = sym
                offsets[len] += 1
            }
            self.counts = counts
            self.symbols = symbols
        }

        func decode(_ reader: inout BitReader) throws -> Int {
            var code = 0
            var first = 0
            var index = 0
            for len in 1...max(1, maxBits) {
                code |= try reader.readBits(1)
                let count = counts[len]
                if code - count < first {
                    return symbols[index + (code - first)]
                }
                index += count
                first = (first + count) << 1
                code <<= 1
            }
            throw DocumentError("Invalid Huffman code in DEFLATE stream.")
        }
    }

    private static let lengthBase: [Int] = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
    ]
    private static let lengthExtra: [Int] = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
    ]
    private static let distBase: [Int] = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577
    ]
    private static let distExtra: [Int] = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
    ]
    private static let codeLengthOrder: [Int] = [
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15
    ]

    public static func pureInflate(
        _ data: Data,
        expectedSize: Int = 0,
        maxOutputBytes: Int = DeflateCodec.defaultMaxOutputBytes
    ) throws -> Data {
        let limit = max(1, min(maxOutputBytes, 128 * 1024 * 1024))
        var reader = BitReader(bytes: [UInt8](data))
        var out: [UInt8] = []
        if expectedSize > 0 && expectedSize <= min(limit, 16 * 1024 * 1024) {
            out.reserveCapacity(expectedSize)
        }

        let fixedLit = try HuffmanTable(lengths: (0..<288).map { sym in
            if sym <= 143 { return 8 }
            if sym <= 255 { return 9 }
            if sym <= 279 { return 7 }
            return 8
        })
        let fixedDist = try HuffmanTable(lengths: [Int](repeating: 5, count: 32))

        var isFinal = false
        while !isFinal {
            isFinal = try reader.readBits(1) == 1
            let btype = try reader.readBits(2)

            switch btype {
            case 0:
                let len = Int(try reader.readByteAlignedU16())
                let nlen = Int(try reader.readByteAlignedU16())
                guard (len ^ 0xFFFF) == nlen else {
                    throw DocumentError("Corrupt stored DEFLATE block length.")
                }
                guard out.count + len <= limit else {
                    throw DocumentError("Decompressed stream exceeds safe limit (\(limit) bytes).")
                }
                for _ in 0..<len {
                    out.append(UInt8(try reader.readBits(8)))
                }

            case 1, 2:
                let litTable: HuffmanTable
                let distTable: HuffmanTable
                if btype == 1 {
                    litTable = fixedLit
                    distTable = fixedDist
                } else {
                    let hlit = try reader.readBits(5) + 257
                    let hdist = try reader.readBits(5) + 1
                    let hclen = try reader.readBits(4) + 4
                    var clLengths = [Int](repeating: 0, count: 19)
                    for i in 0..<hclen {
                        clLengths[codeLengthOrder[i]] = try reader.readBits(3)
                    }
                    let clTable = try HuffmanTable(lengths: clLengths)
                    var combined: [Int] = []
                    combined.reserveCapacity(hlit + hdist)
                    while combined.count < hlit + hdist {
                        let sym = try clTable.decode(&reader)
                        if sym < 16 {
                            combined.append(sym)
                        } else if sym == 16 {
                            guard let prev = combined.last else { throw DocumentError("Bad repeat in DEFLATE header.") }
                            let count = try reader.readBits(2) + 3
                            combined.append(contentsOf: repeatElement(prev, count: count))
                        } else if sym == 17 {
                            let count = try reader.readBits(3) + 3
                            combined.append(contentsOf: repeatElement(0, count: count))
                        } else if sym == 18 {
                            let count = try reader.readBits(7) + 11
                            combined.append(contentsOf: repeatElement(0, count: count))
                        } else {
                            throw DocumentError("Invalid code-length symbol \(sym).")
                        }
                    }
                    litTable = try HuffmanTable(lengths: Array(combined[0..<hlit]))
                    distTable = try HuffmanTable(lengths: Array(combined[hlit..<(hlit + hdist)]))
                }

                while true {
                    let sym = try litTable.decode(&reader)
                    if sym < 256 {
                        guard out.count < limit else {
                            throw DocumentError("Decompressed stream exceeds safe limit (\(limit) bytes).")
                        }
                        out.append(UInt8(sym))
                    } else if sym == 256 {
                        break
                    } else {
                        let lenIdx = sym - 257
                        guard lenIdx >= 0, lenIdx < lengthBase.count else {
                            throw DocumentError("Invalid DEFLATE length symbol \(sym).")
                        }
                        let length = lengthBase[lenIdx] + (try reader.readBits(lengthExtra[lenIdx]))
                        let distSym = try distTable.decode(&reader)
                        guard distSym >= 0, distSym < distBase.count else {
                            throw DocumentError("Invalid DEFLATE distance symbol \(distSym).")
                        }
                        let distance = distBase[distSym] + (try reader.readBits(distExtra[distSym]))
                        guard distance > 0, distance <= out.count else {
                            throw DocumentError("DEFLATE back-reference out of range.")
                        }
                        guard out.count + length <= limit else {
                            throw DocumentError("Decompressed stream exceeds safe limit (\(limit) bytes).")
                        }
                        for _ in 0..<length {
                            out.append(out[out.count - distance])
                        }
                    }
                }

            default:
                throw DocumentError("Invalid DEFLATE block type \(btype).")
            }
        }
        return Data(out)
    }

    // MARK: - Pure-Swift RFC 1951 Deflate (Fixed Huffman + LZ77)

    private struct BitWriter {
        var bytes: [UInt8] = []
        var bitBuf: UInt32 = 0
        var bitCount: Int = 0

        mutating func writeBits(_ value: Int, count: Int) {
            bitBuf |= UInt32(value & ((1 << count) - 1)) << bitCount
            bitCount += count
            while bitCount >= 8 {
                bytes.append(UInt8(bitBuf & 0xFF))
                bitBuf >>= 8
                bitCount -= 8
            }
        }

        mutating func writeReversedBits(_ code: Int, count: Int) {
            var rev = 0
            for i in 0..<count {
                if (code & (1 << (count - 1 - i))) != 0 {
                    rev |= 1 << i
                }
            }
            writeBits(rev, count: count)
        }

        mutating func flush() {
            if bitCount > 0 {
                bytes.append(UInt8(bitBuf & 0xFF))
                bitBuf = 0
                bitCount = 0
            }
        }
    }

    private static func writeFixedLit(_ w: inout BitWriter, sym: Int) {
        if sym <= 143 {
            w.writeReversedBits(0x30 + sym, count: 8)
        } else if sym <= 255 {
            w.writeReversedBits(0x190 + (sym - 144), count: 9)
        } else if sym <= 279 {
            w.writeReversedBits(sym - 256, count: 7)
        } else {
            w.writeReversedBits(0xC0 + (sym - 280), count: 8)
        }
    }

    public static func pureDeflateFixedHuffman(_ data: Data) -> Data {
        let src = [UInt8](data)
        var w = BitWriter()
        w.writeBits(1, count: 1) // BFINAL
        w.writeBits(1, count: 2) // BTYPE = fixed Huffman

        var head = [Int](repeating: -1, count: 1 << 14)
        var pos = 0
        let n = src.count

        while pos < n {
            var bestLen = 0
            var bestDist = 0
            if pos + 3 <= n {
                let h = ((Int(src[pos]) << 6) ^ (Int(src[pos + 1]) << 3) ^ Int(src[pos + 2])) & ((1 << 14) - 1)
                let prev = head[h]
                head[h] = pos
                if prev >= 0 {
                    let dist = pos - prev
                    if dist > 0 && dist <= 32_768 {
                        var len = 0
                        let maxL = min(258, n - pos)
                        while len < maxL && src[prev + len] == src[pos + len] {
                            len += 1
                        }
                        if len >= 3 {
                            bestLen = len
                            bestDist = dist
                        }
                    }
                }
            }

            if bestLen >= 3 {
                var lIdx = 0
                while lIdx + 1 < lengthBase.count && lengthBase[lIdx + 1] <= bestLen {
                    lIdx += 1
                }
                writeFixedLit(&w, sym: 257 + lIdx)
                if lengthExtra[lIdx] > 0 {
                    w.writeBits(bestLen - lengthBase[lIdx], count: lengthExtra[lIdx])
                }
                var dIdx = 0
                while dIdx + 1 < distBase.count && distBase[dIdx + 1] <= bestDist {
                    dIdx += 1
                }
                w.writeReversedBits(dIdx, count: 5)
                if distExtra[dIdx] > 0 {
                    w.writeBits(bestDist - distBase[dIdx], count: distExtra[dIdx])
                }
                pos += bestLen
            } else {
                writeFixedLit(&w, sym: Int(src[pos]))
                pos += 1
            }
        }

        writeFixedLit(&w, sym: 256) // EOB
        w.flush()
        return Data(w.bytes)
    }
}
