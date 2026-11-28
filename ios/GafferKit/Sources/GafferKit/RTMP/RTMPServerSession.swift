import Foundation

/// Server side of one RTMP publisher connection, as a pure byte-in/byte-out state machine (no sockets):
/// handshake C0/C1/C2 → chunk demux → the commands an encoder sends (`connect`, `releaseStream`,
/// `FCPublish`, `createStream`, `publish`, `FCUnpublish`/`deleteStream`) with the replies encoders wait
/// for, then FLV video messages. Audio and metadata are read safely and otherwise ignored.
public struct RTMPServerSession: Sendable {
    public enum Event: Equatable, Sendable {
        case handshakeDone
        case connect(app: String, tcUrl: String?)
        /// `accepted` false: wrong stream key (the publisher was told NetStream.Publish.BadName).
        case publish(streamName: String, accepted: Bool)
        case unpublish
        case metadata(width: Double?, height: Double?, frameRate: Double?, videoCodec: String?)
        case video(FLVVideoPacket, timestamp: UInt32)
        /// A video message that couldn't be parsed (the stream continues; the decoder waits for a keyframe).
        case badVideo(String)
        case audio(bytes: Int)
    }

    public struct Output: Equatable, Sendable {
        public var bytes: [UInt8] = []
        public var events: [Event] = []
        /// The session wants the connection closed (after sending `bytes`).
        public var close = false
    }

    enum HandshakeState: Sendable { case c0c1, c2, open }

    public static let handshakeSize = 1536
    public static let serverChunkSize = 4096
    public static let windowAckSize: UInt32 = 2_500_000

    /// nil = accept any stream key.
    public let streamKey: String?
    public private(set) var bytesReceived: UInt64 = 0
    public private(set) var publishing = false
    public private(set) var streamName: String?
    public private(set) var app: String?

    private var handshake: HandshakeState = .c0c1
    private var hsBuffer: [UInt8] = []
    private var s1: [UInt8] = []
    private var demuxer: RTMPChunkDemuxer
    private var muxer = RTMPChunkMuxer()
    private var peerWindow: UInt32 = RTMPServerSession.windowAckSize
    private var lastAck: UInt64 = 0

    public init(streamKey: String? = nil, limits: RTMPLimits = RTMPLimits()) {
        self.streamKey = streamKey
        demuxer = RTMPChunkDemuxer(limits: limits)
    }

    public var isHandshakeDone: Bool { handshake == .open }

    public mutating func receive(_ data: [UInt8]) throws -> Output {
        var out = Output()
        bytesReceived += UInt64(data.count)
        var rest = data
        if handshake != .open {
            rest = try handshakeStep(data, &out)
            if handshake != .open { return out }
        }
        if !rest.isEmpty {
            for m in try demuxer.push(rest) {
                try handle(m, &out)
                if out.close { return out }
            }
        }
        if bytesReceived - lastAck >= UInt64(peerWindow) {
            lastAck = bytesReceived
            var w = ByteWriter()
            w.u32(UInt32(truncatingIfNeeded: bytesReceived))
            send(&out, csid: 2, type: RTMPMessageType.acknowledgement, streamId: 0, w.bytes)
        }
        return out
    }

    // MARK: Handshake

