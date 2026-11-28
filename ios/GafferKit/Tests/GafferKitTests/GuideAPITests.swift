import CoreGraphics
import XCTest
@testable import GafferKit

final class GuideModelTests: XCTestCase {
    func testGuideTickDecodes() throws {
        let t = try JSONDecoder().decode(GuideTick.self, from: fixture("guide_tick"))
        XCTAssertEqual(t.status, .move)
        XCTAssertEqual(t.say, "Raise it a foot")
        XCTAssertNotNil(t.detail)
        XCTAssertEqual(t.adjustments.first?.brightness, 48, "fractional number rounds")
        let minimal = try JSONDecoder().decode(GuideTick.self, from: Data(#"{"status":"cant_tell","say":"Step out of frame"}"#.utf8))
        XCTAssertEqual(minimal.status, .cantTell)
        XCTAssertNil(minimal.detail)
        XCTAssertEqual(minimal.adjustments, [])
        let unknown = try JSONDecoder().decode(GuideTick.self, from: Data(#"{"status":"almost","say":"x","adjustments":[]}"#.utf8))
        XCTAssertEqual(unknown.status, .cantTell, "an unknown status never locks a light")
        XCTAssertThrowsError(try JSONDecoder().decode(GuideTick.self, from: Data(#"{"status":"good"}"#.utf8)))
    }

    func testPlacementLookForIsOptional() throws {
        let with = try JSONDecoder().decode(Placement.self, from: Data(#"{"lightId":"L1","role":"key","position":"left","lookFor":"far cheek lit","setting":{"lightId":"L1","power":true,"mode":"cct","brightness":50}}"#.utf8))
        XCTAssertEqual(with.lookFor, "far cheek lit")
        let plan = try JSONDecoder().decode(Plan.self, from: fixture("plan"))
        XCTAssertNil(plan.placements[0].lookFor)
    }

    func testGuideRequestEncoding() throws {
        let s = LightSetting(lightId: "L1", power: true, mode: .cct, brightness: 50, cctK: 4300)
        let history = (1...9).map { GuideHistoryItem(status: .move, say: "m\($0)") }
        let req = GuideRequest(step: .position, lightId: "L1", frame: Data([1, 2, 3]), baseline: Data([4]),
                               lightStates: [s], history: history, feedback: "can't go higher")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(req)) as? [String: Any])
        XCTAssertEqual(obj["step"] as? String, "position")
        XCTAssertEqual(obj["lightId"] as? String, "L1")
        XCTAssertEqual(obj["frameJpegBase64"] as? String, "AQID")
        XCTAssertEqual(obj["baselineJpegBase64"] as? String, "BA==")
        XCTAssertEqual(obj["feedback"] as? String, "can't go higher")
        let h = try XCTUnwrap(obj["history"] as? [[String: Any]])
        XCTAssertEqual(h.count, 6, "at most 6, the newest")
        XCTAssertEqual(h.first?["say"] as? String, "m4")
        XCTAssertEqual(h.first?["status"] as? String, "move")
        // Balance with nothing optional: those keys are omitted, not null.
        let bal = GuideRequest(step: .balance, frame: Data([9]), lightStates: [])
        let b = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(bal)) as? [String: Any])
        XCTAssertEqual(Set(b.keys), ["step", "frameJpegBase64", "lightStates"])
    }
}

final class GuideAPIClientTests: XCTestCase {
    var api: GafferAPI!

    override func setUp() {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        api = try! GafferAPI(baseURLString: "https://gaffer.example.ts.net:8451", session: URLSession(configuration: config))
        StubURLProtocol.handler = nil
        StubURLProtocol.lastRequest = nil
        StubURLProtocol.lastBody = nil
    }

    private let request = GuideRequest(step: .position, lightId: "L1", frame: Data([0xFF, 0xD8]), lightStates: [])

    func testGuideCallShape() async throws {
        let body = try fixture("guide_tick")
        StubURLProtocol.handler = { _ in .init(status: 200, body: body) }
        let tick = try await api.guide(sessionId: "sess_01", request)
        XCTAssertEqual(tick.say, "Raise it a foot")
        let req = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.absoluteString, "https://gaffer.example.ts.net:8451/v1/sessions/sess_01/guide")
        XCTAssertEqual(req.timeoutInterval, 25, "the server gives up at 20 s (guide_timeout)")
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(sent["step"] as? String, "position")
        XCTAssertEqual(sent["frameJpegBase64"] as? String, "/9g=")
    }

    func testTypedGuideErrors() async throws {
        let cases: [(Int, String, String)] = [
            (409, "no_plan", "Make a plan first"),
            (404, "unknown_light", "doesn't have that light"),
            (409, "busy", "still working on the previous request"),
            (413, "too_large", "live frames 300 KB"),
            (504, "guide_timeout", "over 20 s"),
        ]
        for (status, code, phrase) in cases {
            let body = Data(#"{"error":{"code":"\#(code)","message":"m"}}"#.utf8)
            StubURLProtocol.handler = { _ in .init(status: status, body: body) }
            do {
                _ = try await api.guide(sessionId: "s", request)
                XCTFail("expected \(code)")
            } catch let e as GafferAPIError {
                XCTAssertEqual(e, .server(status: status, code: code, message: "m"))
                XCTAssertTrue(e.userMessage.contains(phrase), "\(code): \(e.userMessage)")
            }
        }
    }
}

final class GuideFrameEncoderTests: XCTestCase {
    /// Worst case for JPEG: full-resolution noise.
    private func noise(width: Int, height: Int) throws -> CGImage {
        var rng = SplitMix64(seed: 5)
        var px = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height * 4) where i % 4 != 3 { px[i] = UInt8.random(in: 0...255, using: &rng) }
        let ctx = try XCTUnwrap(CGContext(data: &px, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        return try XCTUnwrap(ctx.makeImage())
    }

    func testDownscalesAndCapsSize() throws {
        let img = try noise(width: 1920, height: 1080)
        let jpeg = try GuideFrameEncoder.jpeg(from: img)
        let size = try XCTUnwrap(GuideFrameEncoder.pixelSize(of: jpeg))
        XCTAssertLessThanOrEqual(max(size.width, size.height), 768)
        XCTAssertLessThanOrEqual(jpeg.count, 300_000)
        XCTAssertEqual(Double(size.width) / Double(size.height), 16.0 / 9.0, accuracy: 0.02)
        // Portrait too.
        let tall = try GuideFrameEncoder.jpeg(from: try noise(width: 600, height: 1200))
        XCTAssertEqual(GuideFrameEncoder.pixelSize(of: tall)?.height, 768)
    }

    func testSmallImageKeepsItsSize() throws {
        let jpeg = try GuideFrameEncoder.jpeg(from: try noise(width: 320, height: 180))
        XCTAssertEqual(GuideFrameEncoder.pixelSize(of: jpeg)?.width, 320)
    }

    func testTightByteCapShrinksFurther() throws {
        let jpeg = try GuideFrameEncoder.jpeg(from: try noise(width: 1280, height: 720), maxBytes: 40_000)
        XCTAssertLessThanOrEqual(jpeg.count, 40_000)
    }

    func testFromImageData() throws {
        let big = try GuideFrameEncoder.fullJPEG(try noise(width: 2400, height: 1600))
        let small = try GuideFrameEncoder.jpeg(fromImageData: big)
        XCTAssertEqual(GuideFrameEncoder.pixelSize(of: small)?.width, 768)
        XCTAssertThrowsError(try GuideFrameEncoder.jpeg(fromImageData: Data([1, 2, 3])))
    }
}
