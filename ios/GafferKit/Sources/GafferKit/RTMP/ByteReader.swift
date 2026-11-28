import Foundation

/// Why bytes from the network were rejected. Every parser in this folder throws these instead of trapping.
public enum RTMPError: Error, Equatable, Sendable, LocalizedError {
    case truncated(String)
    case invalid(String)
    case tooLarge(String)
    case unsupported(String)
    case timeout(String)

    public var errorDescription: String? {
        switch self {
        case let .truncated(what): return "Cut-off data (\(what))."
        case let .invalid(what): return "Not valid RTMP (\(what))."
        case let .tooLarge(what): return "Too large (\(what))."
        case let .unsupported(what): return what
        case let .timeout(what): return "Timed out (\(what))."
        }
    }
}

/// Bounds-checked big-endian reader over untrusted bytes.
struct ByteReader {
    private let bytes: [UInt8]
    private(set) var offset: Int
    private let end: Int

    init(_ bytes: [UInt8], from start: Int = 0, to end: Int? = nil) {
        self.bytes = bytes
        let e = min(end ?? bytes.count, bytes.count)
        self.end = max(0, e)
        self.offset = min(max(0, start), self.end)
    }

    init<S: Sequence>(sequence: S) where S.Element == UInt8 {
        self.init(Array(sequence))
    }

    var remaining: Int { end - offset }
    var isAtEnd: Bool { offset >= end }

    private mutating func need(_ n: Int, _ what: String) throws {
        guard n >= 0, remaining >= n else { throw RTMPError.truncated(what) }
    }

    mutating func u8(_ what: String = "byte") throws -> UInt8 {
        try need(1, what)
        let v = bytes[offset]
        offset += 1
        return v
    }

    mutating func u16(_ what: String = "u16") throws -> UInt16 {
        try need(2, what)
        let v = UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
        offset += 2
        return v
    }

    mutating func u24(_ what: String = "u24") throws -> UInt32 {
        try need(3, what)
        let v = UInt32(bytes[offset]) << 16 | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2])
        offset += 3
        return v
    }

    mutating func u32(_ what: String = "u32") throws -> UInt32 {
        try need(4, what)
        var v: UInt32 = 0
        for i in 0..<4 { v = v << 8 | UInt32(bytes[offset + i]) }
        offset += 4
        return v
    }

    mutating func u32le(_ what: String = "u32le") throws -> UInt32 {
        try need(4, what)
        var v: UInt32 = 0
        for i in (0..<4).reversed() { v = v << 8 | UInt32(bytes[offset + i]) }
        offset += 4
        return v
    }

    mutating func f64(_ what: String = "f64") throws -> Double {
        try need(8, what)
        var v: UInt64 = 0
        for i in 0..<8 { v = v << 8 | UInt64(bytes[offset + i]) }
        offset += 8
        return Double(bitPattern: v)
    }

    mutating func take(_ n: Int, _ what: String = "bytes") throws -> [UInt8] {
        try need(n, what)
        let out = Array(bytes[offset..<(offset + n)])
        offset += n
        return out
    }

    mutating func skip(_ n: Int, _ what: String = "bytes") throws {
        try need(n, what)
        offset += n
    }

    mutating func rest() -> [UInt8] {
        let out = Array(bytes[offset..<end])
        offset = end
        return out
    }
}

/// Big-endian writer.
struct ByteWriter {
    private(set) var bytes: [UInt8] = []

    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u16(_ v: UInt16) { bytes.append(UInt8(v >> 8)); bytes.append(UInt8(v & 0xFF)) }
    mutating func u24(_ v: UInt32) {
        bytes.append(UInt8((v >> 16) & 0xFF)); bytes.append(UInt8((v >> 8) & 0xFF)); bytes.append(UInt8(v & 0xFF))
    }
    mutating func u32(_ v: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8((v >> UInt32(shift)) & 0xFF)) }
    }
    mutating func u32le(_ v: UInt32) {
        for shift in stride(from: 0, through: 24, by: 8) { bytes.append(UInt8((v >> UInt32(shift)) & 0xFF)) }
    }
    mutating func f64(_ v: Double) {
        let b = v.bitPattern
        for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8((b >> UInt64(shift)) & 0xFF)) }
    }
    mutating func append<S: Sequence>(_ s: S) where S.Element == UInt8 { bytes.append(contentsOf: s) }
}
