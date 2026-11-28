import CoreMedia
import CoreVideo
import XCTest
@testable import GafferKit

/// Deterministic RNG so fuzz-style tests are reproducible.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

func binaryFixture(_ name: String) throws -> [UInt8] {
    let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "bin", subdirectory: "Fixtures"))
    return [UInt8](try Data(contentsOf: url))
}

/// Splits `bytes` at random points (1...maxPiece).
func randomPieces(_ bytes: [UInt8], maxPiece: Int, rng: inout SplitMix64) -> [[UInt8]] {
    var out: [[UInt8]] = []
    var i = 0
    while i < bytes.count {
        let n = min(bytes.count - i, Int.random(in: 1...maxPiece, using: &rng))
        out.append(Array(bytes[i..<(i + n)]))
        i += n
    }
    return out
}

final class AMF0Tests: XCTestCase {
    func testRoundTrip() throws {
        let values: [AMF0Value] = [
            .string("connect"), .number(1),
            .object([AMF0Property("app", .string("live")), AMF0Property("flag", .boolean(true)),
                     AMF0Property("nested", .object([AMF0Property("n", .number(-2.5))]))]),
            .null, .undefined,
            .ecmaArray([AMF0Property("width", .number(1920)), AMF0Property("height", .number(1080))]),
            .strictArray([.number(1), .string("x")]),
            .date(1_700_000_000_000),
            .string(String(repeating: "é", count: 40_000)), // > 65535 bytes → long string
        ]
        XCTAssertEqual(try AMF0.decodeAll(AMF0.encode(values)), values)
    }

    func testLookup() throws {
        let v = AMF0Value.object([AMF0Property("app", .string("live"))])
        XCTAssertEqual(v["app"]?.stringValue, "live")
        XCTAssertNil(v["nope"])
        XCTAssertNil(AMF0Value.number(1)["app"])
    }

    func testMalformed() {
        // Truncated number, string longer than the bytes, unknown marker, reference, stray object end, missing terminator.
        let cases: [[UInt8]] = [
            [0x00, 0x40, 0x00],
            [0x02, 0x00, 0x10, 0x61],
            [0x42],
            [0x07, 0x00, 0x01],
            [0x09],
            [0x03, 0x00, 0x01, 0x61, 0x05],
            [0x0A, 0xFF, 0xFF, 0xFF, 0xFF], // strict array claims 4 billion items
            [0x0C, 0xFF, 0xFF, 0xFF, 0xFF, 0x00], // long string claims 4 GB
        ]
        for c in cases {
            XCTAssertThrowsError(try AMF0.decodeAll(c), "should reject \(c)")
        }
    }

    func testDepthLimit() {
        var bytes: [UInt8] = []
        for _ in 0..<40 { bytes += [0x03, 0x00, 0x01, 0x61] } // object { a: object { a: … } }
        XCTAssertThrowsError(try AMF0.decodeAll(bytes))
    }
}

final class RTMPChunkTests: XCTestCase {
    static func setChunkSize(_ n: UInt32) -> [UInt8] {
        var w = ByteWriter(); w.u32(n)
        var mux = RTMPChunkMuxer()
        return mux.encode(RTMPMessage(chunkStreamId: 2, typeId: RTMPMessageType.setChunkSize, streamId: 0, timestamp: 0, payload: w.bytes))
    }

    private func messages(count: Int, rng: inout SplitMix64) -> [RTMPMessage] {
        (0..<count).map { i in
            let len = [0, 1, 127, 128, 129, 300, 4096, 5000, 70_000][i % 9]
            let payload = (0..<len).map { _ in UInt8.random(in: 0...255, using: &rng) }
            let csid: UInt32 = [3, 4, 6, 63, 64, 319, 320, 1000][i % 8]
            // Extended timestamps (≥ 0xFFFFFF) on some streams.
            let ts = UInt32(i) * 40 + (csid == 6 ? 0x0100_0000 : 0)
            let type: UInt8 = [RTMPMessageType.video, RTMPMessageType.audio, RTMPMessageType.dataAMF0][i % 3]
            return RTMPMessage(chunkStreamId: csid, typeId: type, streamId: 1, timestamp: ts, payload: payload)
        }
    }

