import Foundation

public struct AMF0Property: Equatable, Sendable {
    public var key: String
    public var value: AMF0Value

    public init(_ key: String, _ value: AMF0Value) {
        self.key = key
        self.value = value
    }
}

/// AMF0 values (the subset publishers send in commands and metadata).
public indirect enum AMF0Value: Equatable, Sendable {
    case number(Double)
    case boolean(Bool)
    case string(String)
    case object([AMF0Property])
    case null
    case undefined
    case ecmaArray([AMF0Property])
    case strictArray([AMF0Value])
    case date(Double)

    public var stringValue: String? {
        if case let .string(s) = self { return s }
        return nil
    }

    public var numberValue: Double? {
        if case let .number(n) = self { return n }
        return nil
    }

    /// Property lookup for objects and ECMA arrays.
    public subscript(key: String) -> AMF0Value? {
        switch self {
        case let .object(props), let .ecmaArray(props): return props.first { $0.key == key }?.value
        default: return nil
        }
    }
}

public enum AMF0 {
    public static let maxDepth = 16
    public static let maxItems = 4096

    enum Marker: UInt8 {
        case number = 0x00, boolean = 0x01, string = 0x02, object = 0x03, movieclip = 0x04, null = 0x05, undefined = 0x06,
             reference = 0x07, ecmaArray = 0x08, objectEnd = 0x09, strictArray = 0x0A, date = 0x0B, longString = 0x0C,
             unsupported = 0x0D, recordset = 0x0E, xmlDocument = 0x0F, typedObject = 0x10, avmplus = 0x11
    }

    /// Decodes consecutive values until the bytes run out (a command message body).
    public static func decodeAll(_ bytes: [UInt8]) throws -> [AMF0Value] {
        var r = ByteReader(bytes)
        var out: [AMF0Value] = []
        while !r.isAtEnd {
            guard out.count < maxItems else { throw RTMPError.tooLarge("more than \(maxItems) AMF0 values") }
            out.append(try decode(&r, depth: 0))
        }
        return out
    }

    static func decode(_ r: inout ByteReader, depth: Int) throws -> AMF0Value {
        guard depth <= maxDepth else { throw RTMPError.invalid("AMF0 nested deeper than \(maxDepth)") }
        let raw = try r.u8("AMF0 marker")
        guard let marker = Marker(rawValue: raw) else { throw RTMPError.invalid("AMF0 marker 0x\(String(raw, radix: 16))") }
        switch marker {
        case .number: return .number(try r.f64("AMF0 number"))
        case .boolean: return .boolean(try r.u8("AMF0 boolean") != 0)
        case .string: return .string(try shortString(&r))
        case .longString, .xmlDocument:
            let n = Int(try r.u32("AMF0 long string length"))
            return .string(String(decoding: try r.take(n, "AMF0 long string"), as: UTF8.self))
        case .object: return .object(try properties(&r, depth: depth))
        case .typedObject:
            _ = try shortString(&r) // class name
            return .object(try properties(&r, depth: depth))
        case .ecmaArray:
            _ = try r.u32("AMF0 ECMA array count") // advisory only; the terminator ends it
            return .ecmaArray(try properties(&r, depth: depth))
        case .strictArray:
            let n = Int(try r.u32("AMF0 strict array count"))
            guard n <= maxItems else { throw RTMPError.tooLarge("AMF0 array of \(n)") }
            var items: [AMF0Value] = []
            for _ in 0..<n { items.append(try decode(&r, depth: depth + 1)) }
            return .strictArray(items)
        case .date:
            let ms = try r.f64("AMF0 date")
            _ = try r.u16("AMF0 date timezone")
            return .date(ms)
        case .null: return .null
        case .undefined, .unsupported: return .undefined
        case .objectEnd: throw RTMPError.invalid("AMF0 object end outside an object")
        case .movieclip, .reference, .recordset, .avmplus:
            throw RTMPError.unsupported("AMF0 marker 0x\(String(raw, radix: 16)) is not supported")
        }
    }

    private static func shortString(_ r: inout ByteReader) throws -> String {
        let n = Int(try r.u16("AMF0 string length"))
        return String(decoding: try r.take(n, "AMF0 string"), as: UTF8.self)
    }

    private static func properties(_ r: inout ByteReader, depth: Int) throws -> [AMF0Property] {
        var props: [AMF0Property] = []
        while true {
            let key = try shortString(&r)
            if key.isEmpty {
                let end = try r.u8("AMF0 object end")
                guard end == Marker.objectEnd.rawValue else { throw RTMPError.invalid("AMF0 empty key without object end") }
                return props
            }
            guard props.count < maxItems else { throw RTMPError.tooLarge("AMF0 object with more than \(maxItems) keys") }
            props.append(AMF0Property(key, try decode(&r, depth: depth + 1)))
        }
    }

    // MARK: Encode

    public static func encode(_ values: [AMF0Value]) -> [UInt8] {
        var w = ByteWriter()
        for v in values { encode(v, into: &w) }
        return w.bytes
    }

    static func encode(_ v: AMF0Value, into w: inout ByteWriter) {
        switch v {
        case let .number(n):
            w.u8(Marker.number.rawValue); w.f64(n)
        case let .boolean(b):
            w.u8(Marker.boolean.rawValue); w.u8(b ? 1 : 0)
        case let .string(s):
            let utf8 = Array(s.utf8)
            if utf8.count <= 0xFFFF {
                w.u8(Marker.string.rawValue); w.u16(UInt16(utf8.count))
            } else {
                w.u8(Marker.longString.rawValue); w.u32(UInt32(clamping: utf8.count))
            }
            w.append(utf8)
        case let .object(props):
            w.u8(Marker.object.rawValue)
            encodeProps(props, into: &w)
        case .null:
            w.u8(Marker.null.rawValue)
        case .undefined:
            w.u8(Marker.undefined.rawValue)
        case let .ecmaArray(props):
            w.u8(Marker.ecmaArray.rawValue); w.u32(UInt32(clamping: props.count))
            encodeProps(props, into: &w)
        case let .strictArray(items):
            w.u8(Marker.strictArray.rawValue); w.u32(UInt32(clamping: items.count))
            for i in items { encode(i, into: &w) }
        case let .date(ms):
            w.u8(Marker.date.rawValue); w.f64(ms); w.u16(0)
        }
    }

    private static func encodeProps(_ props: [AMF0Property], into w: inout ByteWriter) {
        for p in props {
            let k = Array(p.key.utf8.prefix(0xFFFF))
            w.u16(UInt16(k.count)); w.append(k)
            encode(p.value, into: &w)
        }
        w.u16(0); w.u8(Marker.objectEnd.rawValue)
    }
}
