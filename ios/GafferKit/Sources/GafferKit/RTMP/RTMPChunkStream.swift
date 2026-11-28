import Foundation

/// A reassembled RTMP message.
public struct RTMPMessage: Equatable, Sendable {
    public var chunkStreamId: UInt32
    public var typeId: UInt8
    public var streamId: UInt32
    public var timestamp: UInt32
    public var payload: [UInt8]

    public init(chunkStreamId: UInt32, typeId: UInt8, streamId: UInt32, timestamp: UInt32, payload: [UInt8]) {
        self.chunkStreamId = chunkStreamId
        self.typeId = typeId
        self.streamId = streamId
        self.timestamp = timestamp
        self.payload = payload
    }
}

public enum RTMPMessageType {
    public static let setChunkSize: UInt8 = 1
    public static let abort: UInt8 = 2
    public static let acknowledgement: UInt8 = 3
    public static let userControl: UInt8 = 4
    public static let windowAckSize: UInt8 = 5
    public static let setPeerBandwidth: UInt8 = 6
    public static let audio: UInt8 = 8
    public static let video: UInt8 = 9
    public static let dataAMF3: UInt8 = 15
    public static let commandAMF3: UInt8 = 17
    public static let dataAMF0: UInt8 = 18
    public static let commandAMF0: UInt8 = 20
    public static let aggregate: UInt8 = 22
}

/// Caps on what a peer can make us hold. The parser faces a network socket.
public struct RTMPLimits: Sendable, Equatable {
    /// Largest audio/video message (one encoded frame). 1080p H.264 keyframes are well under this.
    public var maxMediaMessage = 8 * 1024 * 1024
    /// Largest command/control/metadata message.
    public var maxControlMessage = 256 * 1024
    /// Largest chunk size a peer may set.
    public var maxChunkSize = 1 << 20
    /// Distinct chunk streams tracked at once.
    public var maxChunkStreams = 32
    /// Total bytes of partly received messages.
    public var maxPartialBytes = 16 * 1024 * 1024

    public init() {}
}

/// Chunk-stream demultiplexer (RTMP spec §5.3): basic header (1–3 bytes), message header fmt 0–3,
/// extended timestamps, Set Chunk Size and Abort applied in-line. Feed it bytes in any split; it
/// returns complete messages and keeps at most one partial chunk plus bounded partial messages.
public struct RTMPChunkDemuxer: Sendable {
    public private(set) var chunkSize = 128
    public let limits: RTMPLimits
    private var buffer: [UInt8] = []
    private var pos = 0
    private var streams: [UInt32: StreamState] = [:]
    /// Partly received message bodies by chunk stream, appended in place (never copied per chunk).
    private var partials: [UInt32: [UInt8]] = [:]
    private var partialBytes = 0
    /// Partial messages dropped because a new header arrived mid-message or Abort was received.
    public private(set) var droppedPartials = 0

    private struct StreamState: Sendable {
        var timestamp: UInt32 = 0
        /// FFmpeg semantics: the last header's timestamp field (absolute for fmt 0, delta otherwise).
        var delta: UInt32 = 0
        var length = 0
        var typeId: UInt8 = 0
        var streamId: UInt32 = 0
        var extended = false
    }

    public init(limits: RTMPLimits = RTMPLimits()) {
        self.limits = limits
    }

    /// Bytes waiting for the rest of their chunk.
    public var bufferedBytes: Int { buffer.count - pos }

    public mutating func push(_ data: [UInt8]) throws -> [RTMPMessage] {
        buffer.append(contentsOf: data)
        var out: [RTMPMessage] = []
        while let m = try nextChunk() {
            if let m { out.append(m) }
        }
        if pos > 0 && (pos >= 65_536 || pos == buffer.count) {
            buffer.removeFirst(pos)
            pos = 0
        }
        return out
    }

    /// nil = need more bytes; .some(nil) = consumed a chunk that didn't finish a message.
    private mutating func nextChunk() throws -> RTMPMessage?? {
        var r = ByteReader(buffer, from: pos)
        do {
            return try parseChunk(&r)
        } catch RTMPError.truncated {
            return nil
        }
    }

