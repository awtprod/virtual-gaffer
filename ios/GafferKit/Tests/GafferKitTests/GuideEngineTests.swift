import XCTest
@testable import GafferKit

struct FakeLightError: Error, LocalizedError {
    var errorDescription: String? { "no answer over Bluetooth" }
}

@MainActor
final class FakeLights: GuideLightControl {
    var connected: Set<String>
    var current: [String: LightSetting] = [:]
    var applied: [LightSetting] = []
    var failing: Set<String> = []

    init(connected: Set<String>) { self.connected = connected }

    func isConnected(_ lightId: String) -> Bool { connected.contains(lightId) }
    func currentSetting(_ lightId: String) -> LightSetting? { current[lightId] }
    func apply(_ setting: LightSetting) async throws {
        applied.append(setting)
        await Task.yield()
        if failing.contains(setting.lightId) { throw FakeLightError() }
        current[setting.lightId] = setting
    }
}

@MainActor
final class FakeFrames: GuideFrameProvider {
    var grabs = 0
    var failures = 0
    func guideFrameJPEG() async throws -> Data {
        grabs += 1
        if failures > 0 {
            failures -= 1
            throw GuideFrameError.unreadable
        }
        return Data([0xFF, 0xD8, UInt8(grabs % 256)])
    }
}

@MainActor
final class FakeVoice: GuideVoice {
    var spoken: [String] = []
    var cues: [GuideCue] = []
    var stops = 0
    func speak(_ line: String) async { spoken.append(line) }
    func cue(_ cue: GuideCue) { cues.append(cue) }
    func stop() { stops += 1 }
}

/// Virtual time: sleeps advance it instantly (and honour cancellation).
final class FakeClock: WriteClock, @unchecked Sendable {
    private let lock = NSLock()
    private var t: Duration = .zero
    private var _sleeps: [Duration] = []
    var sleeps: [Duration] { lock.lock(); defer { lock.unlock() }; return _sleeps }
    func now() -> Duration { lock.lock(); defer { lock.unlock() }; return t }
    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        lock.withLock { t += duration; _sleeps.append(duration) }
        await Task.yield()
        try Task.checkCancellation()
    }
}

/// Lets a scripted server answer change which lights are connected, and count balance requests.
@MainActor
final class LightsBox {
    var lights: FakeLights?
    var balances = 0
    func setFailing(_ ids: Set<String>) { lights?.failing = ids }
    func setConnected(_ id: String, _ on: Bool) {
        if on { lights?.connected.insert(id) } else { lights?.connected.remove(id) }
    }
    func nextBalance() -> Int {
        balances += 1
        return balances
    }
}

