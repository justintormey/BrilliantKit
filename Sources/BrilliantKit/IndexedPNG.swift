import Foundation

/// A palette (colour type 3) PNG read as it is stored: one palette index per
/// pixel and the PLTE colours, the way Pillow opens it in mode "P".
/// ImageIO would turn it into RGB, losing the indices `TxSprite` sends.
struct IndexedPNG {
    enum ReadError: Error { case notPNG, notIndexed, interlaced, corrupt }

    let width: Int
    let height: Int
    let bitDepth: Int
    /// The PLTE colours, RGB, 3 bytes each.
    let palette: Data
    /// One index per pixel, rows top to bottom.
    let indices: [UInt8]

    init(_ data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count > 8, bytes[0 ..< 8].elementsEqual([137, 80, 78, 71, 13, 10, 26, 10]) else {
            throw ReadError.notPNG
        }
        var at = 8
        var header: [UInt8] = []
        var palette = Data()
        var compressed = Data()
        while at + 8 <= bytes.count {
            let length = Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
            let type = String(decoding: bytes[at + 4 ..< at + 8], as: UTF8.self)
            let body = at + 8
            guard body + length + 4 <= bytes.count else { throw ReadError.corrupt }
            switch type {
            case "IHDR": header = Array(bytes[body ..< body + length])
            case "PLTE": palette = Data(bytes[body ..< body + length])
            case "IDAT": compressed.append(contentsOf: bytes[body ..< body + length])
            default: break
            }
            at = body + length + 4
            if type == "IEND" { break }
        }
        guard header.count == 13 else { throw ReadError.corrupt }
        let width = Int(header[0]) << 24 | Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
        let height = Int(header[4]) << 24 | Int(header[5]) << 16 | Int(header[6]) << 8 | Int(header[7])
        let depth = Int(header[8])
        guard header[9] == 3 else { throw ReadError.notIndexed }
        guard header[12] == 0 else { throw ReadError.interlaced }
        guard [1, 2, 4, 8].contains(depth), width > 0, height > 0, compressed.count > 2 else { throw ReadError.corrupt }
        // IDAT is zlib: a 2-byte header, raw deflate (what Foundation calls .zlib), then a 4-byte checksum.
        guard let raw = try? (Data(compressed.dropFirst(2).dropLast(4)) as NSData).decompressed(using: .zlib) as Data else {
            throw ReadError.corrupt
        }
        let stride = (width * depth + 7) / 8
        let rows = [UInt8](raw)
        guard rows.count >= (stride + 1) * height else { throw ReadError.corrupt }
        var previous = [UInt8](repeating: 0, count: stride)
        var indices = [UInt8]()
        indices.reserveCapacity(width * height)
        for y in 0 ..< height {
            let start = y * (stride + 1)
            let filter = rows[start]
            var line = Array(rows[start + 1 ... start + stride])
            for x in 0 ..< stride {
                let left = x > 0 ? Int(line[x - 1]) : 0
                let up = Int(previous[x])
                let corner = x > 0 ? Int(previous[x - 1]) : 0
                let add: Int
                switch filter {
                case 0: add = 0
                case 1: add = left
                case 2: add = up
                case 3: add = (left + up) / 2
                case 4:
                    let p = left + up - corner
                    let pa = abs(p - left), pb = abs(p - up), pc = abs(p - corner)
                    add = pa <= pb && pa <= pc ? left : (pb <= pc ? up : corner)
                default: throw ReadError.corrupt
                }
                line[x] = UInt8((Int(line[x]) + add) & 0xFF)
            }
            previous = line
            let perByte = 8 / depth
            let mask = (1 << depth) - 1
            for x in 0 ..< width {
                if depth == 8 {
                    indices.append(line[x])
                } else {
                    let byte = Int(line[x / perByte])
                    let shift = 8 - depth * (x % perByte + 1)
                    indices.append(UInt8((byte >> shift) & mask))
                }
            }
        }
        self.width = width
        self.height = height
        self.bitDepth = depth
        self.palette = palette
        self.indices = indices
    }
}
