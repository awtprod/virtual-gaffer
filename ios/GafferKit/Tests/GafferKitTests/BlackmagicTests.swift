import XCTest
@testable import GafferKit

final class BlackmagicTests: XCTestCase {
    func d(_ s: String) -> Data { Data(s.utf8) }

    func testDocumentedShapes() {
        XCTAssertEqual(BlackmagicParse.iso(d(#"{"iso": 400}"#)), 400)
        XCTAssertEqual(BlackmagicParse.whiteBalance(d(#"{"whiteBalance": 5600}"#)), 5600)
        XCTAssertEqual(BlackmagicParse.tint(d(#"{"whiteBalanceTint": -10}"#)), -10)
        XCTAssertEqual(BlackmagicParse.shutterAngle(d(#"{"continuousShutterAutoExposure":false,"shutterAngle":18000}"#), frameRate: nil), 180)
        XCTAssertEqual(BlackmagicParse.shutterAngle(d(#"{"shutterSpeed":50}"#), frameRate: 25), 180)
        XCTAssertNil(BlackmagicParse.shutterAngle(d(#"{"shutterSpeed":50}"#), frameRate: nil))
        // The one real /lens/iris capture we have (BM-API-Tutorial).
        XCTAssertEqual(BlackmagicParse.aperture(d(#"{"apertureNumber":328,"apertureStop":4.400000095367432,"continuousApertureAutoExposure":false,"normalised":0.021739130839705467}"#)), "f/4.4")
        XCTAssertEqual(BlackmagicParse.aperture(d(#"{"apertureStop":8}"#)), "f/8")
        XCTAssertEqual(BlackmagicParse.nd(d(#"{"stop":2.0}"#)), "ND 2 stops")
        XCTAssertEqual(BlackmagicParse.nd(d(#"{"stop":0}"#)), "Clear")
        XCTAssertEqual(BlackmagicParse.frameRate(fromSystem: d(#"{"codecFormat":{"codec":"BRaw:8_1","container":"braw"},"videoFormat":{"name":"6K 24","frameRate":"23.98","width":6144,"height":3456,"interlaced":false}}"#)), 23.98)
    }

    /// `shutterAngle` is always hundredths of a degree (camera OpenAPI: integer, 100…36000), small values included.
    func testShutterAngleIsHundredthsOfADegree() {
        func angle(_ raw: String) -> Double? { BlackmagicParse.shutterAngle(d(#"{"shutterAngle":\#(raw)}"#), frameRate: nil) }
        XCTAssertEqual(angle("100"), 1)
        XCTAssertEqual(angle("200"), 2, "200 is 2°, not 200°")
        XCTAssertEqual(angle("360"), 3.6)
        XCTAssertEqual(angle("361"), 3.61)
        XCTAssertEqual(angle("17280"), 172.8)
        XCTAssertEqual(angle("18000"), 180)
        XCTAssertEqual(angle("36000"), 360)
        XCTAssertNil(angle("99"), "below the documented range")
        XCTAssertNil(angle("36001"), "above the documented range")
        XCTAssertNil(angle("0"))
    }

    func testTolerantOfJunk() {
        XCTAssertNil(BlackmagicParse.iso(d("not json")))
        XCTAssertNil(BlackmagicParse.iso(d(#"{"iso": true}"#)), "booleans are not numbers")
        XCTAssertEqual(BlackmagicParse.iso(d(#"{"iso": "800"}"#)), 800)
        XCTAssertNil(BlackmagicParse.aperture(d(#"{"normalised":0.5}"#)))
        XCTAssertNil(BlackmagicParse.frameRate(fromSystem: d("[]")))
    }

    func testHostValidationAndURLs() throws {
        XCTAssertThrowsError(try BlackmagicCamera(host: "172.20.10.2/evil"))
        XCTAssertThrowsError(try BlackmagicCamera(host: "  "))
        let cam = try BlackmagicCamera(host: " 172.20.10.3 ")
        XCTAssertEqual(cam.url(.whiteBalanceTint).absoluteString, "http://172.20.10.3/control/api/v1/video/whiteBalanceTint")
        XCTAssertEqual(cam.url(.iris).absoluteString, "http://172.20.10.3/control/api/v1/lens/iris")
        XCTAssertEqual(BlackmagicCamera.hotspotRange.first, "172.20.10.2")
        XCTAssertEqual(BlackmagicCamera.hotspotRange.last, "172.20.10.14")
    }

    func testReadSettingsAgainstStub() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        let bodies: [String: String] = [
            "/control/api/v1/system": #"{"videoFormat":{"frameRate":"24"}}"#,
            "/control/api/v1/video/iso": #"{"iso":800}"#,
            "/control/api/v1/video/shutter": #"{"shutterSpeed":48}"#,
            "/control/api/v1/video/whiteBalance": #"{"whiteBalance":4300}"#,
            "/control/api/v1/video/whiteBalanceTint": #"{"whiteBalanceTint":3}"#,
            "/control/api/v1/lens/iris": #"{"apertureStop":2.8}"#,
        ]
        StubURLProtocol.handler = { req in
            if let b = bodies[req.url!.path] { return .init(status: 200, body: Data(b.utf8)) }
            return .init(status: 501, body: Data(#"{"error":"not implemented"}"#.utf8))
        }
        let cam = try BlackmagicCamera(host: "172.20.10.2", session: session)
        let s = try await cam.readSettings()
        XCTAssertEqual(s, CameraSettings(iso: 800, shutterAngle: 180, whiteBalanceK: 4300, tint: 3, aperture: "f/2.8", nd: nil))
    }

    func testReadSettingsThrowsWhenNothingAnswers() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        StubURLProtocol.handler = { _ in .init(status: 0, body: Data(), error: URLError(.timedOut)) }
        let cam = try BlackmagicCamera(host: "172.20.10.9", session: URLSession(configuration: config))
        do {
            _ = try await cam.readSettings()
            XCTFail("expected failure")
        } catch let e as BlackmagicCameraError {
            guard case .unreachable = e else { return XCTFail("\(e)") }
        }
    }
}
