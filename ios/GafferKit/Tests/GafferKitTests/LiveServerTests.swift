import XCTest
@testable import GafferKit

/// Live integration test against the deployed server. Skipped unless GAFFER_LIVE_URL (and
/// GAFFER_LIVE_FIXTURES = directory holding still20.jpg, still100.jpg, clip.mp4) are set.
/// Must run from an owner device (the server answers /v1/* only to the owner's tailnet devices).
final class LiveServerTests: XCTestCase {
    private func lights() -> [Light] {
        [
            Light(id: UUID().uuidString, name: "Panel left", model: "RGB660 PRO", kind: .panel, rgb: true, gm: false, cctMinK: 3200, cctMaxK: 5600),
            Light(id: UUID().uuidString, name: "Panel right", model: "RGB660 PRO", kind: .panel, rgb: true, gm: false, cctMinK: 3200, cctMaxK: 5600),
            Light(id: UUID().uuidString, name: "COB", model: "CB60 RGB", kind: .cob, rgb: true, gm: true, cctMinK: 2700, cctMaxK: 6500),
        ]
    }

    func testLiveRoundTrip() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let urlString = env["GAFFER_LIVE_URL"], !urlString.isEmpty,
              let fixtures = env["GAFFER_LIVE_FIXTURES"], !fixtures.isEmpty else {
            throw XCTSkip("GAFFER_LIVE_URL / GAFFER_LIVE_FIXTURES not set")
        }
        let dir = URL(fileURLWithPath: fixtures)
        let api = try GafferAPI(baseURLString: urlString)

        // 1. health
        let health = try await api.health()
        XCTAssertTrue(health.ok)
        print("LIVE health ok=\(health.ok) version=\(health.version ?? "nil")")

        // 2. session with three lights
        let lights = lights()
        let created = try await api.createSession(CreateSessionRequest(name: "live-integration-test", lights: lights))
        XCTAssertEqual(created.lights.count, 3)
        XCTAssertEqual(created.lights.map(\.model), ["RGB660 PRO", "RGB660 PRO", "CB60 RGB"])
        XCTAssertEqual(created.lights[2].kind, .cob)
        XCTAssertTrue(created.lights[2].gm)
        let sid = created.id
        print("LIVE session \(sid)")

        // 3. uploads
        let photoData = try Data(contentsOf: dir.appendingPathComponent("still20.jpg"))
        let photo = try await api.uploadMedia(sessionId: sid, kind: .photo, source: .phone, contentType: .jpeg, body: .data(photoData))
        XCTAssertEqual(photo.kind, .photo)
        let video = try await api.uploadMedia(sessionId: sid, kind: .video, source: .phone, contentType: .mp4,
                                              body: .file(dir.appendingPathComponent("clip.mp4")))
        XCTAssertEqual(video.kind, .video)
        XCTAssertGreaterThan(video.frames, 1, "video should be reduced to several frames")
        print("LIVE uploaded photo=\(photo.id) video=\(video.id) frames=\(video.frames)")

        // 4. plan
        var t0 = Date()
        let plan = try await api.plan(sessionId: sid, PlanRequest(look: "moody interview, warm key, teal background accent", lights: lights))
        let planSecs = Date().timeIntervalSince(t0)
        print("LIVE plan lookTitle=\"\(plan.lookTitle)\" seconds=\(String(format: "%.1f", planSecs))")
        XCTAssertEqual(plan.placements.count, 3)
        XCTAssertEqual(Set(plan.placements.map(\.lightId)), Set(lights.map(\.id)), "exactly one placement per light")
        XCTAssertNotNil(ContractDate.parse(plan.createdAt))
        for p in plan.placements {
            let light = try XCTUnwrap(lights.first { $0.id == p.lightId })
            let s = p.setting
            XCTAssertEqual(s.lightId, light.id)
            XCTAssertTrue((0...100).contains(s.brightness), "brightness \(s.brightness)")
            if let k = s.cctK { XCTAssertTrue((light.cctMinK...light.cctMaxK).contains(k), "cctK \(k) outside \(light.name)") }
            if s.mode == .hsi { XCTAssertTrue(light.rgb) }
            if s.gm != nil { XCTAssertTrue(light.gm, "gm set on a light without gm") }
            if let g = s.gm { XCTAssertTrue((-50...50).contains(g)) }
            if let h = s.hue { XCTAssertTrue((0...360).contains(h)) }
            if let sat = s.saturation { XCTAssertTrue((0...100).contains(sat)) }
        }