actor ScriptServer {
    typealias Responder = @Sendable (GuideRequest, Int) async throws -> GuideTick
    private(set) var requests: [GuideRequest] = []
    private(set) var cancelled = 0
    private let responder: Responder

    init(_ responder: @escaping Responder) { self.responder = responder }

    func handle(_ r: GuideRequest) async throws -> GuideTick {
        requests.append(r)
        let n = requests.count
        do {
            return try await responder(r, n)
        } catch is CancellationError {
            cancelled += 1
            throw GafferAPIError.cancelled
        }
    }

    /// Suspends until the calling task is cancelled.
    static func hold() async throws -> GuideTick {
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
}

@MainActor
final class GuideEngineTests: XCTestCase {
    let names = ["K": "Key light", "F": "Fill", "B": "Back", "U": "Spare"]

    func plan() -> Plan {
        func s(_ id: String, _ b: Int, power: Bool = true) -> LightSetting { LightSetting(lightId: id, power: power, mode: .cct, brightness: b, cctK: 4300) }
        return Plan(id: "p", createdAt: "2026-11-28T00:00:00Z", lookTitle: "t", summary: "s", placements: [
            Placement(lightId: "K", role: .key, position: "left 45°", lookFor: "far cheek lit", setting: s("K", 70)),
            Placement(lightId: "F", role: .fill, position: "right", setting: s("F", 20)),
            Placement(lightId: "B", role: .back, position: "behind", setting: s("B", 40)),
            Placement(lightId: "U", role: .unused, position: "off", setting: s("U", 0, power: false)),
        ], steps: [], alternatives: [], warnings: [])
    }

    struct Rig {
        let engine: GuideEngine
        let lights: FakeLights
        let frames: FakeFrames
        let voice: FakeVoice
        let clock: FakeClock
        let server: ScriptServer
    }

    func rig(connected: Set<String> = ["K", "F", "U"], config: GuideConfig = GuideConfig(), measure: GuideMeasure? = nil,
             _ responder: @escaping ScriptServer.Responder) -> Rig {
        let lights = FakeLights(connected: connected)
        lights.current["U"] = LightSetting(lightId: "U", power: true, mode: .cct, brightness: 50, cctK: 5600)
        let frames = FakeFrames()
        let voice = FakeVoice()
        let clock = FakeClock()
        let server = ScriptServer(responder)
        let engine = GuideEngine(plan: plan(), names: names, lights: lights, frames: frames, voice: voice,
                                 call: { try await server.handle($0) }, measure: measure, clock: clock, config: config)
        return Rig(engine: engine, lights: lights, frames: frames, voice: voice, clock: clock, server: server)
    }

    func waitFor(_ what: String = "", timeout: TimeInterval = 5, _ cond: @escaping () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    nonisolated static func tick(_ status: GuideStatus, _ say: String = "Raise it a foot", _ adj: [LightSetting] = []) -> GuideTick {
        GuideTick(status: status, say: say, detail: "d", adjustments: adj)
    }

    // MARK: Full run

    func testOrderSoloLockAndBalanceEndToEnd() async throws {
        let r = rig { req, _ in
            switch req.step {
            case .position:
                switch req.history?.count ?? 0 {
                case 0: return Self.tick(.move, "Bring it closer")
                default: return Self.tick(.good, "Good. Hold there.")
                }
            case .balance:
                if (req.history?.count ?? 0) == 0 {
                    return Self.tick(.move, "Key is hot. Bringing it down.",
                                     [LightSetting(lightId: "K", power: true, mode: .cct, brightness: 60, cctK: 4300)])
                }
                return Self.tick(.good, "Looks right.")
            }
        }
        r.engine.start()
        try await waitFor("finish") { r.engine.state.phase == .finished && !r.engine.isRunning }

        let reqs = await r.server.requests
        XCTAssertEqual(reqs.map(\.step), [.position, .position, .position, .position, .position, .position, .balance, .balance, .balance])
        XCTAssertEqual(reqs.prefix(6).map { $0.lightId ?? "-" }, ["K", "K", "K", "F", "F", "F"], "plan order; Back skipped (not connected)")
        XCTAssertNil(reqs[0].history)
        XCTAssertEqual(reqs[2].history?.count, 2)
        XCTAssertNil(reqs[3].history, "history restarts for the next light")
        XCTAssertNotNil(reqs[0].baselineJpegBase64, "baseline sent for the soloed light")
        XCTAssertNil(reqs[6].lightId)
        XCTAssertNil(reqs[6].baselineJpegBase64)
        XCTAssertEqual(reqs[0].lightStates.map(\.lightId).sorted(), ["F", "K", "U"], "lightStates = known settings of plan lights")

        // Solo for the key: fill, key and the unused light off, then the key on — before the first key request.
        let soloK = Array(r.lights.applied.prefix(4))
        XCTAssertEqual(Set(soloK.prefix(3).map(\.lightId)), ["K", "F", "U"])
        XCTAssertTrue(soloK.prefix(3).allSatisfy { !$0.power })
        XCTAssertEqual(soloK[3].lightId, "K")
        XCTAssertTrue(soloK[3].power)
        XCTAssertEqual(soloK[3].brightness, 70)
        XCTAssertFalse(r.lights.applied.contains { $0.lightId == "B" }, "a light that isn't connected is never sent anything")

        let st = r.engine.state
        XCTAssertEqual(st.lights.map(\.status), [.set, .set, .skipped("not connected")])
        XCTAssertTrue(st.lightIssues.contains("Back: not connected"))
        XCTAssertTrue(r.voice.spoken.contains("Back isn't connected. Skipping it."))
        XCTAssertTrue(r.voice.spoken.contains("Key light is set"))
        XCTAssertTrue(r.voice.spoken.contains("Fill is set"))
        XCTAssertEqual(r.voice.cues.filter { $0 == .locked }.count, 2)
        XCTAssertEqual(r.voice.spoken.last, "You're lit.")
        XCTAssertEqual(r.voice.cues.last, .finished)
        XCTAssertEqual(st.outcome, .lit)

        // Balance: both set lights on, the adjustment applied without asking and logged.
        XCTAssertEqual(st.changes.map(\.text), ["Key light 70 → 60 %"])
        XCTAssertEqual(r.lights.current["K"]?.brightness, 60)
        XCTAssertEqual(r.lights.current["F"]?.power, true)
        XCTAssertEqual(r.engine.finalSettings.map(\.brightness), [60, 20])
        XCTAssertFalse(r.engine.isRunning)

        // Undo reverts the last change on the light.
        let undoError = await r.engine.undoLastChange()
        XCTAssertNil(undoError)
        XCTAssertEqual(r.lights.current["K"]?.brightness, 70)
        XCTAssertEqual(r.engine.state.changes.first?.undone, true)
    }

    func testMeasurementGoesOutWithEveryTickAndIsShownWithItsAnswer() async throws {
        let seen = MeasureLog()
        let measured = FrameMeasure(face: true, left: 0.3, right: 0.1, faceBox: FaceBox(x: 0.4, y: 0.2, w: 0.2, h: 0.3))
        let r = rig(connected: ["K"], measure: { frame, baseline, _ in
            let n = await seen.add(frame: frame, baseline: baseline)
            return n == 2 ? .skipped("took longer than 300 ms") : .measured(measured, ms: 12)
        }) { req, n in
            req.step == .position ? Self.tick(n < 3 ? .move : .good, "s\(n)") : Self.tick(.good, "ok")
        }
        r.engine.start()
        try await waitFor("key set") { r.engine.state.lights[0].status == .set }
        r.engine.stop()
        let reqs = await r.server.requests
        XCTAssertEqual(reqs[0].measured, measured)
        XCTAssertNil(reqs[1].measured, "a skipped measurement is left out, the tick still goes")
        XCTAssertEqual(reqs[2].measured, measured)
        let calls = await seen.calls
        XCTAssertEqual(calls.count, reqs.count, "measured once per tick")
        XCTAssertEqual(calls[0].frame.base64EncodedString(), reqs[0].frameJpegBase64, "the frame that is sent is the one measured")
        XCTAssertEqual(calls[0].baseline?.base64EncodedString(), reqs[0].baselineJpegBase64, "with the light's baseline")
    }

    /// VG-05: the face measured on one tick is handed to the next measurement, so the measurer can follow it.
    func testSubjectFromTheLastMeasurementGoesToTheNext() async throws {
        let seen = MeasureLog()
        let boxes = [FaceBox(x: 0.4, y: 0.2, w: 0.2, h: 0.3), FaceBox(x: 0.42, y: 0.2, w: 0.2, h: 0.3)]
        let r = rig(connected: ["K"], measure: { frame, baseline, subject in
            let n = await seen.add(frame: frame, baseline: baseline, subject: subject)
            switch n {
            case 1: return .measured(FrameMeasure(face: true, left: 0.3, right: 0.1, faceBox: boxes[0]), ms: 1)
            case 2: return .skipped("More than one face in frame; not sure which is the subject.")
            case 3: return .measured(.noFace, ms: 1)
            default: return .measured(FrameMeasure(face: true, left: 0.3, right: 0.1, faceBox: boxes[1]), ms: 1)
            }
        }) { req, n in
            req.step == .position ? Self.tick(n < 5 ? .move : .good, "s\(n)") : Self.tick(.good, "ok")
        }
        r.engine.start()
        try await waitFor("key set") { r.engine.state.lights[0].status == .set }
        r.engine.stop()
        let subjects = await seen.calls.map(\.subject)
        XCTAssertNil(subjects[0])
        XCTAssertEqual(subjects[1], boxes[0])
        XCTAssertEqual(subjects[2], boxes[0], "a skipped (ambiguous) tick keeps the subject")
        XCTAssertEqual(subjects[3], boxes[0], "a tick with no face keeps the subject")
        XCTAssertEqual(subjects[4], boxes[1], "it follows the subject as it moves")
    }

    /// VG-02: a light that is started again (resume, Back) gets a new light-off frame, not the old one.
    func testBaselineIsRetakenWhenALightIsStartedAgain() async throws {
        let seen = MeasureLog()
        let r = rig(connected: ["K"], measure: { frame, baseline, _ in
            _ = await seen.add(frame: frame, baseline: baseline)
            return .skipped("test")
        }) { _, _ in try await ScriptServer.hold() }
        r.engine.start()
        try await waitFor("first tick") { r.frames.grabs >= 2 }
        try await waitRequests(r.server, "first request") { $0.count >= 1 }
        r.engine.pause()
        r.engine.resume()
        try await waitRequests(r.server, "request after resume") { $0.count >= 2 }
        r.engine.stop()
        let reqs = await r.server.requests
        let first = try XCTUnwrap(reqs[0].baselineJpegBase64), second = try XCTUnwrap(reqs[1].baselineJpegBase64)
        XCTAssertNotEqual(first, second, "the baseline was taken again after resuming")
        let calls = await seen.calls
        XCTAssertEqual(calls.last?.baseline?.base64EncodedString(), second, "the new baseline is the one measured against")
    }

    func testMeasurementOnScreenFollowsTheAnswer() async throws {
        let r = rig(connected: ["K"], measure: { _, _, _ in .measured(FrameMeasure(face: true, left: 0.1, right: 0.4), ms: 5) }) { _, _ in
            Self.tick(.move, "Swing it round")
        }
        r.engine.freezeWhen = { $0.indicator == .move }
        XCTAssertNil(r.engine.state.measure)
        r.engine.start()
        try await waitFor("first answer") { !r.engine.isRunning }
        XCTAssertEqual(r.engine.state.measure?.measure?.summary.text, "Measured: camera-right side 4.0× brighter")
    }

    func testLockNeedsTwoConsecutiveGood() async throws {
        let seq: [GuideStatus] = [.move, .good, .cantTell, .good, .move, .good, .good]
        let r = rig(connected: ["K"]) { req, n in
            req.step == .position ? Self.tick(seq[min(n - 1, seq.count - 1)], "say \(n)") : Self.tick(.good, "ok")
        }
        r.engine.start()
        try await waitFor("key set") { r.engine.state.lights[0].status == .set }
        let n = await r.server.requests.filter { $0.lightId == "K" }.count
        XCTAssertEqual(n, 7, "good/cant_tell/good does not lock; good,good does")
        r.engine.stop()
    }

    func testFeedbackGoesOutOnceOnTheNextTick() async throws {
        let r = rig(connected: ["K"]) { _, n in Self.tick(n < 3 ? .move : .good, "s\(n)") }
        r.engine.sendFeedback("  can't go higher ")
        XCTAssertEqual(r.engine.state.pendingFeedback, "can't go higher")
        r.engine.start()
        try await waitFor { r.engine.state.lights[0].status == .set }
        let reqs = await r.server.requests
        XCTAssertEqual(reqs[0].feedback, "can't go higher")
        XCTAssertNil(reqs[1].feedback)
        XCTAssertNil(r.engine.state.pendingFeedback)
        r.engine.stop()
    }

    func testHistoryIsTheLastSixOfThisStep() async throws {
        let r = rig(connected: ["K"]) { _, n in n <= 10 ? Self.tick(.move, "m\(n)") : Self.tick(.good, "g\(n)") }
        r.engine.start()
        try await waitFor { r.engine.state.lights[0].status == .set }
        let reqs = await r.server.requests
        for q in reqs { XCTAssertLessThanOrEqual(q.history?.count ?? 0, 6) }
        XCTAssertEqual(reqs[10].history?.map(\.say), ["m5", "m6", "m7", "m8", "m9", "m10"], "oldest first")
        r.engine.stop()
    }

    func testRepeatedLineIsSpokenTwiceThenTicks() async throws {
        let r = rig(connected: ["K"]) { _, n in n <= 4 ? Self.tick(.move, "Raise it a foot.") : Self.tick(.good, "Good.") }
        r.engine.start()
        try await waitFor { r.engine.state.lights[0].status == .set }
        XCTAssertEqual(r.voice.spoken.filter { $0 == "Raise it a foot." }.count, 2)
        XCTAssertEqual(r.voice.cues.filter { $0 == .tick }.count, 2)
        r.engine.stop()
    }

    func testSpeechDeduperPolicy() {
        var d = SpeechDeduper()
        XCTAssertEqual(d.decide("Raise it a foot."), .speak)
        XCTAssertEqual(d.decide("raise it a foot"), .speak, "one repeat allowed (punctuation/case ignored)")
        XCTAssertEqual(d.decide("Raise it  a foot!"), .tick)
        XCTAssertEqual(d.decide("Raise it a foot"), .tick)
        XCTAssertEqual(d.decide("Lower it"), .speak)
        XCTAssertEqual(d.decide("Raise it a foot"), .speak)
        XCTAssertEqual(d.decide(""), .tick)
    }

    func testTickPacingWaitsAtLeastASecondAfterTheAnswer() async throws {
        let r = rig(connected: ["K"]) { _, n in Self.tick(n < 4 ? .move : .good, "s\(n)") }
        r.engine.start()
        try await waitFor { r.engine.state.lights[0].status == .set }
        XCTAssertTrue(r.clock.sleeps.contains(.seconds(1)), "\(r.clock.sleeps)")
        r.engine.stop()
    }

    // MARK: Errors

    func testServerLossBacksOffSaysItOnceAndRecovers() async throws {
        let r = rig(connected: ["K"]) { _, n in
            if n <= 4 { throw GafferAPIError.unreachable(urlErrorCode: URLError.notConnectedToInternet.rawValue, detail: "offline") }
            return Self.tick(.good, "Good.")
        }
        r.engine.start()
        try await waitFor("recovered") { r.engine.state.lights[0].status == .set }
        XCTAssertNil(r.engine.state.problem)
        XCTAssertEqual(r.voice.spoken.filter { $0 == "I lost the server." }.count, 1)
        let backoffs = r.clock.sleeps.filter { $0 >= .seconds(2) }
        XCTAssertEqual(backoffs, [.seconds(2), .seconds(4), .seconds(8)], "1 s, 2 s, 4 s, 8 s backoff (1 s also used for pacing)")
        r.engine.stop()
    }

    func testBusyRetriesQuietly() async throws {
        let r = rig(connected: ["K"]) { _, n in
            if n <= 2 { throw GafferAPIError.server(status: 409, code: "busy", message: "one at a time") }
            return Self.tick(.good, "Good.")
        }
        r.engine.start()
        try await waitFor { r.engine.state.lights[0].status == .set }
        XCTAssertFalse(r.voice.spoken.contains("I lost the server."))
        XCTAssertNil(r.engine.state.problem)
        r.engine.stop()
    }

    func testNoPlanStopsWithAReason() async throws {
        let r = rig { _, _ in throw GafferAPIError.server(status: 409, code: "no_plan", message: "no plan") }
        r.engine.start()
        try await waitFor { r.engine.state.phase == .finished }
        guard case let .failed(why)? = r.engine.state.outcome else { return XCTFail("\(String(describing: r.engine.state.outcome))") }
        XCTAssertTrue(why.contains("plan"))
        let count = await r.server.requests.count
        XCTAssertEqual(count, 1)
    }

    func testUnknownLightIsSkippedByName() async throws {
        let r = rig { req, _ in
            if req.lightId == "K" { throw GafferAPIError.server(status: 404, code: "unknown_light", message: "K?") }
            return Self.tick(.good, "Good.")
        }
        r.engine.start()
        try await waitFor { r.engine.state.lights[1].status == .set }
        XCTAssertEqual(r.engine.state.lights[0].status, .skipped("not in the server's plan"))
        XCTAssertTrue(r.voice.spoken.contains("The plan doesn't have Key light. Skipping it."))
        r.engine.stop()
    }

    func testLightThatFailsDuringSoloIsReportedNotSilentlySkipped() async throws {
        let r = rig(connected: ["K", "F"]) { _, _ in Self.tick(.good, "Good.") }
        r.lights.failing = ["K"]
        r.engine.start()
        try await waitFor { r.engine.state.lights[1].status == .set }
        XCTAssertEqual(r.engine.state.lights[0].status, .skipped("didn't respond"))
        XCTAssertTrue(r.engine.state.lightIssues.contains { $0.hasPrefix("Key light didn't respond") }, "\(r.engine.state.lightIssues)")
        XCTAssertTrue(r.voice.spoken.contains("Key light isn't responding. Skipping it."))
        r.engine.stop()
    }

    func testMissingPictureIsReportedAndRetried() async throws {
        let r = rig(connected: ["K"]) { _, _ in Self.tick(.good, "Good.") }
        r.frames.failures = 3 // baseline grab + two ticks
        r.engine.start()
        try await waitFor { r.engine.state.lights[0].status == .set }
        XCTAssertTrue(r.voice.spoken.contains("I can't see the picture."))
        r.engine.stop()
    }

    // MARK: Balance cap

    func testBalanceStopsAfterTwentyTicks() async throws {
        let r = rig(connected: ["K"]) { req, n in
            if req.step == .position { return Self.tick(.good, "Good.") }
            return Self.tick(.move, "Nudge \(n)", [LightSetting(lightId: "K", power: true, mode: .cct, brightness: 50 + n % 7, cctK: 4300)])
        }
        r.engine.start()
        try await waitFor { r.engine.state.phase == .finished }
        XCTAssertEqual(r.engine.state.balanceTicks, 20)
        guard case .gaveUp? = r.engine.state.outcome else { return XCTFail("\(String(describing: r.engine.state.outcome))") }
        XCTAssertEqual(r.voice.spoken.last, "That's as close as I can get. Check the values.")
    }

    func testBalanceStopsAfterTheTimeCap() async throws {
        var config = GuideConfig()
        config.balanceMaxTicks = 1000
        config.balanceMaxDuration = .seconds(10)
        let r = rig(connected: ["K"], config: config) { req, _ in
            req.step == .position ? Self.tick(.good, "Good.") : Self.tick(.move, "Not yet")
        }
        r.engine.start()
        try await waitFor { r.engine.state.phase == .finished }
        XCTAssertLessThan(r.engine.state.balanceTicks, 15)
        guard case let .gaveUp(why)? = r.engine.state.outcome else { return XCTFail() }
        XCTAssertTrue(why.contains("10 seconds"), why)
    }

    /// A call or a lock pauses the guide; that time must not use up the balance time cap.
    func testPausedTimeDoesNotCountAgainstTheBalanceTimeCap() async throws {
        var config = GuideConfig()
        config.balanceMaxTicks = 1000
        config.balanceMaxDuration = .seconds(10)
        let r = rig(connected: ["K"], config: config) { req, _ in
            if req.step == .position { return Self.tick(.good, "Good.") }
            return try await ScriptServer.hold()
        }
        r.engine.start()
        try await waitRequests(r.server, "first balance request") { $0.contains { $0.step == .balance } }
        let before = await r.server.requests.count
        r.engine.pause()
        try await r.clock.sleep(for: .seconds(90))
        r.engine.resume()
        try await waitRequests(r.server, "a balance request after resume") { $0.count > before }
        XCTAssertEqual(r.engine.state.phase, .balance)
        XCTAssertNil(r.engine.state.outcome)
        r.engine.stop()
    }

    /// A set light that dropped out is named, is not written to, and is turned on when it is back.
    func testSetLightOfflineAtBalanceIsReportedAndTurnedOnWhenItReturns() async throws {
        let box = LightsBox()
        var config = GuideConfig()
        config.balanceMaxTicks = 1000
        config.balanceMaxDuration = .seconds(100_000)
        let r = rig(connected: ["K", "F"], config: config) { req, n in
            if req.step == .position {
                // The key is already set and switched off for the fill's solo when it drops out.
                if req.lightId == "F" { await box.setConnected("K", false) }
                return Self.tick(.good, "Good.")
            }
            let balance = await box.nextBalance()
            if balance == 1 {
                return Self.tick(.move, "Not yet", [LightSetting(lightId: "K", power: true, mode: .cct, brightness: 55, cctK: 4300)])
            }
            if balance == 2 { await box.setConnected("K", true) }
            return Self.tick(.move, "Not yet \(n)")
        }
        box.lights = r.lights
        r.engine.start()
        try await waitFor("key back on") { box.balances >= 3 && r.lights.current["K"]?.power == true }
        XCTAssertTrue(r.engine.state.lightIssues.contains("Key light is not connected, so it is still off."), "\(r.engine.state.lightIssues)")
        XCTAssertTrue(r.engine.state.lightIssues.contains("Key light is not connected, so its values were not changed."), "\(r.engine.state.lightIssues)")
        XCTAssertFalse(r.lights.applied.contains { $0.lightId == "K" && $0.brightness == 55 }, "no write to a light that is offline")
        XCTAssertEqual(r.lights.current["K"]?.brightness, 70, "it comes back at its set value")
        r.engine.stop()
    }

    func waitRequests(_ server: ScriptServer, _ what: String, timeout: TimeInterval = 5, _ cond: @escaping ([GuideRequest]) -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond(await server.requests) {
            if Date() > end { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    /// VG-07: a set light that is connected but rejects the balance switch-on is retried, and balance does not
    /// finish while it is off.
    func testBalanceDoesNotFinishWhileASetLightDidNotSwitchOn() async throws {
        let box = LightsBox()
        var config = GuideConfig()
        config.balanceMaxTicks = 1000
        config.balanceMaxDuration = .seconds(100_000)
        let r = rig(connected: ["K", "F"], config: config) { req, _ in
            if req.step == .position {
                // The key is set and was switched off for the fill's solo; now it stops taking writes, so
                // balance's switch-on fails although it is still connected.
                if req.lightId == "F" { await box.setFailing(["K"]) }
                return Self.tick(.good, "Good.")
            }
            // The key takes the switch-on again from the fifth balance check on.
            if await box.nextBalance() == 5 { await box.setFailing([]) }
            return Self.tick(.good, "Looks right.")
        }
        box.lights = r.lights
        r.engine.start()
        try await waitFor("finished") { r.engine.state.phase == .finished }
        XCTAssertEqual(r.engine.state.outcome, .lit)
        XCTAssertGreaterThanOrEqual(box.balances, 6, "not finished on good ticks while the key was off")
        XCTAssertEqual(r.lights.current["K"]?.power, true, "the key was retried and is on")
        XCTAssertTrue(r.voice.spoken.contains("Key light is still off."), "\(r.voice.spoken)")
        XCTAssertEqual(r.engine.state.lightIssues.filter { $0.hasPrefix("Key light didn't respond") }.count, 1, "reported once, not every retry: \(r.engine.state.lightIssues)")
    }

    func testBalanceGivesUpNamingASetLightThatNeverCameOn() async throws {
        var config = GuideConfig()
        config.balanceMaxTicks = 6
        let box = LightsBox()
        let r = rig(connected: ["K", "F"], config: config) { req, _ in
            if req.lightId == "F" { await box.setFailing(["K"]) }
            return Self.tick(.good, "Looks right.")
        }
        box.lights = r.lights
        r.engine.start()
        try await waitFor("finished") { r.engine.state.phase == .finished }
        XCTAssertEqual(r.engine.state.outcome, .gaveUp("Stopped after 6 checks without a match. Key light never came on."))
        XCTAssertNotEqual(r.voice.spoken.last, "You're lit.")
    }

    func testGoodWithAdjustmentsDoesNotFinishBalance() async throws {
        let r = rig(connected: ["K"]) { req, n in
            if req.step == .position { return Self.tick(.good, "Good.") }
            let h = req.history?.count ?? 0
            if h < 2 { return Self.tick(.good, "Close", [LightSetting(lightId: "K", power: true, mode: .cct, brightness: 60 - h, cctK: 4300)]) }
            return Self.tick(.good, "Right.")
        }
        r.engine.start()
        try await waitFor { r.engine.state.phase == .finished }
        XCTAssertEqual(r.engine.state.balanceTicks, 4)
        XCTAssertEqual(r.engine.state.outcome, .lit)
    }

    // MARK: Controls and cancellation

    func testStopCancelsInFlightRequestAndSpeech() async throws {
        let r = rig(connected: ["K"]) { _, _ in try await ScriptServer.hold() }
        r.engine.start()
        try await waitFor("request in flight") { r.engine.isRunning && r.frames.grabs >= 2 }
        try await Task.sleep(for: .milliseconds(20))
        let appliedBefore = r.lights.applied.count
        r.engine.stop()
        XCTAssertFalse(r.engine.isRunning)
        XCTAssertEqual(r.engine.state.phase, .stopped)
        XCTAssertGreaterThanOrEqual(r.voice.stops, 1)
        let server = r.server
        var cancelled = 0
        for _ in 0..<200 {
            cancelled = await server.cancelled
            if cancelled > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(cancelled, 1, "the in-flight guide request was cancelled")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(r.lights.applied.count, appliedBefore, "lights are left as they are")
        XCTAssertEqual(r.lights.current["K"]?.power, true)
        let count = await server.requests.count
        XCTAssertEqual(count, 1)
    }

    func testPauseResumeNextAndBack() async throws {
        let r = rig { _, _ in try await ScriptServer.hold() }
        r.engine.start()
        try await waitFor { r.engine.isRunning && r.frames.grabs >= 2 }
        r.engine.pause()
        XCTAssertTrue(r.engine.state.paused)
        XCTAssertEqual(r.engine.state.indicator, .paused)
        XCTAssertFalse(r.engine.isRunning)
        r.engine.resume()
        XCTAssertTrue(r.engine.isRunning)
        XCTAssertFalse(r.engine.state.paused)

        // "Looks good, next" locks the key and moves to the fill.
        r.engine.next()
        try await waitFor("fill active") { r.engine.state.index == 1 }
        XCTAssertEqual(r.engine.state.lights[0].status, .set)
        XCTAssertTrue(r.voice.spoken.contains("Key light is set"))
        try await waitFor("fill request") { r.lights.applied.contains { $0.lightId == "F" && $0.power } }

        // Back returns to the key.
        r.engine.back()
        XCTAssertEqual(r.engine.state.index, 0)
        XCTAssertEqual(r.engine.state.lights[0].status, .active)
        XCTAssertEqual(r.engine.state.lights[1].status, .waiting)
        r.engine.stop()
        XCTAssertFalse(r.engine.isRunning)
    }

    func testEmptyPlanFinishesWithAReason() {
        let lights = FakeLights(connected: [])
        let p = Plan(id: "p", createdAt: "x", lookTitle: "t", summary: "s", placements: [], steps: [], alternatives: [], warnings: [])
        let e = GuideEngine(plan: p, names: [:], lights: lights, frames: FakeFrames(), voice: FakeVoice(),
                            call: { _ in Self.tick(.good) }, clock: FakeClock())
        e.start()
        XCTAssertEqual(e.state.phase, .finished)
        guard case .failed? = e.state.outcome else { return XCTFail() }
    }

    func testChangeText() {
        let a = LightSetting(lightId: "K", power: true, mode: .cct, brightness: 55, cctK: 4300)
        var b = a; b.brightness = 48
        XCTAssertEqual(GuideChange(lightId: "K", lightName: "Key", from: a, to: b).text, "Key 55 → 48 %")
        b.cctK = 5000
        XCTAssertEqual(GuideChange(lightId: "K", lightName: "Key", from: a, to: b).text, "Key 55 → 48 %, 4300 → 5000 K")
        var off = a; off.power = false
        XCTAssertEqual(GuideChange(lightId: "K", lightName: "Key", from: a, to: off).text, "Key off")
        XCTAssertEqual(GuideChange(lightId: "K", lightName: "Key", from: nil, to: a).text, "Key → 55 % 4300 K")
    }
}

actor MeasureLog {
    private(set) var calls: [(frame: Data, baseline: Data?, subject: FaceBox?)] = []
    func add(frame: Data, baseline: Data?, subject: FaceBox? = nil) -> Int {
        calls.append((frame, baseline, subject))
        return calls.count
    }
}