    func testReassemblyAcrossArbitrarySplitsAndHeaderCompression() throws {
        var rng = SplitMix64(seed: 7)
        let msgs = messages(count: 36, rng: &rng)
        for chunkSize in [1, 7, 128, 4096, 65_536] {
            for compress in [false, true] {
                var mux = RTMPChunkMuxer(chunkSize: 128, compressHeaders: compress)
                var stream: [UInt8] = []
                if chunkSize != 128 {
                    var w = ByteWriter(); w.u32(UInt32(chunkSize))
                    stream += mux.encode(RTMPMessage(chunkStreamId: 2, typeId: RTMPMessageType.setChunkSize, streamId: 0, timestamp: 0, payload: w.bytes))
                    mux.chunkSize = chunkSize
                }
                for m in msgs { stream += mux.encode(m) }
                // Byte-by-byte for one configuration (slow in debug builds), arbitrary pieces for all.
                for maxPiece in (chunkSize == 128 && compress ? [1, 3, 200, 100_000] : [3, 200, 100_000]) {
                    var demux = RTMPChunkDemuxer()
                    var got: [RTMPMessage] = []
                    for piece in randomPieces(stream, maxPiece: maxPiece, rng: &rng) { got += try demux.push(piece) }
                    got.removeAll { $0.typeId == RTMPMessageType.setChunkSize }
                    XCTAssertEqual(got.count, msgs.count, "chunk \(chunkSize) compress \(compress) piece \(maxPiece)")
                    for (a, b) in zip(got, msgs) {
                        XCTAssertEqual(a.payload, b.payload)
                        XCTAssertEqual(a.timestamp, b.timestamp, "csid \(b.chunkStreamId)")
                        XCTAssertEqual(a.typeId, b.typeId)
                        XCTAssertEqual(a.chunkStreamId, b.chunkStreamId)
                        XCTAssertEqual(a.streamId, b.streamId)
                    }
                    XCTAssertEqual(demux.chunkSize, chunkSize)
                    XCTAssertEqual(demux.bufferedBytes, 0)
                }
            }
        }
    }

    func testInterleavedChunkStreams() throws {
        // Two messages on different chunk streams, chunks interleaved as encoders do with audio + video.
        var mux = RTMPChunkMuxer(chunkSize: 10)
        let a = RTMPMessage(chunkStreamId: 4, typeId: RTMPMessageType.audio, streamId: 1, timestamp: 5, payload: Array(repeating: 0xAA, count: 25))
        let v = RTMPMessage(chunkStreamId: 6, typeId: RTMPMessageType.video, streamId: 1, timestamp: 9, payload: Array(repeating: 0xBB, count: 25))
        let ea = mux.encode(a)
        let ev = mux.encode(v)
        // fmt0 header = 12 bytes + 10 payload; continuation = 1 + 10; last = 1 + 5.
        func split(_ e: [UInt8]) -> [[UInt8]] { [Array(e[0..<22]), Array(e[22..<33]), Array(e[33...])] }
        let pa = split(ea), pv = split(ev)
        var demux = RTMPChunkDemuxer()
        XCTAssertEqual(try demux.push(Self.setChunkSize(10)).count, 1)
        var got: [RTMPMessage] = []
        for i in 0..<3 { got += try demux.push(pa[i]); got += try demux.push(pv[i]) }
        XCTAssertEqual(got, [a, v])
    }

