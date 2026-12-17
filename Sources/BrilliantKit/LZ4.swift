import Foundation

/// LZ4 frames, the format `frame.compression.decompress` reads on the glasses
/// and Python's `lz4.frame` writes.
///
/// `compressFrame` writes the same frame header as `lz4.frame.compress`
/// (independent 64 KB blocks, content size stored, no checksums). Its blocks
/// come from a simpler matcher than lz4's level 9, so the bytes differ from
/// Python's while decoding to the same data.
public enum LZ4 {
    public enum DecodeError: Error, Equatable {
        case badMagic, unsupported, truncated, corrupt
    }

    private static let magic: UInt32 = 0x184D_2204
    private static let blockMax = 64 * 1024

    /// One LZ4 frame holding `data`.
    public static func compressFrame(_ data: Data) -> Data {
        let input = [UInt8](data)
        var out = Data()
        appendLE32(&out, magic)
        var descriptor: [UInt8] = [0x68, 0x40]  // version 01, independent blocks, content size; 64 KB blocks
        var size = UInt64(input.count)
        for _ in 0 ..< 8 {
            descriptor.append(UInt8(size & 0xFF))
            size >>= 8
        }
        out.append(contentsOf: descriptor)
        out.append(UInt8((xxh32(descriptor) >> 8) & 0xFF))
        var start = 0
        while start < input.count {
            let end = min(input.count, start + blockMax)
            let block = compressBlock(input[start ..< end])
            if block.count < end - start {
                appendLE32(&out, UInt32(block.count))
                out.append(contentsOf: block)
            } else {
                appendLE32(&out, UInt32(end - start) | 0x8000_0000)
                out.append(contentsOf: input[start ..< end])
            }
            start = end
        }
        appendLE32(&out, 0)
        return out
    }

    /// The data in one or more LZ4 frames (skippable frames are skipped).
    public static func decompressFrame(_ frame: Data) throws -> Data {
        let bytes = [UInt8](frame)
        var at = 0
        var out = [UInt8]()
        func le32() throws -> UInt32 {
            guard at + 4 <= bytes.count else { throw DecodeError.truncated }
            defer { at += 4 }
            return UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
        }
        while at < bytes.count {
            let word = try le32()
            if word & 0xFFFF_FFF0 == 0x184D_2A50 {
                at += Int(try le32())
                continue
            }
            guard word == magic else { throw DecodeError.badMagic }
            guard at + 2 <= bytes.count else { throw DecodeError.truncated }
            let flags = bytes[at]
            guard flags & 0xC0 == 0x40, flags & 0x01 == 0 else { throw DecodeError.unsupported }
            at += 2
            if flags & 0x08 != 0 { at += 8 }
            at += 1  // header checksum
            guard at <= bytes.count else { throw DecodeError.truncated }
            while true {
                let header = try le32()
                if header == 0 { break }
                let length = Int(header & 0x7FFF_FFFF)
                guard at + length <= bytes.count else { throw DecodeError.truncated }
                if header & 0x8000_0000 != 0 {
                    out.append(contentsOf: bytes[at ..< at + length])
                } else {
                    try decompressBlock(bytes[at ..< at + length], into: &out)
                }
                at += length
                if flags & 0x10 != 0 { at += 4 }
            }
            if flags & 0x04 != 0 { at += 4 }
        }
        return Data(out)
    }

    // MARK: - Blocks

