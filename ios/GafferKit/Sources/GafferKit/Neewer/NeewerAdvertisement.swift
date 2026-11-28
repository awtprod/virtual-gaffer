import Foundation

/// Raw advertisement captured during a scan, kept for the diagnostics screen (iOS hides the MAC;
/// we look for it in here on real hardware).
public struct AdvertisementSnapshot: Codable, Sendable, Equatable {
    public var localName: String?
    public var peripheralName: String?
    public var manufacturerData: Data?
    /// Service UUID string → data.
    public var serviceData: [String: Data]
    public var serviceUUIDs: [String]
    public var txPower: Int?
    public var isConnectable: Bool?
    public var rssi: Int
    public var capturedAt: Date

    public init(localName: String?, peripheralName: String?, manufacturerData: Data?, serviceData: [String: Data],
                serviceUUIDs: [String], txPower: Int?, isConnectable: Bool?, rssi: Int, capturedAt: Date) {
        self.localName = localName
        self.peripheralName = peripheralName
        self.manufacturerData = manufacturerData
        self.serviceData = serviceData
        self.serviceUUIDs = serviceUUIDs
        self.txPower = txPower
        self.isConnectable = isConnectable
        self.rssi = rssi
        self.capturedAt = capturedAt
    }

    /// Best name to show/parse.
    public var name: String? { localName ?? peripheralName }

    /// Every candidate MAC found in the manufacturer data. These are GUESSES: nothing documents
    /// that Neewer puts the address there. Bytes 0–1 are the company id; the six bytes after it
    /// are offered as-is and reversed (BLE stacks often store addresses little-endian).
    public var macGuesses: [MACAddress] {
        MACGuess.candidates(manufacturerData: manufacturerData)
    }
}

public enum MACGuess {
    public static func candidates(manufacturerData: Data?) -> [MACAddress] {
        guard let data = manufacturerData, data.count >= 8 else { return [] }
        let bytes = [UInt8](data)
        let window = Array(bytes[2..<8])
        var out: [MACAddress] = []
        for candidate in [window, Array(window.reversed())] where plausible(candidate) {
            if let mac = MACAddress(bytes: candidate), !out.contains(mac) {
                out.append(mac)
            }
        }
        return out
    }

    /// Not all-zero / all-FF, and not a multicast address.
    static func plausible(_ b: [UInt8]) -> Bool {
        guard b.count == 6 else { return false }
        if b.allSatisfy({ $0 == 0 }) || b.allSatisfy({ $0 == 0xFF }) { return false }
        return b[0] & 0x01 == 0
    }
}

public extension Data {
    var hexSpaced: String { map { String(format: "%02X", $0) }.joined(separator: " ") }
}