    private mutating func parseChunk(_ r: inout ByteReader) throws -> RTMPMessage?? {
        let b0 = try r.u8("basic header")
        let fmt = b0 >> 6
        var csid = UInt32(b0 & 0x3F)
        if csid == 0 {
            csid = 64 + UInt32(try r.u8("basic header"))
        } else if csid == 1 {
            let lo = UInt32(try r.u8("basic header"))
            let hi = UInt32(try r.u8("basic header"))
            csid = 64 + lo + hi * 256
        }
        var st: StreamState
        if let existing = streams[csid] {
            st = existing
        } else {
            guard fmt == 0 else { throw RTMPError.invalid("chunk type \(fmt) on new chunk stream \(csid)") }
            guard streams.count < limits.maxChunkStreams else {
                throw RTMPError.tooLarge("more than \(limits.maxChunkStreams) chunk streams")
            }
            st = StreamState()
        }

        let have = partials[csid]?.count
        var startsMessage = have == nil
        var newTimestamp = st.timestamp
        switch fmt {
        case 0:
            var ts = try r.u24("message header")
            let len = Int(try r.u24("message header"))
            let type = try r.u8("message header")
            let sid = try r.u32le("message header")
            st.extended = ts == 0xFFFFFF
            if st.extended { ts = try r.u32("extended timestamp") }
            st.length = len; st.typeId = type; st.streamId = sid; st.delta = ts
            newTimestamp = ts
        case 1:
            var d = try r.u24("message header")
            let len = Int(try r.u24("message header"))
            let type = try r.u8("message header")
            st.extended = d == 0xFFFFFF
            if st.extended { d = try r.u32("extended timestamp") }
            st.length = len; st.typeId = type; st.delta = d
            newTimestamp = st.timestamp &+ d
        case 2:
            var d = try r.u24("message header")
            st.extended = d == 0xFFFFFF
            if st.extended { d = try r.u32("extended timestamp") }
            st.delta = d
            newTimestamp = st.timestamp &+ d
        default:
            if st.extended {
                let ext = try r.u32("extended timestamp")
                if startsMessage { st.delta = ext }
            }
            newTimestamp = st.timestamp &+ st.delta
        }
        var dropPartial = false
        if fmt != 3, have != nil {
            // A new header mid-message: the old message is abandoned (seen after encoder restarts).
            dropPartial = true
            startsMessage = true
        }
        if startsMessage {
            let cap = (st.typeId == RTMPMessageType.audio || st.typeId == RTMPMessageType.video || st.typeId == RTMPMessageType.aggregate)
                ? limits.maxMediaMessage : limits.maxControlMessage
            guard st.length <= cap else {
                throw RTMPError.tooLarge("message type \(st.typeId) of \(st.length) bytes (limit \(cap))")
            }
            st.timestamp = newTimestamp
        }
        let already = dropPartial ? 0 : (have ?? 0)
        let n = min(chunkSize, st.length - already)
        let start = r.offset
        try r.skip(n, "chunk payload")
        let pendingAfter = partialBytes - (dropPartial ? (have ?? 0) : 0) + n
        if already + n < st.length {
            guard pendingAfter <= limits.maxPartialBytes else {
                throw RTMPError.tooLarge("partial messages over \(limits.maxPartialBytes) bytes")
            }
        }

        // The whole chunk is here: commit.
        pos = r.offset
        if dropPartial {
            partialBytes -= have ?? 0
            partials[csid] = nil
            droppedPartials += 1
        }
        streams[csid] = st
        if already + n >= st.length {
            var body = partials.removeValue(forKey: csid) ?? []
            partialBytes -= already
            body.append(contentsOf: buffer[start..<(start + n)])
            let msg = RTMPMessage(chunkStreamId: csid, typeId: st.typeId, streamId: st.streamId, timestamp: st.timestamp, payload: body)
            try applyControl(msg)
            return .some(msg)
        }
        partials[csid, default: []].append(contentsOf: buffer[start..<(start + n)])
        partialBytes += n
        return .some(nil)
    }

