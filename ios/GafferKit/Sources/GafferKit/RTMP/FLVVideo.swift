import Foundation

/// AVCDecoderConfigurationRecord (ISO 14496-15 §5.2.4.1), the "AVC sequence header".
public struct AVCDecoderConfig: Equatable, Sendable {
    public var profile: UInt8
    public var compatibility: UInt8
    public var level: UInt8
    /// Bytes in each NALU length prefix (1, 2 or 4).
    public var naluLengthSize: Int
    public var sps: [[UInt8]]
    public var pps: [[UInt8]]

    public init(profile: UInt8, compatibility: UInt8, level: UInt8, naluLengthSize: Int, sps: [[UInt8]], pps: [[UInt8]]) {
        self.profile = profile
        self.compatibility = compatibility
        self.level = level
        self.naluLengthSize = naluLengthSize
        self.sps = sps
        self.pps = pps
    }

    public static func parse(_ bytes: [UInt8]) throws -> AVCDecoderConfig {
        var r = ByteReader(bytes)
        let version = try r.u8("AVC config version")
        guard version == 1 else { throw RTMPError.invalid("AVC config version \(version)") }
        let profile = try r.u8("AVC profile")
        let compat = try r.u8("AVC compatibility")
        let level = try r.u8("AVC level")
        let lengthSize = Int(try r.u8("AVC length size") & 0x03) + 1
        guard lengthSize != 3 else { throw RTMPError.invalid("NALU length size 3") }
        let spsCount = Int(try r.u8("SPS count") & 0x1F)
        guard spsCount >= 1 else { throw RTMPError.invalid("no SPS in AVC config") }
        var sps: [[UInt8]] = []
        for _ in 0..<spsCount {
            let n = Int(try r.u16("SPS length"))
            guard n >= 4 else { throw RTMPError.invalid("SPS of \(n) bytes") }
            let unit = try r.take(n, "SPS")
            guard unit[0] & 0x1F == 7 else { throw RTMPError.invalid("SPS NALU type \(unit[0] & 0x1F)") }
            sps.append(unit)
        }
        let ppsCount = Int(try r.u8("PPS count"))
        guard ppsCount >= 1 else { throw RTMPError.invalid("no PPS in AVC config") }
        var pps: [[UInt8]] = []
        for _ in 0..<ppsCount {
            let n = Int(try r.u16("PPS length"))
            guard n >= 1 else { throw RTMPError.invalid("empty PPS") }
            let unit = try r.take(n, "PPS")
            guard unit[0] & 0x1F == 8 else { throw RTMPError.invalid("PPS NALU type \(unit[0] & 0x1F)") }
            pps.append(unit)
        }
        // Trailing high-profile extension bytes (chroma format, bit depth, SPS ext) are ignored.
        return AVCDecoderConfig(profile: profile, compatibility: compat, level: level, naluLengthSize: lengthSize, sps: sps, pps: pps)
    }

    public func serialized() -> [UInt8] {
        var w = ByteWriter()
        w.u8(1); w.u8(profile); w.u8(compatibility); w.u8(level)
        w.u8(0xFC | UInt8(naluLengthSize - 1))
        w.u8(0xE0 | UInt8(sps.count & 0x1F))
        for s in sps { w.u16(UInt16(s.count)); w.append(s) }
        w.u8(UInt8(pps.count & 0xFF))
        for p in pps { w.u16(UInt16(p.count)); w.append(p) }
        return w.bytes
    }

    /// "High 4.1" etc.
    public var profileName: String {
        let name: String
        switch profile {
        case 66: name = "Baseline"
        case 77: name = "Main"
        case 88: name = "Extended"
        case 100: name = "High"
        case 110: name = "High 10"
        case 122: name = "High 4:2:2"
        case 244: name = "High 4:4:4"
        default: name = "Profile \(profile)"
        }
        return "\(name) \(level / 10).\(level % 10)"
    }
}

/// One FLV video tag body (RTMP message type 9).
public enum FLVVideoPacket: Equatable, Sendable {
    case avcConfig(AVCDecoderConfig)
    /// AVCC: length-prefixed NAL units. `compositionTime` is pts − dts in ms.
    case avcFrame(keyframe: Bool, compositionTime: Int32, data: [UInt8])
    case endOfSequence
    /// Video info/command frame (frame type 5): carries no picture.
    case info
    /// A codec this build doesn't decode. `description` is what to tell the user.
    case unsupported(description: String)

    static let avcCodecId: UInt8 = 7

    public static func parse(_ bytes: [UInt8]) throws -> FLVVideoPacket {
        var r = ByteReader(bytes)
        let b0 = try r.u8("video tag header")
        if b0 & 0x80 != 0 {
            // Enhanced RTMP (IsExHeader): packet type in the low nibble, then a FourCC.
            let fourcc = (try? r.take(4, "FourCC")).map { String(decoding: $0, as: UTF8.self) } ?? "?"
            let name: String
            switch fourcc {
            case "hvc1": name = "HEVC (H.265)"
            case "av01": name = "AV1"
            case "vp09": name = "VP9"
            case "avc1": name = "H.264 over enhanced RTMP"
            default: name = "codec \(fourcc)"
            }
            return .unsupported(description: "The camera is sending \(name). Set the camera's stream to H.264.")
        }
        let frameType = b0 >> 4
        let codec = b0 & 0x0F
        if frameType == 5 { return .info }
        guard codec == avcCodecId else {
            let name: String
            switch codec {
            case 2: name = "Sorenson H.263"
            case 4, 5: name = "VP6"
            case 12: name = "HEVC (H.265)"
            case 13: name = "AV1"
            default: name = "video codec \(codec)"
            }
            return .unsupported(description: "The camera is sending \(name). Set the camera's stream to H.264.")
        }
        let packetType = try r.u8("AVC packet type")
        let ctRaw = try r.u24("composition time")
        // Sign-extend 24 bits.
        let ct = Int32(bitPattern: ctRaw & 0x80_0000 != 0 ? ctRaw | 0xFF00_0000 : ctRaw)
        switch packetType {
        case 0: return .avcConfig(try AVCDecoderConfig.parse(r.rest()))
        case 1:
            let data = r.rest()
            guard !data.isEmpty else { throw RTMPError.truncated("empty AVC frame") }
            return .avcFrame(keyframe: frameType == 1, compositionTime: ct, data: data)
        case 2: return .endOfSequence
        default: throw RTMPError.invalid("AVC packet type \(packetType)")
        }
    }

    /// Checks AVCC framing: every length prefix fits, nothing left over. Returns the NALU count.
    public static func validateAVCC(_ data: [UInt8], lengthSize: Int) throws -> Int {
        guard [1, 2, 4].contains(lengthSize) else { throw RTMPError.invalid("NALU length size \(lengthSize)") }
        var r = ByteReader(data)
        var count = 0
        while !r.isAtEnd {
            var n = 0
            for _ in 0..<lengthSize { n = n << 8 | Int(try r.u8("NALU length")) }
            guard n > 0 else { throw RTMPError.invalid("zero-length NALU") }
            try r.skip(n, "NALU of \(n) bytes")
            count += 1
            guard count <= 1024 else { throw RTMPError.tooLarge("more than 1024 NALUs in a frame") }
        }
        guard count > 0 else { throw RTMPError.truncated("frame without NALUs") }
        return count
    }
}
