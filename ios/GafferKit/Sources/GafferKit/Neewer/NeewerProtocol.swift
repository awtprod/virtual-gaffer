import Foundation

// Neewer BLE command encoding. Byte layouts verified against keefo/NeewerLite (MIT) and
// taburineagle/NeewerLite-Python (MIT); see THIRD_PARTY_NOTICES.

public enum NeewerGATT {
    public static let service = "69400001-B5A3-F393-E0A9-E50E24DCCA99"
    public static let writeCharacteristic = "69400002-B5A3-F393-E0A9-E50E24DCCA99"
    public static let notifyCharacteristic = "69400003-B5A3-F393-E0A9-E50E24DCCA99"
}

/// How a light expects its CCT command.
public enum CCTVariant: String, Codable, Sendable, CaseIterable {
    /// `78 87 02 BRI CCT CS`
    case classic3
    /// `78 87 05 BRI CCT GM+50 00 00 CS` (GM byte is 0x32 = neutral for lights without GM)
    case classic5
    /// CCT-only lights: `78 82 01 BRI CS` then `78 83 01 CCT CS`
    case cctOnly
    /// MAC-in-every-command: `78 90 0B MAC 87 BRI CCT GM+50 04 CS`
    case infinity

    public var label: String {
        switch self {
        case .classic3: return "Classic (78 87 02)"
        case .classic5: return "Classic + GM (78 87 05)"
        case .cctOnly: return "CCT-only (78 82/83)"
        case .infinity: return "Infinity (MAC)"
        }
    }

    public var needsMAC: Bool { self == .infinity }
}

/// How power and HSI frames are built.
public enum FrameVariant: String, Codable, Sendable, CaseIterable {
    case classic
    case infinity

    public var label: String { self == .classic ? "Classic" : "Infinity (MAC)" }
}

/// How the GM byte of the 5-byte classic CCT frame is encoded.
public enum GMEncoding: String, Codable, Sendable, CaseIterable {
    /// gm + 50 (0…100, 50 = neutral). NeewerLite type 22 (CB60 RGB).
    case offset50
    /// Two's-complement signed byte (-50…50, 0 = neutral). NeewerLite type 49 (CB100C) — unverified on hardware.
    case signed

    public var label: String { self == .offset50 ? "GM + 50" : "Signed byte" }
}

public struct MACAddress: Codable, Sendable, Equatable, Hashable, CustomStringConvertible {
    public let bytes: [UInt8]

    public init?(bytes: [UInt8]) {
        guard bytes.count == 6 else { return nil }
        self.bytes = bytes
    }

    /// Accepts `AA:BB:CC:DD:EE:FF`, `aa-bb-…`, `AABBCCDDEEFF`, with spaces tolerated.
    public init?(string: String) {
        let hex = string.uppercased().filter { $0.isHexDigit }
        let separators = string.filter { !$0.isHexDigit && !$0.isWhitespace && $0 != ":" && $0 != "-" }
        guard hex.count == 12, separators.isEmpty else { return nil }
        var out: [UInt8] = []
        var idx = hex.startIndex
        for _ in 0..<6 {
            let next = hex.index(idx, offsetBy: 2)
            guard let b = UInt8(hex[idx..<next], radix: 16) else { return nil }
            out.append(b)
            idx = next
        }
        self.bytes = out
    }

    public var description: String { bytes.map { String(format: "%02X", $0) }.joined(separator: ":") }
}

public enum NeewerEncodingError: Error, Equatable, Sendable, LocalizedError {
    case macRequired
    case hsiUnsupported

    public var errorDescription: String? {
        switch self {
        case .macRequired:
            return "This light uses the Infinity protocol, which needs its Bluetooth MAC address. Enter it under Lights → this light → MAC (it is printed on the light or shown in the Neewer app), or switch the protocol variant."
        case .hsiUnsupported:
            return "This light has no RGB, so it can't do HSI colour. Use CCT, or change its model if it really is an RGB light."
        }
    }
}

public enum CommandKind: String, Sendable, Hashable, CaseIterable {
    case power, cct, brightness, cctOnlyTemperature, hsi, status
}

public struct NeewerCommand: Sendable, Equatable {
    public var kind: CommandKind
    public var bytes: [UInt8]

    public init(kind: CommandKind, bytes: [UInt8]) {
        self.kind = kind
        self.bytes = bytes
    }

    public var hex: String { NeewerFrame.hex(bytes) }
}

public enum NeewerFrame {
    public static let prefix: UInt8 = 0x78