        // 5. refine
        let frameData = try Data(contentsOf: dir.appendingPathComponent("still100.jpg"))
        let frame = try await api.uploadMedia(sessionId: sid, kind: .frame, source: .camera, contentType: .jpeg, body: .data(frameData))
        XCTAssertEqual(frame.kind, .frame)
        t0 = Date()
        let refinement = try await api.refine(sessionId: sid, RefineRequest(frameMediaId: frame.id,
                                                                            lightStates: plan.placements.map(\.setting),
                                                                            feedback: "faces look flat"))
        let refineSecs = Date().timeIntervalSince(t0)
        print("LIVE refine seconds=\(String(format: "%.1f", refineSecs)) done=\(refinement.done) adjustments=\(refinement.adjustments.count)")
        print("LIVE refine assessment: \(refinement.assessment)")
        XCTAssertFalse(refinement.assessment.isEmpty)
        XCTAssertNotNil(ContractDate.parse(refinement.createdAt))

        // 6. GET session + media JPEG
        let fetched = try await api.session(id: sid)
        XCTAssertEqual(fetched.plan, plan)
        XCTAssertEqual(fetched.refinements.count, 1)
        XCTAssertEqual(fetched.refinements.first, refinement)
        XCTAssertEqual(fetched.media.count, 3)
        let jpeg = try await api.mediaJPEG(sessionId: sid, mediaId: photo.id)
        XCTAssertGreaterThan(jpeg.count, 2)
        XCTAssertEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8], "media endpoint must return a JPEG")
        print("LIVE media jpeg bytes=\(jpeg.count)")

        // 7. error path. Server order (app.ts refine): parseRefineRequest (400 invalid_request) first, then
        // no_plan (409) BEFORE the unknown_media (404) frame lookup. A syntactically valid body with a
        // made-up frame id on a plan-less session therefore yields no_plan.
        let empty = try await api.createSession(CreateSessionRequest(name: "live-integration-noplan", lights: lights))
        do {
            _ = try await api.refine(sessionId: empty.id, RefineRequest(frameMediaId: "does-not-exist", lightStates: []))
            XCTFail("refine without a plan must fail")
        } catch let GafferAPIError.server(status, code, _) {
            XCTAssertEqual(status, 409)
            XCTAssertEqual(code, "no_plan")
            print("LIVE error path: status=\(status) code=\(code)")
        }
    }

    /// Live guide (contract "Live guide"): a position tick and a balance tick decode, and the typed errors
    /// no_plan, unknown_light, too_large (and busy, when two ticks overlap) come back as documented.
    /// Same env gate as above. `guide_timeout` can't be forced from a client; its mapping is unit-tested.
    func testLiveGuide() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let urlString = env["GAFFER_LIVE_URL"], !urlString.isEmpty,
              let fixtures = env["GAFFER_LIVE_FIXTURES"], !fixtures.isEmpty else {
            throw XCTSkip("GAFFER_LIVE_URL / GAFFER_LIVE_FIXTURES not set")
        }
        let dir = URL(fileURLWithPath: fixtures)
        let api = try GafferAPI(baseURLString: urlString)
        let lights = lights()
        let sid = try await api.createSession(CreateSessionRequest(name: "live-guide-test", lights: lights)).id
        let photo = try Data(contentsOf: dir.appendingPathComponent("still20.jpg"))
        _ = try await api.uploadMedia(sessionId: sid, kind: .photo, source: .phone, contentType: .jpeg, body: .data(photo))
        let plan = try await api.plan(sessionId: sid, PlanRequest(look: "moody interview, warm key", lights: lights))
        let order = plan.placements.map(\.role.rawValue).joined(separator: ",")
        print("LIVE guide plan order=\(order) lookFor=\(plan.placements.map { $0.lookFor ?? "-" })")
        let first = try XCTUnwrap(plan.placements.first { $0.role != .unused })

        let frame = try GuideFrameEncoder.jpeg(fromImageData: Data(contentsOf: dir.appendingPathComponent("still100.jpg")))
        let baseline = try GuideFrameEncoder.jpeg(fromImageData: photo)
        XCTAssertLessThanOrEqual(frame.count, GuideFrameEncoder.maxBytes)
        let states = plan.placements.map { p -> LightSetting in
            var s = p.setting
            s.power = p.lightId == first.lightId
            return s
        }

        // Position tick.
        var t0 = Date()
        let pos = try await api.guide(sessionId: sid, GuideRequest(step: .position, lightId: first.lightId, frame: frame, baseline: baseline,
                                                                  lightStates: states, feedback: "I can't go any higher"))
        print("LIVE guide position seconds=\(String(format: "%.1f", Date().timeIntervalSince(t0))) status=\(pos.status) say=\"\(pos.say)\" detail=\(pos.detail ?? "-") adjustments=\(pos.adjustments.count)")
        XCTAssertFalse(pos.say.isEmpty)
        XCTAssertLessThanOrEqual(pos.say.split(separator: " ").count, 14, "say is meant to be ≤ 12 words")
        XCTAssertTrue(pos.adjustments.allSatisfy { $0.lightId == first.lightId }, "position may only change this light")

        // Balance tick with history.
        t0 = Date()
        let bal = try await api.guide(sessionId: sid, GuideRequest(step: .balance, frame: frame, lightStates: plan.placements.map(\.setting),
                                                                  history: [GuideHistoryItem(status: pos.status, say: pos.say)]))
        print("LIVE guide balance seconds=\(String(format: "%.1f", Date().timeIntervalSince(t0))) status=\(bal.status) say=\"\(bal.say)\" adjustments=\(bal.adjustments.map { "\($0.lightId.prefix(4)) \($0.brightness)%" })")
        let known = Set(lights.map(\.id))
        XCTAssertTrue(bal.adjustments.allSatisfy { known.contains($0.lightId) })

        func expectError(_ code: String, status: Int, _ body: () async throws -> GuideTick) async {
            do {
                _ = try await body()
                XCTFail("expected \(code)")
            } catch let GafferAPIError.server(s, c, _) {
                XCTAssertEqual(c, code)
                XCTAssertEqual(s, status)
                print("LIVE guide error path: status=\(s) code=\(c)")
            } catch {
                XCTFail("expected \(code), got \(error)")
            }
        }
        await expectError("unknown_light", status: 404) {
            try await api.guide(sessionId: sid, GuideRequest(step: .position, lightId: "not-a-light", frame: frame, lightStates: []))
        }
        let oversized = Data((0..<400_000).map { UInt8(truncatingIfNeeded: $0 &* 2654435761) })
        await expectError("too_large", status: 413) {
            try await api.guide(sessionId: sid, GuideRequest(step: .balance, frame: oversized, lightStates: []))
        }
        let empty = try await api.createSession(CreateSessionRequest(name: "live-guide-noplan", lights: lights)).id
        await expectError("no_plan", status: 409) {
            try await api.guide(sessionId: empty, GuideRequest(step: .balance, frame: frame, lightStates: []))
        }

        // Two overlapping ticks: if they overlap on the server, the second is 409 busy.
        async let a = Result(asyncCatching: { try await api.guide(sessionId: sid, GuideRequest(step: .balance, frame: frame, lightStates: states)) })
        async let b = Result(asyncCatching: { try await api.guide(sessionId: sid, GuideRequest(step: .balance, frame: frame, lightStates: states)) })
        let (ra, rb) = await (a, b)
        for r in [ra, rb] {
            if case let .failure(e) = r {
                XCTAssertEqual((e as? GafferAPIError).flatMap { if case let .server(_, c, _) = $0 { return c } else { return nil } }, "busy", "\(e)")
            }
        }
        print("LIVE guide overlap: \([ra, rb].map { if case .success = $0 { return "ok" } else { return "busy" } })")
    }

    /// The real phone-side measurer against the real server: a frame whose light (measured against a light-off
    /// baseline) is opposite to the plan's intended key side must be answered "move" by the server itself (no
    /// model call, well under a second), naming the intended side; the matching frame must not be told it is on
    /// the wrong side. Without a baseline the same reading includes room light, so the server must not force it.
    func testLiveGuideMeasuredSide() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let urlString = env["GAFFER_LIVE_URL"], !urlString.isEmpty,
              let fixtures = env["GAFFER_LIVE_FIXTURES"], !fixtures.isEmpty else {
            throw XCTSkip("GAFFER_LIVE_URL / GAFFER_LIVE_FIXTURES not set")
        }
        let dir = URL(fileURLWithPath: fixtures)
        let api = try GafferAPI(baseURLString: urlString)
        let lights = lights()
        let sid = try await api.createSession(CreateSessionRequest(name: "live-measured-side-test", lights: lights)).id
        let photo = try Data(contentsOf: dir.appendingPathComponent("still20.jpg"))
        _ = try await api.uploadMedia(sessionId: sid, kind: .photo, source: .phone, contentType: .jpeg, body: .data(photo))
        let plan = try await api.plan(sessionId: sid, PlanRequest(
            look: "moody interview, warm soft key from camera-left, teal background accent", lights: lights))

        let key = try XCTUnwrap(plan.placements.first { $0.role == .key }, "plan has no key placement")
        guard let mapX = key.map?.x, abs(mapX) >= 0.2 else {
            XCTFail("the plan gave no usable intended side for the key (need map.x with |x| >= 0.2): \(key)")
            return
        }
        let intended = mapX < 0 ? "camera-left" : "camera-right"
        print("LIVE measured plan key map.x=\(mapX) intended=\(intended) position=\"\(key.position)\"")

        // Portrait (camera-left brighter, about 2.2x) and its mirror image, each encoded as the guide frame.
        let url = try XCTUnwrap(Bundle.module.url(forResource: "portrait_rembrandt", withExtension: "jpg", subdirectory: "Fixtures"))
        let original = try FrameMeasurer.image(Data(contentsOf: url))
        let mirror = FrameMeasurerTests.mirrored(original)
        let frames = [("original", original), ("mirror", mirror)]
        /// The same shot with the light off: only a dim, even room light is left. The shot averaged with its
        /// mirror (both sides lit alike), then darkened. Darkening alone would keep the light's lopsided shape in
        /// the baseline, which is what an exposure change looks like, and the phone rightly withholds that.
        func lightOff(_ img: CGImage) -> CGImage {
            let ctx = FrameMeasurerTests.context(img.width, img.height)
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
            ctx.setAlpha(0.5)
            ctx.draw(FrameMeasurerTests.mirrored(img), in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
            ctx.setAlpha(1)
            ctx.setFillColor(CGColor(gray: 0, alpha: 0.6))
            ctx.fill(CGRect(x: 0, y: 0, width: img.width, height: img.height))
            return ctx.makeImage()!
        }

        func litSide(_ m: FrameMeasure) -> String? {
            let l = m.lightLeft ?? m.left, r = m.lightRight ?? m.right
            guard m.face, let l, let r else { return nil }
            if l >= 1.25 * r && l >= 0.02 { return "camera-left" }
            if r >= 1.25 * l && r >= 0.02 { return "camera-right" }
            return nil
        }
        var measured: [(name: String, jpeg: Data, baseline: Data, m: FrameMeasure, side: String?)] = []
        for (name, img) in frames {
            let jpeg = try GuideFrameEncoder.jpeg(from: img), baseline = try GuideFrameEncoder.jpeg(from: lightOff(img))
            let m = try FrameMeasurer.measure(frame: try FrameMeasurer.image(jpeg), baseline: try FrameMeasurer.image(baseline))
            XCTAssertNotNil(m.lightLeft, "\(name): the light-off baseline gives the light's own numbers")
            let side = litSide(m)
            print("LIVE measured \(name): face=\(m.face) left=\(m.left.map { String(format: "%.4f", $0) } ?? "-") right=\(m.right.map { String(format: "%.4f", $0) } ?? "-") clipped=\(m.clipped.map { String(format: "%.4f", $0) } ?? "-") litSide=\(side ?? "none") bytes=\(jpeg.count)")
            measured.append((name, jpeg, baseline, m, side))
        }
        let matching = try XCTUnwrap(measured.first { $0.side == intended }, "no frame measured lit on the intended side \(intended)")
        let opposite = try XCTUnwrap(measured.first { $0.side != nil && $0.side != intended }, "no frame measured lit on the opposite side")

        let states = plan.placements.map(\.setting)
        func tick(_ f: (name: String, jpeg: Data, baseline: Data, m: FrameMeasure, side: String?), withMeasured: Bool,
                  withBaseline: Bool = true) async throws -> (GuideTick, Double) {
            let t0 = Date()
            var m = f.m
            if !withBaseline { m.lightLeft = nil; m.lightRight = nil; m.lightTop = nil; m.lightBottom = nil }
            let r = try await api.guide(sessionId: sid, GuideRequest(step: .position, lightId: key.lightId, frame: f.jpeg,
                                                                     baseline: withBaseline ? f.baseline : nil,
                                                                     measured: withMeasured ? m : nil, lightStates: states))
            return (r, Date().timeIntervalSince(t0))
        }

        // Opposite side: answered by the server itself.
        let (opp, oppSecs) = try await tick(opposite, withMeasured: true)
        print("LIVE measured OPPOSITE (\(opposite.name)): status=\(opp.status) say=\"\(opp.say)\" detail=\(opp.detail ?? "-") ms=\(Int(oppSecs * 1000))")
        XCTAssertEqual(opp.status, .move)
        XCTAssertTrue(opp.say.lowercased().contains(intended), "say should name \(intended): \(opp.say)")
        XCTAssertLessThan(oppSecs, 1.0, "answered without the model: \(Int(oppSecs * 1000)) ms")

        // Matching side: must not be called wrong-sided.
        let (mat, matSecs) = try await tick(matching, withMeasured: true)
        print("LIVE measured MATCHING (\(matching.name)): status=\(mat.status) say=\"\(mat.say)\" detail=\(mat.detail ?? "-") seconds=\(String(format: "%.2f", matSecs))")
        let text = (mat.say + " " + (mat.detail ?? "")).lowercased()
        XCTAssertFalse(text.contains("wrong side") || text.contains("other side"), "matching frame called wrong-sided: \(text)")

        // No baseline: the whole-face reading may be room light, so it goes to the model instead of being forced.
        let (frameOnly, frameOnlySecs) = try await tick(opposite, withMeasured: true, withBaseline: false)
        print("LIVE measured OPPOSITE without baseline: status=\(frameOnly.status) say=\"\(frameOnly.say)\" detail=\(frameOnly.detail ?? "-") seconds=\(String(format: "%.2f", frameOnlySecs))")
        XCTAssertFalse(frameOnly.detail?.hasPrefix("Measured on the phone:") ?? false, "a whole-face reading must not get the deterministic answer: \(frameOnly.detail ?? "-")")

        // Exposure-only: the frame lit on the opposite side, then the same frame 1.3× brighter (the camera's
        // exposure rose, no light changed). As phone measures it, it must not get the deterministic answer.
        let brighter = FrameMeasurerTests.relit(try FrameMeasurer.image(opposite.jpeg)) { _, _, v in v * 1.3 }
        let brighterJpeg = try GuideFrameEncoder.jpeg(from: brighter)
        let exposureOnly = try FrameMeasurer.measure(frame: try FrameMeasurer.image(brighterJpeg), baseline: try FrameMeasurer.image(opposite.jpeg))
        print("LIVE measured exposure-only (\(opposite.name) ×1.3): \(FrameMeasurerTests.describe(exposureOnly)) | \(exposureOnly.summary.text)")
        XCTAssertNil(exposureOnly.lightLeft, "an exposure rise alone is not this light")
        let (exp, expSecs) = try await tick((opposite.name, brighterJpeg, opposite.jpeg, exposureOnly, nil), withMeasured: true)
        print("LIVE measured exposure-only: status=\(exp.status) say=\"\(exp.say)\" detail=\(exp.detail ?? "-") seconds=\(String(format: "%.2f", expSecs))")
        XCTAssertFalse(exp.detail?.hasPrefix("Measured on the phone:") ?? false, "an exposure-only pair must not get the deterministic answer: \(exp.detail ?? "-")")

        // Informational: the opposite frame without `measured`.
        let (bare, bareSecs) = try await tick(opposite, withMeasured: false)
        print("LIVE measured OPPOSITE without measured: status=\(bare.status) say=\"\(bare.say)\" seconds=\(String(format: "%.2f", bareSecs))")
    }
}

extension Result where Failure == Error {
    init(asyncCatching body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