    private mutating func applyControl(_ m: RTMPMessage) throws {
        switch m.typeId {
        case RTMPMessageType.setChunkSize:
            var r = ByteReader(m.payload)
            let v = Int(try r.u32("set chunk size") & 0x7FFF_FFFF)
            guard v >= 1 else { throw RTMPError.invalid("chunk size 0") }
            guard v <= limits.maxChunkSize else { throw RTMPError.tooLarge("chunk size \(v) (limit \(limits.maxChunkSize))") }
            chunkSize = v
        case RTMPMessageType.abort:
            var r = ByteReader(m.payload)
            let id = try r.u32("abort")
            if let p = partials.removeValue(forKey: id) {
                partialBytes -= p.count
                droppedPartials += 1
            }
        default:
            break
        }
    }
}

/// Chunk-stream multiplexer for what the server sends (and for tests: it compresses headers the way
/// encoders do — fmt 1/2/3 when the previous message on the chunk stream allows it).
public struct RTMPChunkMuxer: Sendable {
    public var chunkSize = 128
    public var compressHeaders = false
    private var last: [UInt32: (length: Int, type: UInt8, streamId: UInt32, timestamp: UInt32, delta: UInt32)] = [:]

    public init(chunkSize: Int = 128, compressHeaders: Bool = false) {
        self.chunkSize = chunkSize
        self.compressHeaders = compressHeaders
    }

    public mutating func encode(_ m: RTMPMessage) -> [UInt8] {
        var w = ByteWriter()
        let csid = max(2, m.chunkStreamId)
        var fmt: UInt8 = 0
        var field = m.timestamp
        if compressHeaders, let p = last[csid], p.streamId == m.streamId, m.timestamp >= p.timestamp {
            let d = m.timestamp - p.timestamp
            if p.length == m.payload.count && p.type == m.typeId {
                fmt = d == p.delta ? 3 : 2
            } else {
                fmt = 1
            }
            field = d
        }
        let extended = field >= 0xFFFFFF
        basicHeader(&w, fmt: fmt, csid: csid)
        let ts24 = extended ? 0xFFFFFF : field
        switch fmt {
        case 0:
            w.u24(ts24); w.u24(UInt32(m.payload.count)); w.u8(m.typeId); w.u32le(m.streamId)
        case 1:
            w.u24(ts24); w.u24(UInt32(m.payload.count)); w.u8(m.typeId)
        case 2:
            w.u24(ts24)
        default:
            break
        }
        // fmt 3 after an extended header repeats the extended field (FFmpeg/librtmp behaviour).
        let prevExtended = (last[csid].map { $0.delta >= 0xFFFFFF } ?? false)
        if extended || (fmt == 3 && prevExtended) { w.u32(field) }
        var offset = 0
        let size = max(1, chunkSize)
        repeat {
            if offset > 0 {
                basicHeader(&w, fmt: 3, csid: csid)
                if extended || (fmt == 3 && prevExtended) { w.u32(field) }
            }
            let n = min(size, m.payload.count - offset)
            w.append(m.payload[offset..<(offset + n)])
            offset += n
        } while offset < m.payload.count
        last[csid] = (m.payload.count, m.typeId, m.streamId, m.timestamp, fmt == 0 ? m.timestamp : field)
        return w.bytes
    }

    private func basicHeader(_ w: inout ByteWriter, fmt: UInt8, csid: UInt32) {
        if csid < 64 {
            w.u8(fmt << 6 | UInt8(csid))
        } else if csid < 320 {
            w.u8(fmt << 6); w.u8(UInt8(csid - 64))
        } else {
            let v = csid - 64
            w.u8(fmt << 6 | 1); w.u8(UInt8(v & 0xFF)); w.u8(UInt8((v >> 8) & 0xFF))
        }
    }
}