    func testAbortDropsPartialMessage() throws {
        var mux = RTMPChunkMuxer(chunkSize: 10)
        let big = RTMPMessage(chunkStreamId: 6, typeId: RTMPMessageType.video, streamId: 1, timestamp: 0, payload: Array(repeating: 1, count: 30))
        let enc = mux.encode(big)
        var demux = RTMPChunkDemuxer()
        XCTAssertEqual(try demux.push(Self.setChunkSize(10)).count, 1)
        XCTAssertEqual(try demux.push(Array(enc[0..<22])), [])
        var w = ByteWriter(); w.u32(6)
        var mux2 = RTMPChunkMuxer()
        let abort = mux2.encode(RTMPMessage(chunkStreamId: 2, typeId: RTMPMessageType.abort, streamId: 0, timestamp: 0, payload: w.bytes))
        XCTAssertEqual(try demux.push(abort).map(\.typeId), [RTMPMessageType.abort])
        XCTAssertEqual(demux.droppedPartials, 1)
        // A fresh message on the same chunk stream is read normally afterwards.
        let small = RTMPMessage(chunkStreamId: 6, typeId: RTMPMessageType.video, streamId: 1, timestamp: 40, payload: [1, 2, 3])
        var mux3 = RTMPChunkMuxer()
        XCTAssertEqual(try demux.push(mux3.encode(small)), [small])
    }

    func testRejectsOversizeAndAbsurdInput() {
        var limits = RTMPLimits()
        limits.maxMediaMessage = 1000
        limits.maxControlMessage = 100
        // Video message header claiming 16 MB.
        var demux = RTMPChunkDemuxer(limits: limits)
        let header: [UInt8] = [0x06, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0x09, 1, 0, 0, 0]
        XCTAssertThrowsError(try demux.push(header)) { e in
            guard case RTMPError.tooLarge = e else { return XCTFail("\(e)") }
        }
        // Command message over the control limit.
        var d2 = RTMPChunkDemuxer(limits: limits)
        XCTAssertThrowsError(try d2.push([0x03, 0, 0, 0, 0, 0x01, 0x00, 0x14, 0, 0, 0, 0]))
        // Set Chunk Size 0 and huge.
        for size: UInt32 in [0, 0x7FFF_FFFF] {
            var d = RTMPChunkDemuxer()
            var w = ByteWriter(); w.u32(size)
            var mux = RTMPChunkMuxer()
            XCTAssertThrowsError(try d.push(mux.encode(RTMPMessage(chunkStreamId: 2, typeId: 1, streamId: 0, timestamp: 0, payload: w.bytes))))
        }
        // fmt 1 on a chunk stream never opened with fmt 0.
        var d3 = RTMPChunkDemuxer()
        XCTAssertThrowsError(try d3.push([0x44, 0, 0, 0, 0, 0, 1, 9, 0]))
        // Too many chunk streams.
        var d4 = RTMPChunkDemuxer(limits: limits)
        var bytes: [UInt8] = []
        for csid in 3..<60 { bytes += [UInt8(csid), 0, 0, 0, 0, 0, 50, 9, 1, 0, 0, 0] + Array(repeating: 0, count: 50) }
        XCTAssertThrowsError(try d4.push(bytes))
    }

    func testPartialBytesAreCapped() {
        var limits = RTMPLimits()
        limits.maxPartialBytes = 1000
        var demux = RTMPChunkDemuxer(limits: limits)
        var bytes: [UInt8] = []
        // Ten chunk streams each starting a 900-byte message (128-byte first chunks) → over the cap.
        for csid in 3..<13 { bytes += [UInt8(csid), 0, 0, 0, 0, 0x03, 0x84, 9, 1, 0, 0, 0] + Array(repeating: 0, count: 128) }
        XCTAssertThrowsError(try demux.push(bytes))
    }

    func testTruncatedInputWaitsWithoutConsuming() throws {
        var mux = RTMPChunkMuxer()
        let m = RTMPMessage(chunkStreamId: 3, typeId: 20, streamId: 0, timestamp: 0, payload: Array(repeating: 5, count: 100))
        let enc = mux.encode(m)
        var demux = RTMPChunkDemuxer()
        XCTAssertEqual(try demux.push(Array(enc.dropLast())), [])
        XCTAssertEqual(demux.bufferedBytes, enc.count - 1)
        XCTAssertEqual(try demux.push([enc[enc.count - 1]]), [m])
    }

    func testGarbageNeverCrashesAndStaysBounded() {
        var rng = SplitMix64(seed: 42)
        for _ in 0..<400 {
            var demux = RTMPChunkDemuxer()
            let len = Int.random(in: 1...4000, using: &rng)
            let bytes = (0..<len).map { _ in UInt8.random(in: 0...255, using: &rng) }
            do {
                for piece in randomPieces(bytes, maxPiece: 512, rng: &rng) { _ = try demux.push(piece) }
                XCTAssertLessThanOrEqual(demux.bufferedBytes, bytes.count)
            } catch {
                // Rejected: fine.
            }
        }
    }
}

