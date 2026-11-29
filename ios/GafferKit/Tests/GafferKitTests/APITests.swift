import XCTest
@testable import GafferKit

func fixture(_ name: String) throws -> Data {
    let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

final class APIModelTests: XCTestCase {
    func testPlanDecodesWithUnknownFieldsAndOmittedOptionals() throws {
        let plan = try JSONDecoder().decode(Plan.self, from: fixture("plan"))
        XCTAssertEqual(plan.id, "plan_01")
        XCTAssertEqual(plan.placements.count, 3)
        let key = plan.placements[0]
        XCTAssertEqual(key.role, .key)
        XCTAssertEqual(key.modifier, "softbox")
        XCTAssertEqual(key.map, MapPoint(x: -0.6, y: -0.4, aimDeg: 55.5))
        XCTAssertEqual(key.setting.cctK, 3800)
        XCTAssertEqual(key.setting.gm, -5)
        let bg = plan.placements[1]
        XCTAssertNil(bg.modifier)
        XCTAssertNil(bg.map)
        XCTAssertEqual(bg.setting.mode, .hsi)
        XCTAssertEqual(bg.setting.brightness, 35, "fractional number rounds")
        XCTAssertEqual(bg.setting.hue, 185)
        XCTAssertNil(bg.setting.cctK)
        XCTAssertEqual(plan.placements[2].role, .other, "unknown role tolerated")
        XCTAssertEqual(plan.camera?.shutterAngle, 172.8)
        XCTAssertNil(plan.camera?.tint)
        XCTAssertNil(plan.cameraNote)
        XCTAssertEqual(plan.alternatives.map(\.title), ["Bright corporate", "Noir"])
        XCTAssertEqual(plan.warnings.count, 1)
        XCTAssertNotNil(ContractDate.parse(plan.createdAt))
    }

    func testMinimalPlan() throws {
        let plan = try JSONDecoder().decode(Plan.self, from: fixture("plan_minimal"))
        XCTAssertTrue(plan.placements.isEmpty)
        XCTAssertNil(plan.camera)
        XCTAssertNotNil(ContractDate.parse(plan.createdAt))
    }

    func testSessionDecodes() throws {
        let s = try JSONDecoder().decode(Session.self, from: fixture("session"))
        XCTAssertNil(s.name)
        XCTAssertNil(s.plan)
        XCTAssertEqual(s.lights.map(\.model), ["RGB660 PRO", "CB60 RGB"])
        XCTAssertEqual(s.lights[1].kind, .cob)
        XCTAssertEqual(s.media.map(\.kind), [.photo, .video, .frame])
        XCTAssertEqual(s.media[1].frames, 8)
        XCTAssertEqual(s.refinements.first?.adjustments.first?.brightness, 55)
        XCTAssertNil(s.refinements.first?.camera)
    }

    func testRefinementAndListAndHealth() throws {
        let r = try JSONDecoder().decode(Refinement.self, from: fixture("refinement"))
        XCTAssertTrue(r.done)
        XCTAssertEqual(r.camera?.nd, "ND 0.6")
        let list = try JSONDecoder().decode(SessionList.self, from: fixture("sessions"))
        XCTAssertEqual(list.sessions.map(\.id), ["sess_02", "sess_01"])
        XCTAssertNil(list.sessions[1].name)
        let h = try JSONDecoder().decode(Health.self, from: fixture("health"))
        XCTAssertEqual(h, Health(ok: true, version: "0.1.0"))
        let numeric = try JSONDecoder().decode(Health.self, from: Data(#"{"ok":true,"version":2}"#.utf8))
        XCTAssertEqual(numeric.version, "2.0")
    }

    func testMissingRequiredFieldFails() {
        let bad = Data(#"{"id":"r","createdAt":"x","assessment":"a"}"#.utf8) // no `done`
        XCTAssertThrowsError(try JSONDecoder().decode(Refinement.self, from: bad))
    }

    func testRequestEncodingOmitsNilOptionals() throws {
        let light = Light(id: "L1", name: "Big panel", model: "RGB660 PRO", kind: .panel, rgb: true, gm: false, cctMinK: 3200, cctMaxK: 5600)
        let body = try JSONEncoder().encode(PlanRequest(look: nil, lights: [light], notes: nil))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(obj.keys), ["lights"])
        let l = try XCTUnwrap((obj["lights"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(l.keys), ["id", "name", "model", "kind", "rgb", "gm", "cctMinK", "cctMaxK"])
        XCTAssertEqual(l["kind"] as? String, "panel")

        let setting = LightSetting(lightId: "L1", power: true, mode: .cct, brightness: 40, cctK: 4300)
        let refine = try JSONEncoder().encode(RefineRequest(frameMediaId: "m3", lightStates: [setting], feedback: "too flat"))
        let r = try XCTUnwrap(JSONSerialization.jsonObject(with: refine) as? [String: Any])
        XCTAssertEqual(Set(r.keys), ["frameMediaId", "lightStates", "feedback"])
        let st = try XCTUnwrap((r["lightStates"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(st.keys), ["lightId", "power", "mode", "brightness", "cctK"])
        XCTAssertEqual(st["mode"] as? String, "cct")

        // Provenance: both times as ISO 8601; a read time without settings is dropped.
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let timed = try JSONEncoder().encode(RefineRequest(frameMediaId: "m4", lightStates: [], camera: CameraSettings(iso: 800),
                                                           frameCapturedAt: at, cameraReadAt: at.addingTimeInterval(42)))
        let t = try XCTUnwrap(JSONSerialization.jsonObject(with: timed) as? [String: Any])
        XCTAssertEqual(t["frameCapturedAt"] as? String, "2027-01-15T08:00:00Z")
        XCTAssertEqual(t["cameraReadAt"] as? String, "2027-01-15T08:00:42Z")
        let noCamera = try JSONEncoder().encode(RefineRequest(frameMediaId: "m4", lightStates: [], cameraReadAt: at))
        XCTAssertNil((try JSONSerialization.jsonObject(with: noCamera) as? [String: Any])?["cameraReadAt"])

        var guide = GuideRequest(step: .balance, frame: Data([1]), lightStates: [])
        XCTAssertNil((try JSONSerialization.jsonObject(with: JSONEncoder().encode(guide)) as? [String: Any])?["source"])
        guide.source = .phone
        XCTAssertEqual((try JSONSerialization.jsonObject(with: JSONEncoder().encode(guide)) as? [String: Any])?["source"] as? String, "phone")
    }

    func testAlternativeLookText() {
        XCTAssertEqual(LookAlternative(title: "Noir", description: "Hard single source").lookText, "Noir: Hard single source")
    }
}

// MARK: Client against a stubbed URLSession

final class StubURLProtocol: URLProtocol {
    struct Stub {
        var status: Int
        var body: Data
        var error: URLError?
    }

    nonisolated(unsafe) static var handler: ((URLRequest) -> Stub)?
    nonisolated(unsafe) static var lastRequest: URLRequest?
    nonisolated(unsafe) static var lastBody: Data?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        StubURLProtocol.lastRequest = request
        StubURLProtocol.lastBody = request.httpBody ?? request.httpBodyStream.map(Self.drain)
        guard let stub = StubURLProtocol.handler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        if let e = stub.error {
            client?.urlProtocol(self, didFailWithError: e)
            return
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: stub.status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func drain(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }
}

final class GafferAPIClientTests: XCTestCase {
    var api: GafferAPI!

    override func setUp() {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        api = try! GafferAPI(baseURLString: "https://gaffer.example.ts.net:8451", session: URLSession(configuration: config))
        StubURLProtocol.handler = nil
        StubURLProtocol.lastRequest = nil
        StubURLProtocol.lastBody = nil
    }

    func testPlanRequestShapeAndTimeout() async throws {
        let planData = try fixture("plan")
        StubURLProtocol.handler = { _ in .init(status: 200, body: planData) }
        let light = Light(id: "L1", name: "Big panel", model: "RGB660 PRO", kind: .panel, rgb: true, gm: false, cctMinK: 3200, cctMaxK: 5600)
        let plan = try await api.plan(sessionId: "sess_01", PlanRequest(look: "moody", lights: [light]))
        XCTAssertEqual(plan.lookTitle, "Moody interview, warm key")
        let req = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.absoluteString, "https://gaffer.example.ts.net:8451/v1/sessions/sess_01/plan")
        // Longer than the server's own 240 s model deadline, so the phone never gives up first.
        XCTAssertEqual(req.timeoutInterval, 250)
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(sent["look"] as? String, "moody")
    }

    func testContractErrorBodyBecomesTypedError() async throws {
        let err = try fixture("error_no_media")
        StubURLProtocol.handler = { _ in .init(status: 409, body: err) }
        do {
            _ = try await api.plan(sessionId: "s", PlanRequest(lights: []))
            XCTFail("expected error")
        } catch let e as GafferAPIError {
            XCTAssertEqual(e, .server(status: 409, code: "no_media", message: "Upload at least one photo or video first."))
            XCTAssertTrue(e.userMessage.contains("scout photo"))
        }
    }

    func testNonContractErrorBody() async {
        StubURLProtocol.handler = { _ in .init(status: 502, body: Data("<html>Bad Gateway</html>".utf8)) }
        do {
            _ = try await api.health()
            XCTFail("expected error")
        } catch let e as GafferAPIError {
            guard case .http(502, let snippet) = e else { return XCTFail("\(e)") }
            XCTAssertTrue(snippet.contains("Bad Gateway"))
        } catch {
            XCTFail("\(error)")
        }
    }

    func testUnreachableMentionsTailscale() async {
        StubURLProtocol.handler = { _ in .init(status: 0, body: Data(), error: URLError(.cannotFindHost)) }
        do {
            _ = try await api.health()
            XCTFail("expected error")
        } catch let e as GafferAPIError {
            guard case .unreachable = e else { return XCTFail("\(e)") }
            XCTAssertTrue(e.userMessage.contains("Tailscale"))
        } catch {
            XCTFail("\(error)")
        }
    }

    func testBadResponseBody() async {
        StubURLProtocol.handler = { _ in .init(status: 200, body: Data(#"{"ok":"yes"}"#.utf8)) }
        do {
            _ = try await api.health()
            XCTFail("expected error")
        } catch let e as GafferAPIError {
            guard case .badResponse = e else { return XCTFail("\(e)") }
        } catch {
            XCTFail("\(error)")
        }
    }

    func testUploadSendsRawBytesWithQueryAndContentType() async throws {
        let media = try fixture("media")
        StubURLProtocol.handler = { _ in .init(status: 201, body: media) }
        let bytes = Data(repeating: 0xAB, count: 1000)
        let m = try await api.uploadMedia(sessionId: "sess_01", kind: .frame, source: .phone, contentType: .jpeg, body: .data(bytes))
        XCTAssertEqual(m.kind, .frame)
        let req = try XCTUnwrap(StubURLProtocol.lastRequest)
        let comps = try XCTUnwrap(URLComponents(url: req.url!, resolvingAgainstBaseURL: false))
        XCTAssertEqual(comps.path, "/v1/sessions/sess_01/media")
        XCTAssertEqual(Set(comps.queryItems ?? []), [URLQueryItem(name: "kind", value: "frame"), URLQueryItem(name: "source", value: "phone")])
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
        XCTAssertEqual(req.httpMethod, "POST")
        if let body = StubURLProtocol.lastBody, !body.isEmpty {
            XCTAssertEqual(body, bytes)
        }

        // A library photo: source unknown, so the parameter is left out.
        _ = try await api.uploadMedia(sessionId: "sess_01", kind: .frame, source: nil, contentType: .jpeg, body: .data(bytes))
        let unknown = try XCTUnwrap(URLComponents(url: XCTUnwrap(StubURLProtocol.lastRequest?.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(unknown.queryItems, [URLQueryItem(name: "kind", value: "frame")])
    }

    func testUploadTooLarge() async throws {
        StubURLProtocol.handler = { _ in .init(status: 413, body: Data(#"{"error":{"code":"too_large","message":"limit 25 MB"}}"#.utf8)) }
        do {
            _ = try await api.uploadMedia(sessionId: "s", kind: .photo, source: .phone, contentType: .jpeg, body: .data(Data([1])))
            XCTFail("expected error")
        } catch let e as GafferAPIError {
            XCTAssertEqual(e, .server(status: 413, code: "too_large", message: "limit 25 MB"))
        }
    }

    func testCancelledUploadMapsToCancelled() async throws {
        StubURLProtocol.handler = { _ in .init(status: 0, body: Data(), error: URLError(.cancelled)) }
        do {
            _ = try await api.uploadMedia(sessionId: "s", kind: .photo, source: .phone, contentType: .jpeg, body: .data(Data([1])))
            XCTFail("expected error")
        } catch let e as GafferAPIError {
            XCTAssertEqual(e, .cancelled)
        }
    }

    func testInvalidBaseURL() {
        XCTAssertThrowsError(try GafferAPI(baseURLString: "gaffer-host:8451"))
        XCTAssertThrowsError(try GafferAPI(baseURLString: "ftp://x"))
        XCTAssertNoThrow(try GafferAPI(baseURLString: " https://a.b:8451 "))
    }

    func testSessionsListAndGet() async throws {
        let list = try fixture("sessions")
        let sess = try fixture("session")
        StubURLProtocol.handler = { req in
            req.url!.path.hasSuffix("/v1/sessions") ? .init(status: 200, body: list) : .init(status: 200, body: sess)
        }
        let sessions = try await api.listSessions()
        XCTAssertEqual(sessions.count, 2)
        let s = try await api.session(id: "sess_01")
        XCTAssertEqual(s.id, "sess_01")
        XCTAssertEqual(StubURLProtocol.lastRequest?.timeoutInterval, GafferAPI.shortTimeout)
    }
}