    public static func checksum<S: Sequence>(_ bytes: S) -> UInt8 where S.Element == UInt8 {
        UInt8(truncatingIfNeeded: bytes.reduce(0) { $0 + Int($1) })
    }

    /// `78 TAG LEN payload… CS`
    public static func classic(tag: UInt8, _ payload: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [prefix, tag, UInt8(payload.count)]
        out += payload
        out.append(checksum(out))
        return out
    }

    /// `78 TAG LEN MAC[6] SUBTAG payload… CS`, LEN = 6 + 1 + payload.
    public static func infinity(tag: UInt8, mac: MACAddress, subTag: UInt8, _ payload: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [prefix, tag, UInt8(6 + 1 + payload.count)]
        out += mac.bytes
        out.append(subTag)
        out += payload
        out.append(checksum(out))
        return out
    }

    public static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    // MARK: Commands

    public static func power(_ on: Bool, variant: FrameVariant = .classic, mac: MACAddress? = nil) throws -> [UInt8] {
        switch variant {
        case .classic:
            return classic(tag: 0x81, [on ? 0x01 : 0x02])
        case .infinity:
            guard let mac else { throw NeewerEncodingError.macRequired }
            return infinity(tag: 0x8D, mac: mac, subTag: 0x81, [on ? 0x01 : 0x02])
        }
    }

    /// Status request; the light answers on the notify characteristic with `78 02 01 state CS`.
    public static let statusRequest: [UInt8] = classic(tag: 0x85, [])

    public enum PowerState: Equatable, Sendable {
        case on, standby
    }

    /// Parses a status notification. Returns nil for anything else (bad checksum, other tags).
    public static func parseStatus(_ bytes: [UInt8]) -> PowerState? {
        guard bytes.count == 5, bytes[0] == prefix, bytes[1] == 0x02, bytes[2] == 0x01,
              checksum(bytes.prefix(4)) == bytes[4] else { return nil }
        switch bytes[3] {
        case 0x01: return .on
        case 0x02: return .standby
        default: return nil
        }
    }

    /// Brightness 0…100, Kelvin, GM -50…50. Values must already be clamped (see `NeewerEncoder`).
    public static func cct(brightness: Int, kelvin: Int, gm: Int = 0, variant: CCTVariant,
                           gmEncoding: GMEncoding = .offset50, mac: MACAddress? = nil) throws -> [NeewerCommand] {
        let bri = UInt8(clamping: brightness)
        let cct = UInt8(clamping: Int((Double(kelvin) / 100).rounded()))
        let gmByte: UInt8
        switch gmEncoding {
        case .offset50: gmByte = UInt8(clamping: gm + 50)
        case .signed: gmByte = UInt8(bitPattern: Int8(clamping: gm))
        }
        switch variant {
        case .classic3:
            return [NeewerCommand(kind: .cct, bytes: classic(tag: 0x87, [bri, cct]))]
        case .classic5:
            return [NeewerCommand(kind: .cct, bytes: classic(tag: 0x87, [bri, cct, gmByte, 0x00, 0x00]))]
        case .cctOnly:
            return [NeewerCommand(kind: .brightness, bytes: classic(tag: 0x82, [bri])),
                    NeewerCommand(kind: .cctOnlyTemperature, bytes: classic(tag: 0x83, [cct]))]
        case .infinity:
            guard let mac else { throw NeewerEncodingError.macRequired }
            // Infinity frames always use gm+50.
            let g = UInt8(clamping: gm + 50)
            return [NeewerCommand(kind: .cct, bytes: infinity(tag: 0x90, mac: mac, subTag: 0x87, [bri, cct, g, 0x04]))]
        }
    }

    /// Hue 0…360, saturation 0…100, brightness 0…100.
    public static func hsi(hue: Int, saturation: Int, brightness: Int, variant: FrameVariant = .classic, mac: MACAddress? = nil) throws -> [UInt8] {
        let h = UInt16(clamping: hue)
        let lo = UInt8(h & 0xFF), hi = UInt8(h >> 8)
        let sat = UInt8(clamping: saturation), bri = UInt8(clamping: brightness)
        switch variant {
        case .classic:
            return classic(tag: 0x86, [lo, hi, sat, bri])
        case .infinity:
            guard let mac else { throw NeewerEncodingError.macRequired }
            return infinity(tag: 0x8F, mac: mac, subTag: 0x86, [lo, hi, sat, bri, 0x00])
        }
    }
}