    private mutating func handshakeStep(_ data: [UInt8], _ out: inout Output) throws -> [UInt8] {
        hsBuffer.append(contentsOf: data)
        if handshake == .c0c1 {
            guard let version = hsBuffer.first else { return [] }
            guard version == 3 else {
                throw RTMPError.unsupported(version == 6 ? "Encrypted RTMP (RTMPE) isn't supported; use plain rtmp://."
                                                          : "Not an RTMP publisher (first byte 0x\(String(version, radix: 16))).")
            }
            guard hsBuffer.count >= 1 + Self.handshakeSize else { return [] }
            let c1 = Array(hsBuffer[1..<(1 + Self.handshakeSize)])
            hsBuffer.removeFirst(1 + Self.handshakeSize)
            var rng = SystemRandomNumberGenerator()
            s1 = [0, 0, 0, 0, 0, 0, 0, 0] + (0..<(Self.handshakeSize - 8)).map { _ in UInt8.random(in: 0...255, using: &rng) }
            out.bytes.append(3)
            out.bytes.append(contentsOf: s1)
            out.bytes.append(contentsOf: c1) // S2 echoes C1 (simple handshake)
            handshake = .c2
        }
        if handshake == .c2 {
            guard hsBuffer.count >= Self.handshakeSize else { return [] }
            // C2 should echo S1; encoders using the simple handshake do. Not enforced: some echo only the time.
            hsBuffer.removeFirst(Self.handshakeSize)
            handshake = .open
            out.events.append(.handshakeDone)
            let rest = hsBuffer
            hsBuffer = []
            return rest
        }
        return []
    }

    // MARK: Messages

    private mutating func handle(_ m: RTMPMessage, _ out: inout Output) throws {
        switch m.typeId {
        case RTMPMessageType.windowAckSize:
            var r = ByteReader(m.payload)
            let v = try r.u32("window ack size")
            peerWindow = max(4096, v)
        case RTMPMessageType.setChunkSize, RTMPMessageType.abort, RTMPMessageType.acknowledgement,
             RTMPMessageType.setPeerBandwidth, RTMPMessageType.userControl:
            break // chunk size/abort already applied by the demuxer; the rest need no answer from a server
        case RTMPMessageType.commandAMF0:
            try command(AMF0.decodeAll(m.payload), streamId: m.streamId, &out)
        case RTMPMessageType.commandAMF3:
            // AMF3 command messages start with a 0 byte, then AMF0.
            try command(AMF0.decodeAll(Array(m.payload.dropFirst())), streamId: m.streamId, &out)
        case RTMPMessageType.dataAMF0, RTMPMessageType.dataAMF3:
            let body = m.typeId == RTMPMessageType.dataAMF3 ? Array(m.payload.dropFirst()) : m.payload
            // Metadata is advisory; a malformed one is ignored rather than ending the stream.
            if let values = try? AMF0.decodeAll(body) { metadata(values, &out) }
        case RTMPMessageType.video:
            guard !m.payload.isEmpty else { return }
            do {
                out.events.append(.video(try FLVVideoPacket.parse(m.payload), timestamp: m.timestamp))
            } catch {
                out.events.append(.badVideo((error as? RTMPError)?.errorDescription ?? "\(error)"))
            }
        case RTMPMessageType.audio:
            out.events.append(.audio(bytes: m.payload.count))
        default:
            break // aggregate, shared object, unknown: ignored
        }
    }