final class FLVVideoTests: XCTestCase {
    static let sps: [UInt8] = [0x67, 0x64, 0x00, 0x0C, 0xAC, 0xD9, 0x41, 0x41, 0xFB, 0x01, 0x10, 0x00, 0x00, 0x03, 0x00, 0x10, 0x00, 0x00, 0x03, 0x03, 0xC0, 0xF1, 0x42, 0x99, 0x60]
    static let pps: [UInt8] = [0x68, 0xEB, 0xE3, 0xCB, 0x22, 0xC0]

    func testAVCConfigRoundTripAndProfile() throws {
        let c = AVCDecoderConfig(profile: 100, compatibility: 0, level: 41, naluLengthSize: 4, sps: [Self.sps], pps: [Self.pps])
        XCTAssertEqual(try AVCDecoderConfig.parse(c.serialized()), c)
        XCTAssertEqual(c.profileName, "High 4.1")
        let tag: [UInt8] = [0x17, 0x00, 0, 0, 0] + c.serialized()
        XCTAssertEqual(try FLVVideoPacket.parse(tag), .avcConfig(c))
    }

    func testAVCConfigMalformed() {
        let good = AVCDecoderConfig(profile: 100, compatibility: 0, level: 41, naluLengthSize: 4, sps: [Self.sps], pps: [Self.pps]).serialized()
        XCTAssertThrowsError(try AVCDecoderConfig.parse([]))
        XCTAssertThrowsError(try AVCDecoderConfig.parse([2] + good.dropFirst())) // version
        for cut in [5, 7, 20, good.count - 3] {
            XCTAssertThrowsError(try AVCDecoderConfig.parse(Array(good.prefix(cut))), "cut at \(cut)")
        }
        var noSPS = good; noSPS[5] = 0xE0
        XCTAssertThrowsError(try AVCDecoderConfig.parse(noSPS))
        var wrongType = good; wrongType[8] = 0x68 // SPS slot holding a PPS
        XCTAssertThrowsError(try AVCDecoderConfig.parse(wrongType))
        var lenTooBig = good; lenTooBig[6] = 0xFF
        XCTAssertThrowsError(try AVCDecoderConfig.parse(lenTooBig))
    }

    func testFramesAndCompositionTime() throws {
        let nalu: [UInt8] = [0, 0, 0, 3, 0x65, 0x88, 0x84]
        XCTAssertEqual(try FLVVideoPacket.parse([0x17, 0x01, 0x00, 0x00, 0x50] + nalu), .avcFrame(keyframe: true, compositionTime: 80, data: nalu))
        // Negative composition time (24-bit two's complement).
        XCTAssertEqual(try FLVVideoPacket.parse([0x27, 0x01, 0xFF, 0xFF, 0xD8] + nalu), .avcFrame(keyframe: false, compositionTime: -40, data: nalu))
        XCTAssertEqual(try FLVVideoPacket.parse([0x17, 0x02, 0, 0, 0]), .endOfSequence)
        XCTAssertEqual(try FLVVideoPacket.parse([0x57, 0x00]), .info)
        XCTAssertThrowsError(try FLVVideoPacket.parse([0x17, 0x01, 0, 0, 0])) // no data
        XCTAssertThrowsError(try FLVVideoPacket.parse([0x17, 0x07, 0, 0, 0, 1]))
        XCTAssertThrowsError(try FLVVideoPacket.parse([0x17]))
    }

    func testUnsupportedCodecsSayH264() throws {
        for tag: [UInt8] in [[0x1C, 0x00, 0, 0, 0], [0x90, 0x68, 0x76, 0x63, 0x31], [0x12, 0x00], [0x9F]] {
            guard case let .unsupported(desc) = try FLVVideoPacket.parse(tag) else { return XCTFail("\(tag)") }
            XCTAssertTrue(desc.contains("Set the camera's stream to H.264"), desc)
        }
        guard case let .unsupported(hevc) = try FLVVideoPacket.parse([0x90, 0x68, 0x76, 0x63, 0x31]) else { return XCTFail() }
        XCTAssertTrue(hevc.contains("HEVC"))
    }