    static func compressBlock(_ block: ArraySlice<UInt8>) -> [UInt8] {
        let src = Array(block)
        let n = src.count
        var out = [UInt8]()
        out.reserveCapacity(n / 2 + 16)
        var table = [Int](repeating: -1, count: 1 << 14)
        func read32(_ i: Int) -> UInt32 {
            UInt32(src[i]) | UInt32(src[i + 1]) << 8 | UInt32(src[i + 2]) << 16 | UInt32(src[i + 3]) << 24
        }
        func hash(_ v: UInt32) -> Int { Int((v &* 2_654_435_761) >> 18) }
        func appendLength(_ value: Int) {
            var rest = value
            while rest >= 255 {
                out.append(255)
                rest -= 255
            }
            out.append(UInt8(rest))
        }
        var anchor = 0
        var i = 0
        let matchLimit = n - 12  // the last match starts at least 12 bytes before the end
        let copyLimit = n - 5  // and the last 5 bytes are literals
        while i < matchLimit {
            let value = read32(i)
            let h = hash(value)
            let candidate = table[h]
            table[h] = i
            guard candidate >= 0, i - candidate <= 65535, read32(candidate) == value else {
                i += 1
                continue
            }
            var length = 4
            while i + length < copyLimit, src[candidate + length] == src[i + length] { length += 1 }
            let literals = i - anchor
            let matchCode = length - 4
            out.append(UInt8(min(literals, 15) << 4 | min(matchCode, 15)))
            if literals >= 15 { appendLength(literals - 15) }
            out.append(contentsOf: src[anchor ..< i])
            let offset = i - candidate
            out.append(UInt8(offset & 0xFF))
            out.append(UInt8(offset >> 8))
            if matchCode >= 15 { appendLength(matchCode - 15) }
            i += length
            anchor = i
        }
        let literals = n - anchor
        out.append(UInt8(min(literals, 15) << 4))
        if literals >= 15 { appendLength(literals - 15) }
        out.append(contentsOf: src[anchor ..< n])
        return out
    }

    static func decompressBlock(_ block: ArraySlice<UInt8>, into out: inout [UInt8]) throws {
        var at = block.startIndex
        let end = block.endIndex
        func length(_ start: Int) throws -> Int {
            var total = start
            guard start == 15 else { return total }
            while true {
                guard at < end else { throw DecodeError.truncated }
                let byte = Int(block[at])
                at += 1
                total += byte
                if byte != 255 { return total }
            }
        }
        while at < end {
            let token = Int(block[at])
            at += 1
            let literals = try length(token >> 4)
            guard at + literals <= end else { throw DecodeError.truncated }
            out.append(contentsOf: block[at ..< at + literals])
            at += literals
            if at == end { break }
            guard at + 2 <= end else { throw DecodeError.truncated }
            let offset = Int(block[at]) | Int(block[at + 1]) << 8
            at += 2
            let count = try length(token & 15) + 4
            guard offset > 0, offset <= out.count else { throw DecodeError.corrupt }
            let from = out.count - offset
            for k in 0 ..< count { out.append(out[from + k]) }
        }
    }

    // MARK: - xxHash32

    static func xxh32(_ input: [UInt8], seed: UInt32 = 0) -> UInt32 {
        let p1: UInt32 = 2_654_435_761, p2: UInt32 = 2_246_822_519, p3: UInt32 = 3_266_489_917
        let p4: UInt32 = 668_265_263, p5: UInt32 = 374_761_393
        func rotl(_ x: UInt32, _ r: UInt32) -> UInt32 { (x << r) | (x >> (32 - r)) }
        func word(_ i: Int) -> UInt32 {
            UInt32(input[i]) | UInt32(input[i + 1]) << 8 | UInt32(input[i + 2]) << 16 | UInt32(input[i + 3]) << 24
        }
        var at = 0
        var h: UInt32
        if input.count >= 16 {
            var v = [seed &+ p1 &+ p2, seed &+ p2, seed, seed &- p1]
            while at + 16 <= input.count {
                for k in 0 ..< 4 {
                    v[k] = rotl(v[k] &+ word(at) &* p2, 13) &* p1
                    at += 4
                }
            }
            h = rotl(v[0], 1) &+ rotl(v[1], 7) &+ rotl(v[2], 12) &+ rotl(v[3], 18)
        } else {
            h = seed &+ p5
        }
        h = h &+ UInt32(truncatingIfNeeded: input.count)
        while at + 4 <= input.count {
            h = rotl(h &+ word(at) &* p3, 17) &* p4
            at += 4
        }
        while at < input.count {
            h = rotl(h &+ UInt32(input[at]) &* p5, 11) &* p1
            at += 1
        }
        h ^= h >> 15
        h = h &* p2
        h ^= h >> 13
        h = h &* p3
        h ^= h >> 16
        return h
    }

    private static func appendLE32(_ data: inout Data, _ value: UInt32) {
        for shift in stride(from: 0, to: 32, by: 8) { data.append(UInt8((value >> UInt32(shift)) & 0xFF)) }
    }
}