    private mutating func command(_ values: [AMF0Value], streamId: UInt32, _ out: inout Output) throws {
        guard let name = values.first?.stringValue else { throw RTMPError.invalid("command without a name") }
        let txn = values.count > 1 ? (values[1].numberValue ?? 0) : 0
        switch name {
        case "connect":
            let obj = values.count > 2 ? values[2] : .null
            app = obj["app"]?.stringValue ?? ""
            var w = ByteWriter()
            w.u32(Self.windowAckSize)
            send(&out, csid: 2, type: RTMPMessageType.windowAckSize, streamId: 0, w.bytes)
            w = ByteWriter()
            w.u32(Self.windowAckSize); w.u8(2)
            send(&out, csid: 2, type: RTMPMessageType.setPeerBandwidth, streamId: 0, w.bytes)
            w = ByteWriter()
            w.u32(UInt32(Self.serverChunkSize))
            send(&out, csid: 2, type: RTMPMessageType.setChunkSize, streamId: 0, w.bytes)
            muxer.chunkSize = Self.serverChunkSize
            sendCommand(&out, streamId: 0, [
                .string("_result"), .number(txn),
                .object([AMF0Property("fmsVer", .string("FMS/3,0,1,123")), AMF0Property("capabilities", .number(31))]),
                .object([AMF0Property("level", .string("status")), AMF0Property("code", .string("NetConnection.Connect.Success")),
                         AMF0Property("description", .string("Connection succeeded.")), AMF0Property("objectEncoding", .number(0))]),
            ])
            out.events.append(.connect(app: app ?? "", tcUrl: obj["tcUrl"]?.stringValue))
        case "createStream":
            sendCommand(&out, streamId: 0, [.string("_result"), .number(txn), .null, .number(1)])
        case "publish":
            let raw = values.count > 3 ? (values[3].stringValue ?? "") : ""
            let key = String(raw.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
            let sid = streamId == 0 ? 1 : streamId
            streamName = key
            if let expected = streamKey, !expected.isEmpty, key != expected {
                sendStatus(&out, streamId: sid, level: "error", code: "NetStream.Publish.BadName",
                           description: "Wrong stream key.")
                out.events.append(.publish(streamName: key, accepted: false))
                out.close = true
                return
            }
            var w = ByteWriter()
            w.u16(0); w.u32(sid) // User Control: Stream Begin
            send(&out, csid: 2, type: RTMPMessageType.userControl, streamId: 0, w.bytes)
            sendStatus(&out, streamId: sid, level: "status", code: "NetStream.Publish.Start", description: "Publishing \(key).")
            publishing = true
            out.events.append(.publish(streamName: key, accepted: true))
        case "FCUnpublish", "deleteStream", "closeStream":
            if publishing {
                publishing = false
                out.events.append(.unpublish)
            }
            if txn > 0 { sendCommand(&out, streamId: 0, [.string("_result"), .number(txn), .null, .undefined]) }
        default:
            // releaseStream, FCPublish, getStreamLength, checkbw…: an empty _result keeps encoders moving.
            if txn > 0 { sendCommand(&out, streamId: 0, [.string("_result"), .number(txn), .null, .undefined]) }
            if name == "FCPublish" {
                let n = values.count > 3 ? (values[3].stringValue ?? "") : ""
                sendCommand(&out, streamId: 0, [.string("onFCPublish"), .number(0), .null,
                                                .object([AMF0Property("code", .string("NetStream.Publish.Start")),
                                                         AMF0Property("description", .string(n))])])
            }
        }
    }

    private func metadata(_ values: [AMF0Value], _ out: inout Output) {
        guard let obj = values.first(where: {
            if case .object = $0 { return true }
            if case .ecmaArray = $0 { return true }
            return false
        }) else { return }
        let codec: String?
        switch obj["videocodecid"] {
        case let .number(n)?: codec = n == 7 ? "H.264" : (n == 12 ? "HEVC" : "codec \(Int(n))")
        case let .string(s)?: codec = s
        default: codec = nil
        }
        out.events.append(.metadata(width: obj["width"]?.numberValue, height: obj["height"]?.numberValue,
                                    frameRate: obj["framerate"]?.numberValue ?? obj["fps"]?.numberValue, videoCodec: codec))
    }

    // MARK: Sending

    private mutating func send(_ out: inout Output, csid: UInt32, type: UInt8, streamId: UInt32, _ payload: [UInt8]) {
        out.bytes.append(contentsOf: muxer.encode(RTMPMessage(chunkStreamId: csid, typeId: type, streamId: streamId, timestamp: 0, payload: payload)))
    }

    private mutating func sendCommand(_ out: inout Output, streamId: UInt32, _ values: [AMF0Value]) {
        send(&out, csid: streamId == 0 ? 3 : 5, type: RTMPMessageType.commandAMF0, streamId: streamId, AMF0.encode(values))
    }

    private mutating func sendStatus(_ out: inout Output, streamId: UInt32, level: String, code: String, description: String) {
        sendCommand(&out, streamId: streamId, [
            .string("onStatus"), .number(0), .null,
            .object([AMF0Property("level", .string(level)), AMF0Property("code", .string(code)),
                     AMF0Property("description", .string(description))]),
        ])
    }
}