    func testValidateAVCC() throws {
        XCTAssertEqual(try FLVVideoPacket.validateAVCC([0, 0, 0, 2, 0x65, 1, 0, 0, 0, 1, 0x41], lengthSize: 4), 2)
        XCTAssertEqual(try FLVVideoPacket.validateAVCC([0, 2, 0x65, 1], lengthSize: 2), 1)
        XCTAssertThrowsError(try FLVVideoPacket.validateAVCC([0, 0, 0, 9, 0x65], lengthSize: 4)) // length past the end
        XCTAssertThrowsError(try FLVVideoPacket.validateAVCC([0, 0, 0, 0], lengthSize: 4)) // zero length
        XCTAssertThrowsError(try FLVVideoPacket.validateAVCC([0, 0, 0], lengthSize: 4)) // cut prefix
        XCTAssertThrowsError(try FLVVideoPacket.validateAVCC([], lengthSize: 4))
        XCTAssertThrowsError(try FLVVideoPacket.validateAVCC([1, 1], lengthSize: 3))
    }

    func testReorderBuffer() {
        var r = ReorderBuffer<Int>()
        // Timestamps are seconds; these are frames of a 30 fps stream.
        func t(_ n: Int) -> Double { Double(n) / 30 }
        // In order: no delay.
        XCTAssertEqual(r.push(0, pts: t(0)), [0])
        XCTAssertEqual(r.push(1, pts: t(1)), [1])
        // Decode order 4, 2, 3 (B-frames): 2 arrives after 4 was shown → dropped, depth grows.
        XCTAssertEqual(r.push(4, pts: t(4)), [4])
        XCTAssertEqual(r.push(2, pts: t(2)), [])
        XCTAssertEqual(r.depth, 1)
        XCTAssertEqual(r.dropped, 1)
        // From now on frames are held one deep and come out sorted.
        XCTAssertEqual(r.push(7, pts: t(7)), [])
        XCTAssertEqual(r.push(5, pts: t(5)), [5])
        XCTAssertEqual(r.push(6, pts: t(6)), [6])
        XCTAssertEqual(r.flush(), [7])
        XCTAssertEqual(r.push(3, pts: t(3)), [], "older than everything shown is dropped")
    }

    /// The camera restarts its encoder (or stops and starts streaming) on the same connection:
    /// timestamps begin again at zero and the picture must come back at once.
    func testReorderBufferStartsOverWhenTimestampsRestart() {
        var r = ReorderBuffer<Int>()
        XCTAssertEqual(r.push(1, pts: 100.000), [1])
        XCTAssertEqual(r.push(2, pts: 100.033), [2])
        XCTAssertEqual(r.push(3, pts: 0.000), [3])
        XCTAssertEqual(r.push(4, pts: 0.033), [4])
        XCTAssertEqual(r.dropped, 0)
        // A late B-frame after the restart is still handled as a late frame, not as another restart.
        XCTAssertEqual(r.push(6, pts: 0.100), [6])
        XCTAssertEqual(r.push(5, pts: 0.066), [])
        XCTAssertEqual(r.dropped, 1)
    }
}

final class RTMPSessionTests: XCTestCase {
    private func c0c1() -> [UInt8] { [3] + Array(repeating: 0x11, count: 1536) }
    private func c2() -> [UInt8] { Array(repeating: 0x22, count: 1536) }

    private func command(_ mux: inout RTMPChunkMuxer, _ values: [AMF0Value], streamId: UInt32 = 0) -> [UInt8] {
        mux.encode(RTMPMessage(chunkStreamId: streamId == 0 ? 3 : 8, typeId: RTMPMessageType.commandAMF0, streamId: streamId,
                               timestamp: 0, payload: AMF0.encode(values)))
    }

