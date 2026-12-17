import Foundation

/// A CBOR item (RFC 8949), as far as Halo's MCUmgr SMP needs it: the subset
/// brilliant_sdk's `_smp.py` encodes and decodes. Maps keep their order.
public indirect enum CBOR: Equatable, Sendable {
    case unsigned(UInt64)
    /// The value itself, below zero.
    case negative(Int64)
    case bytes(Data)
    case text(String)
    case array([CBOR])
    case map([Pair])
    case bool(Bool)
    case null

    public struct Pair: Equatable, Sendable {
        public var key: CBOR
        public var value: CBOR
        public init(_ key: CBOR, _ value: CBOR) {
            self.key = key
            self.value = value
        }
    }

    public enum DecodeError: Error, Equatable {
        case truncated
        case unsupported(String)
        case unexpectedBreak
    }

    /// A map's value for a text key.
    public subscript(key: String) -> CBOR? {
        guard case .map(let pairs) = self else { return nil }
        return pairs.first { $0.key == .text(key) }?.value
    }

    public var int: Int? {
        switch self {
        case .unsigned(let v): Int(exactly: v)
        case .negative(let v): Int(v)
        default: nil
        }
    }

    public var data: Data? { if case .bytes(let d) = self { d } else { nil } }
    public var boolValue: Bool? { if case .bool(let b) = self { b } else { nil } }
    public var arrayValue: [CBOR]? { if case .array(let a) = self { a } else { nil } }

    // MARK: Encoding

    /// Definite lengths, smallest form, as `_smp.cbor_encode`.
    public func encoded() -> Data {
        var out = Data()
        encode(into: &out)
        return out
    }

    private func encode(into out: inout Data) {
        switch self {
        case .unsigned(let v): Self.head(0, v, &out)
        case .negative(let v): Self.head(1, UInt64(-1 - v), &out)
        case .bytes(let d):
            Self.head(2, UInt64(d.count), &out)
            out.append(d)
        case .text(let s):
            let d = Data(s.utf8)
            Self.head(3, UInt64(d.count), &out)
            out.append(d)
        case .array(let items):
            Self.head(4, UInt64(items.count), &out)
            for item in items { item.encode(into: &out) }
        case .map(let pairs):
            Self.head(5, UInt64(pairs.count), &out)
            for pair in pairs {
                pair.key.encode(into: &out)
                pair.value.encode(into: &out)
            }
        case .bool(let b): out.append(b ? 0xF5 : 0xF4)
        case .null: out.append(0xF6)
        }
    }

    private static func head(_ major: UInt8, _ value: UInt64, _ out: inout Data) {
        let m = major << 5
        switch value {
        case ..<24: out.append(m | UInt8(value))
        case ..<0x100: out.append(contentsOf: [m | 24, UInt8(value)])
        case ..<0x10000: out.append(contentsOf: [m | 25, UInt8(value >> 8), UInt8(value & 0xFF)])
        case ..<0x1_0000_0000: out.append(m | 26); out.append(contentsOf: (0 ..< 4).reversed().map { UInt8(value >> ($0 * 8) & 0xFF) })
        default: out.append(m | 27); out.append(contentsOf: (0 ..< 8).reversed().map { UInt8(value >> ($0 * 8) & 0xFF) })
        }
    }

    // MARK: Decoding

    /// One item, definite or indefinite lengths, as `_smp.cbor_decode`.
    public static func decode(_ data: Data) throws -> CBOR {
        var reader = Reader(bytes: [UInt8](data))
        guard let item = try reader.item() else { throw DecodeError.unexpectedBreak }
        return item
    }

    private struct Reader {
        let bytes: [UInt8]
        var at = 0

        mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
            guard at + count <= bytes.count else { throw DecodeError.truncated }
            defer { at += count }
            return bytes[at ..< at + count]
        }

        mutating func length(_ additional: UInt8) throws -> UInt64 {
            switch additional {
            case ..<24: return UInt64(additional)
            case 24: return UInt64(try take(1).first!)
            case 25: return try take(2).reduce(0) { $0 << 8 | UInt64($1) }
            case 26: return try take(4).reduce(0) { $0 << 8 | UInt64($1) }
            case 27: return try take(8).reduce(0) { $0 << 8 | UInt64($1) }
            default: throw DecodeError.unsupported("length \(additional)")
            }
        }

        /// Nil is a break.
        mutating func item() throws -> CBOR? {
            let initial = try take(1).first!
            let major = initial >> 5, additional = initial & 31
            if major == 7 {
                switch additional {
                case 20: return .bool(false)
                case 21: return .bool(true)
                case 22: return .null
                case 31: return nil
                default: throw DecodeError.unsupported("simple value \(additional)")
                }
            }
            if additional == 31 { return try indefinite(major) }
            let n = try length(additional)
            switch major {
            case 0: return .unsigned(n)
            case 1:
                guard n < UInt64(Int64.max) else { throw DecodeError.unsupported("negative \(n)") }
                return .negative(-1 - Int64(n))
            case 2: return .bytes(Data(try take(Int(n))))
            case 3: return .text(String(decoding: try take(Int(n)), as: UTF8.self))
            case 4: return .array(try (0 ..< n).map { _ in try required() })
            case 5: return .map(try (0 ..< n).map { _ in CBOR.Pair(try required(), try required()) })
            default: throw DecodeError.unsupported("major type \(major)")
            }
        }

        mutating func required() throws -> CBOR {
            guard let item = try item() else { throw DecodeError.unexpectedBreak }
            return item
        }

        mutating func indefinite(_ major: UInt8) throws -> CBOR {
            switch major {
            case 2:
                var out = Data()
                while let part = try item() { out.append(part.data ?? Data()) }
                return .bytes(out)
            case 3:
                var out = ""
                while let part = try item() { if case .text(let s) = part { out += s } }
                return .text(out)
            case 4:
                var items: [CBOR] = []
                while let item = try item() { items.append(item) }
                return .array(items)
            case 5:
                var pairs: [CBOR.Pair] = []
                while let key = try item() { pairs.append(CBOR.Pair(key, try required())) }
                return .map(pairs)
            default: throw DecodeError.unsupported("indefinite major type \(major)")
            }
        }
    }
}

extension CBOR: ExpressibleByIntegerLiteral, ExpressibleByStringLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    public init(integerLiteral value: Int) { self = value < 0 ? .negative(Int64(value)) : .unsigned(UInt64(value)) }
    public init(stringLiteral value: String) { self = .text(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: CBOR...) { self = .array(elements) }
    /// In the order written.
    public init(dictionaryLiteral elements: (String, CBOR)...) { self = .map(elements.map { Pair(.text($0.0), $0.1) }) }
    public init(nilLiteral: ()) { self = .null }
    public init(_ value: Int) { self.init(integerLiteral: value) }
}