    /// Decodes what the server sent after S0/S1/S2.
    private func replies(_ out: [UInt8], skipHandshake: Bool) throws -> [RTMPMessage] {
        var d = RTMPChunkDemuxer()
        return try d.push(skipHandshake ? Array(out.dropFirst(1 + 1536 * 2)) : out)
    }

    func testHandshakeEchoesC1() throws {
        var s = RTMPServerSession()
        let out = try s.receive(c0c1())
        XCTAssertEqual(out.bytes.count, 1 + 1536 * 2)
        XCTAssertEqual(out.bytes[0], 3)
        XCTAssertEqual(Array(out.bytes[(1 + 1536)...]), Array(repeating: 0x11, count: 1536), "S2 echoes C1")
        XCTAssertFalse(s.isHandshakeDone)
        let o2 = try s.receive(c2())
        XCTAssertEqual(o2.events, [.handshakeDone])
        XCTAssertTrue(s.isHandshakeDone)
    }

    func testRejectsNonRTMP() {
        var s = RTMPServerSession()
        XCTAssertThrowsError(try s.receive(Array("GET / HTTP/1.1\r\n".utf8)))
        var t = RTMPServerSession()
        XCTAssertThrowsError(try t.receive([0x16, 0x03, 0x01])) // TLS
        var e = RTMPServerSession()
        XCTAssertThrowsError(try e.receive([6])) { err in
            XCTAssertTrue((err as? RTMPError)?.errorDescription?.contains("RTMPE") == true)
        }
    }

    func testPublishFlowRepliesWhatEncodersWaitFor() throws {
        var s = RTMPServerSession(streamKey: "gaffer")
        var mux = RTMPChunkMuxer()
        var bytes = c0c1() + c2()
        bytes += command(&mux, [.string("connect"), .number(1), .object([AMF0Property("app", .string("live")),
                                                                          AMF0Property("tcUrl", .string("rtmp://x/live"))])])
        bytes += command(&mux, [.string("releaseStream"), .number(2), .null, .string("gaffer")])
        bytes += command(&mux, [.string("FCPublish"), .number(3), .null, .string("gaffer")])
        bytes += command(&mux, [.string("createStream"), .number(4), .null])
        bytes += command(&mux, [.string("publish"), .number(5), .null, .string("gaffer?token=1"), .string("live")], streamId: 1)
        let out = try s.receive(bytes)
        XCTAssertFalse(out.close)
        XCTAssertEqual(out.events, [.handshakeDone, .connect(app: "live", tcUrl: "rtmp://x/live"), .publish(streamName: "gaffer", accepted: true)])
        let msgs = try replies(out.bytes, skipHandshake: true)
        XCTAssertEqual(msgs.prefix(3).map(\.typeId), [RTMPMessageType.windowAckSize, RTMPMessageType.setPeerBandwidth, RTMPMessageType.setChunkSize])
        let cmds = try msgs.filter { $0.typeId == RTMPMessageType.commandAMF0 }.map { try AMF0.decodeAll($0.payload) }
        let connectResult = try XCTUnwrap(cmds.first { $0.first == .string("_result") && $0[1] == .number(1) })
        XCTAssertEqual(connectResult[3]["code"], .string("NetConnection.Connect.Success"))
        let createResult = try XCTUnwrap(cmds.first { $0.first == .string("_result") && $0[1] == .number(4) })
        XCTAssertEqual(createResult[3], .number(1), "stream id 1")
        XCTAssertNotNil(cmds.first { $0.first == .string("_result") && $0[1] == .number(2) }, "releaseStream answered")
        let status = try XCTUnwrap(cmds.first { $0.first == .string("onStatus") })
        XCTAssertEqual(status[3]["code"], .string("NetStream.Publish.Start"))
        XCTAssertTrue(s.publishing)

        // Unpublish.
        var more = command(&mux, [.string("FCUnpublish"), .number(6), .null, .string("gaffer")])
        more += command(&mux, [.string("deleteStream"), .number(7), .null, .number(1)])
        XCTAssertEqual(try s.receive(more).events, [.unpublish])
    }

    func testWrongKeyIsRefusedAndClosed() throws {
        var s = RTMPServerSession(streamKey: "gaffer")
        var mux = RTMPChunkMuxer()
        var bytes = c0c1() + c2()
        bytes += command(&mux, [.string("connect"), .number(1), .object([AMF0Property("app", .string("live"))])])
        bytes += command(&mux, [.string("publish"), .number(5), .null, .string("nope"), .string("live")], streamId: 1)
        let out = try s.receive(bytes)
        XCTAssertTrue(out.close)
        XCTAssertEqual(out.events.last, .publish(streamName: "nope", accepted: false))
        let cmds = try replies(out.bytes, skipHandshake: true).filter { $0.typeId == RTMPMessageType.commandAMF0 }.map { try AMF0.decodeAll($0.payload) }
        XCTAssertEqual(cmds.last?[3]["code"], .string("NetStream.Publish.BadName"))
    }

    func testBadVideoDoesNotEndStreamButBadChunkDoes() throws {
        var s = RTMPServerSession()
        _ = try s.receive(c0c1() + c2())
        var mux = RTMPChunkMuxer()
        let bad = mux.encode(RTMPMessage(chunkStreamId: 6, typeId: RTMPMessageType.video, streamId: 1, timestamp: 0, payload: [0x17, 0x00, 0, 0, 0, 9]))
        let out = try s.receive(bad)
        guard case .badVideo = out.events.first else { return XCTFail("\(out.events)") }
        XCTAssertThrowsError(try s.receive([0x47, 0, 0, 0])) // fmt 1 on a new chunk stream (7)
    }

    /// Real encoder bytes: ffmpeg publishing 2 s of 320×180 H.264 + AAC, recorded by a TCP relay.
    func testRecordedFFmpegPublishAtRandomSplits() throws {
        let bytes = try binaryFixture("rtmp_publish_320x180")
        XCTAssertLessThanOrEqual(bytes.count, 300_000)
        var rng = SplitMix64(seed: 2026)
        for maxPiece in [1_000_000, 4096, 97, 1] {
            var s = RTMPServerSession(streamKey: "gaffer")
            var events: [RTMPServerSession.Event] = []
            for piece in randomPieces(bytes, maxPiece: maxPiece, rng: &rng) {
                let out = try s.receive(piece)
                XCTAssertFalse(out.close)
                events += out.events
            }
            XCTAssertEqual(events.first, .handshakeDone)
            XCTAssertTrue(events.contains(.connect(app: "live", tcUrl: "rtmp://127.0.0.1:19351/live")), "\(events.prefix(4))")
            XCTAssertTrue(events.contains(.publish(streamName: "gaffer", accepted: true)))
            XCTAssertTrue(events.contains(.unpublish))
            XCTAssertTrue(events.contains { if case .audio = $0 { return true }; return false })
            XCTAssertFalse(events.contains { if case .badVideo = $0 { return true }; return false })
            let configs = events.compactMap { e -> AVCDecoderConfig? in
                if case let .video(.avcConfig(c), _) = e { return c }
                return nil
            }
            XCTAssertEqual(configs.count, 1)
            let frames = events.filter { if case .video(.avcFrame, _) = $0 { return true }; return false }
            XCTAssertGreaterThanOrEqual(frames.count, 40, "2 s at 23.98 fps")
            guard case .video(.avcFrame(true, _, _), _)? = frames.first else { return XCTFail("first frame must be a keyframe") }
        }
    }

    func testMutatedRecordingNeverCrashes() throws {
        let original = try binaryFixture("rtmp_publish_320x180")
        var rng = SplitMix64(seed: 99)
        for _ in 0..<150 {
            var bytes = original
            for _ in 0..<Int.random(in: 1...20, using: &rng) {
                let i = Int.random(in: 3073..<bytes.count, using: &rng)
                bytes[i] = UInt8.random(in: 0...255, using: &rng)
            }
            if Bool.random(using: &rng) { bytes = Array(bytes.prefix(Int.random(in: 3073..<bytes.count, using: &rng))) }
            var s = RTMPServerSession(streamKey: "gaffer")
            do {
                for piece in randomPieces(bytes, maxPiece: 3000, rng: &rng) {
                    let out = try s.receive(piece)
                    if out.close { break }
                }
            } catch {
                // A rejected stream is the expected outcome for most mutations.
            }
        }
    }

    /// The same recording through VideoToolbox: real pictures come out at the encoded size.
    func testRecordedStreamDecodes() throws {
        let bytes = try binaryFixture("rtmp_publish_320x180")
        var s = RTMPServerSession(streamKey: "gaffer")
        let out = try s.receive(bytes)
        let decoder = H264Decoder()
        let lock = NSLock()
        var sizes: [String] = []
        var pts: [Double] = []
        decoder.onFrame = { image, t in
            lock.lock()
            sizes.append("\(CVPixelBufferGetWidth(image))x\(CVPixelBufferGetHeight(image))")
            pts.append(t.seconds)
            lock.unlock()
        }
        var keyframes = 0
        for e in out.events {
            guard case let .video(packet, ts) = e else { continue }
            switch packet {
            case let .avcConfig(c): try decoder.configure(c)
            case let .avcFrame(key, ct, data):
                if key { keyframes += 1 }
                XCTAssertEqual(decoder.decode(keyframe: key, dts: ts, compositionTime: ct, data: data), .submitted)
            default: break
            }
        }
        decoder.flush()
        XCTAssertEqual(decoder.dimensions?.width, 320)
        XCTAssertEqual(decoder.dimensions?.height, 180)
        lock.lock()
        let gotSizes = sizes, gotPts = pts
        lock.unlock()
        XCTAssertGreaterThanOrEqual(gotSizes.count, 40)
        XCTAssertEqual(Set(gotSizes), ["320x180"])
        XCTAssertEqual(decoder.decodeErrors, 0)
        XCTAssertEqual(gotPts, gotPts.sorted(), "presentation order")
        XCTAssertGreaterThanOrEqual(keyframes, 1)

        // A frame grab from the decoded picture fits the guide limits.
        let decoder2 = H264Decoder()
        var latest: CVPixelBuffer?
        decoder2.onFrame = { image, _ in lock.lock(); latest = image; lock.unlock() }
        for e in out.events {
            if case let .video(.avcConfig(c), _) = e { try decoder2.configure(c) }
            if case let .video(.avcFrame(k, ct, d), ts) = e { decoder2.decode(keyframe: k, dts: ts, compositionTime: ct, data: d) }
        }
        decoder2.flush()
        lock.lock()
        let last = latest
        lock.unlock()
        let img = try XCTUnwrap(last)
        let jpeg = try GuideFrameEncoder.jpeg(from: img)
        XCTAssertEqual(GuideFrameEncoder.pixelSize(of: jpeg)?.width, 320)
        XCTAssertLessThanOrEqual(jpeg.count, GuideFrameEncoder.maxBytes)
    }

    func testDecoderDropsToKeyframeAfterError() throws {
        let bytes = try binaryFixture("rtmp_publish_320x180")
        var s = RTMPServerSession(streamKey: "gaffer")
        let out = try s.receive(bytes)
        let decoder = H264Decoder()
        var results: [H264Decoder.Result] = []
        var sawCorrupt = false
        for e in out.events {
            guard case let .video(packet, ts) = e else { continue }
            switch packet {
            case let .avcConfig(c): try decoder.configure(c)
            case let .avcFrame(key, ct, data):
                if !key && !sawCorrupt {
                    sawCorrupt = true
                    var broken = data
                    broken[3] = 0xFF // NALU length runs past the end → rejected before VideoToolbox
                    results.append(decoder.decode(keyframe: key, dts: ts, compositionTime: ct, data: broken))
                    XCTAssertTrue(decoder.needKeyframe)
                    continue
                }
                results.append(decoder.decode(keyframe: key, dts: ts, compositionTime: ct, data: data))
            default: break
            }
        }
        guard case .failed = results.first(where: { if case .failed = $0 { return true }; return false }) else { return XCTFail("no failure recorded") }
        XCTAssertTrue(results.contains(.skipped), "frames after the error wait for a keyframe")
        XCTAssertEqual(decoder.decodeErrors, 1)
    }
}
