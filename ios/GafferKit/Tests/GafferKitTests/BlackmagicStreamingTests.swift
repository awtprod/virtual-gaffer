import Foundation
import XCTest
@testable import GafferKit

final class BlackmagicStreamingTests: XCTestCase {
    let platform = GafferStreamPlatform(phoneAddress: "172.20.10.1", port: 1935, streamKey: "gaffer")

    // MARK: XML

    func testXMLForTheHotspotAddress() throws {
        let xml = platform.xml()
        print("STREAMING-XML for 172.20.10.1:1935 key gaffer:\n\(xml)")
        XCTAssertTrue(xml.hasPrefix(#"<?xml version="1.0" encoding="UTF-8"?>"#), "Blackmagic: shall begin with the XML declaration")
        XCTAssertTrue(xml.contains("<url>rtmp://172.20.10.1:1935/live</url>"))
        XCTAssertTrue(xml.contains(#"<profiles default="1080p 6 Mb/s">"#))
        XCTAssertTrue(xml.contains(#"<config resolution="1080p" fps="30" codec="H264">"#))
        XCTAssertTrue(xml.contains(#"<config resolution="720p" fps="30" codec="H264">"#))
        XCTAssertTrue(xml.contains("<bitrate>6000000</bitrate>"))
        XCTAssertTrue(xml.contains("<audio-bitrate>128000</audio-bitrate>"))
        let services = try XCTUnwrap(StreamingXML.parse(Data(xml.utf8)), "well-formed (XMLParser)")
        XCTAssertEqual(services, [StreamingXML.Service(name: "Gaffer", key: "gaffer", serverURLs: ["rtmp://172.20.10.1:1935/live"],
                                                       profiles: ["1080p 6 Mb/s", "720p 3 Mb/s"])])
    }

    func testAwkwardKeyRoundTripsAndStaysWellFormed() throws {
        let key = #"a&b<c>d"e'f ü 🎬 ]]> &amp;"#
        let p = GafferStreamPlatform(phoneAddress: "192.168.1.20", port: 19350, streamKey: key + "\u{1}")
        let xml = p.xml()
        XCTAssertFalse(xml.contains("a&b"), "ampersand escaped")
        XCTAssertFalse(xml.contains("\u{1}"), "control characters dropped (not allowed in XML 1.0)")
        let s = try XCTUnwrap(StreamingXML.parse(Data(xml.utf8))?.first)
        XCTAssertEqual(s.key, key)
        XCTAssertEqual(s.serverURLs, ["rtmp://192.168.1.20:19350/live"])
        XCTAssertEqual(StreamingXML.escape(#"<a href="x">&'"#), "&lt;a href=&quot;x&quot;&gt;&amp;&apos;")
    }

    func testMalformedXMLIsRejected() {
        XCTAssertNil(StreamingXML.parse(Data("<streaming><service>".utf8)))
        XCTAssertNil(StreamingXML.parse(Data("<other/>".utf8)))
    }

    func testIPv6URLIsBracketed() {
        XCTAssertEqual(GafferStreamPlatform(phoneAddress: "fe80::1", port: 1935, streamKey: "k").url, "rtmp://[fe80::1]:1935/live")
    }

    // MARK: Requests

    func testRequestShapes() throws {
        let api = try BlackmagicStreamAPI(host: " 172.20.10.2 ")
        XCTAssertThrowsError(try BlackmagicStreamAPI(host: "172.20.10.2/x"))
        let put = api.putXML(BlackmagicStreamAPI.customPlatform(GafferStreamPlatform.fileName), platform.xml())
        XCTAssertEqual(put.httpMethod, "PUT")
        XCTAssertEqual(put.url?.absoluteString, "http://172.20.10.2/control/api/v1/livestreams/customPlatforms/Gaffer_Stream.xml")
        XCTAssertEqual(put.value(forHTTPHeaderField: "Content-Type"), "application/xml")
        XCTAssertEqual(put.httpBody, Data(platform.xml().utf8))
        XCTAssertEqual(BlackmagicStreamAPI.customPlatform("my file#1.xml"), "/livestreams/customPlatforms/my%20file%231.xml")

        let sel = try api.putJSON(BlackmagicStreamAPI.activePlatform, platform.activePlatform)
        XCTAssertEqual(sel.url?.absoluteString, "http://172.20.10.2/control/api/v1/livestreams/0/activePlatform")
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(sel.httpBody)) as? [String: String]
        XCTAssertEqual(body, ["platform": "Gaffer", "server": "This iPhone", "key": "gaffer", "quality": "1080p 6 Mb/s"])

        let start = api.put(BlackmagicStreamAPI.start)
        XCTAssertEqual(start.httpMethod, "PUT")
        XCTAssertNil(start.httpBody)
        XCTAssertEqual(start.url?.path, "/control/api/v1/livestreams/0/start")
        XCTAssertEqual(api.get(BlackmagicStreamAPI.status).url?.path, "/control/api/v1/livestreams/0")
    }

    // MARK: Parsing (documented shapes, REST API pp. 4–7)

    func testStatusParsing() {
        let s = LivestreamStatus.parse(Data(#"{"status":"Streaming","bitrate":5870000,"effectiveVideoFormat":"1080p24","duration":12,"cache":3}"#.utf8))
        XCTAssertEqual(s?.state, .streaming)
        XCTAssertEqual(s?.text, "Streaming, 1080p24, 5.9 Mb/s, 12 s, cache 3 %")
        XCTAssertEqual(LivestreamStatus.parse(Data(#"{"status":"Idle","bitrate":0,"effectiveVideoFormat":""}"#.utf8))?.text, "Idle")
        XCTAssertEqual(LivestreamStatus.parse(Data(#"{"status":"Warming"}"#.utf8))?.state, .other("Warming"))
        XCTAssertNil(LivestreamStatus.parse(Data("true".utf8)))
        for (raw, st) in [("Idle", LivestreamStatus.State.idle), ("Connecting", .connecting), ("Flushing", .flushing), ("Interrupted", .interrupted)] {
            XCTAssertEqual(LivestreamStatus.parse(Data(#"{"status":"\#(raw)","bitrate":0,"effectiveVideoFormat":"x"}"#.utf8))?.state, st)
        }
    }

    func testActivePlatformListsAndAvailability() {
        let a = ActivePlatform.parse(Data(#"{"platform":"Gaffer","server":"This iPhone","key":"gaffer","quality":"1080p 6 Mb/s"}"#.utf8))
        XCTAssertEqual(a, platform.activePlatform)
        XCTAssertNil(ActivePlatform.parse(Data(#"{"server":"x"}"#.utf8)))
        XCTAssertEqual(BlackmagicList.parse(Data(#"["YouTube","Gaffer"]"#.utf8)), ["YouTube", "Gaffer"])
        XCTAssertEqual(BlackmagicList.parse(Data(#"{"platforms":["A"]}"#.utf8)), ["A"])
        XCTAssertEqual(LivestreamAvailability.parse(Data(#"{"available":false,"reasons":["No network connection",{"reason":"Recording"}]}"#.utf8)),
                       LivestreamAvailability(available: false, reasons: ["No network connection", "Recording"]))
        XCTAssertEqual(LivestreamAvailability.parse(Data("true".utf8))?.available, true)
        XCTAssertNil(LivestreamAvailability.parse(Data("{}".utf8)))
    }

    // MARK: Address

    func testAddressSelection() {
        let addrs = [
            HostAddress(interface: "pdp_ip0", address: "10.20.30.40", netmask: "255.255.255.255"),
            HostAddress(interface: "utun3", address: "100.101.102.103", netmask: "255.255.255.255"),
            HostAddress(interface: "en0", address: "192.168.1.20", netmask: "255.255.255.0"),
            HostAddress(interface: "bridge100", address: "fe80::1"),
            HostAddress(interface: "bridge100", address: "172.20.10.1", netmask: "255.255.255.240"),
        ]
        XCTAssertEqual(StreamAddressPicker.pick(cameraHost: "172.20.10.2", addresses: addrs)?.address, "172.20.10.1")
        XCTAssertEqual(StreamAddressPicker.pick(cameraHost: "192.168.1.77", addresses: addrs)?.address, "192.168.1.20",
                       "the interface on the camera's subnet wins over the hotspot")
        XCTAssertEqual(StreamAddressPicker.pick(cameraHost: nil, addresses: addrs)?.address, "172.20.10.1", "hotspot bridge first")
        XCTAssertEqual(StreamAddressPicker.pick(cameraHost: "10.0.0.9", addresses: Array(addrs.prefix(3)))?.address, "192.168.1.20",
                       "no subnet match: best ranked; never cellular or VPN")
        XCTAssertNil(StreamAddressPicker.pick(cameraHost: nil, addresses: Array(addrs.prefix(2))))
        XCTAssertFalse(HostAddress.current().contains { $0.interface.hasPrefix("lo") }, "loopback excluded")
    }
}

/// The setup run against the simulated camera.
@MainActor
final class CameraStreamSetupTests: XCTestCase {
    let platform = GafferStreamPlatform(phoneAddress: "172.20.10.1", port: 1935, streamKey: "gaffer")

    func make(_ b: SimulatedBlackmagicCamera.Behaviour = .init(), installed: Data? = nil) -> (CameraStreamSetup, SimulatedBlackmagicCamera) {
        var b = b
        b.latency = .zero
        let cam = SimulatedBlackmagicCamera(b, installed: installed)
        return (CameraStreamSetup(http: cam, clock: FakeClock()), cam)
    }

    func wait(_ s: CameraStreamSetup, _ what: String = "", timeout: TimeInterval = 5) async throws {
        let end = Date().addingTimeInterval(timeout)
        while s.isBusy {
            if Date() > end { return XCTFail("timed out \(what)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func states(_ s: CameraStreamSetup) -> [String] { s.steps.map { "\($0.id.rawValue):\($0.state)" } }

    func testHappyPathUploadsSelectsStartsAndConfirms() async throws {
        let (s, cam) = make()
        s.receiving = { true }
        s.run(host: "172.20.10.2", platform: platform)
        try await wait(s)
        XCTAssertEqual(states(s), ["reach:ok", "ready:ok", "upload:ok", "select:ok", "start:ok", "streaming:ok", "receiving:ok"])
        XCTAssertEqual(s.outcome, .ok)
        XCTAssertEqual(s.status?.state, .streaming)
        XCTAssertEqual(s.product, "Blackmagic Cinema Camera 6K “A-cam”, software 9.6")
        let stored = await cam.file(GafferStreamPlatform.fileName)
        XCTAssertEqual(stored, Data(platform.xml().utf8))
        let log = await cam.log
        XCTAssertEqual(log.filter { $0.hasPrefix("PUT") }, ["PUT /livestreams/customPlatforms/Gaffer_Stream.xml",
                                                           "PUT /livestreams/0/activePlatform", "PUT /livestreams/0/start"])
        XCTAssertTrue(s.steps.allSatisfy { $0.raw != nil || $0.id == .receiving }, "every camera step shows the camera's answer")
        print("SETUP-STEPS\n" + s.steps.map { "\($0.title): \($0.state) — \($0.detail ?? "")" }.joined(separator: "\n"))
    }

    func testStreamingButNoPictureIsAWarning() async throws {
        let (s, _) = make()
        s.receiving = { false }
        s.run(host: "172.20.10.2", platform: platform)
        try await wait(s)
        XCTAssertEqual(s.steps.last?.state, .warning)
        XCTAssertEqual(s.outcome, .warning)
    }

    func testUnavailableShowsTheCamerasReasons() async throws {
        var b = SimulatedBlackmagicCamera.Behaviour()
        b.unavailableReasons = ["No network connection", "Recording in progress"]
        let (s, cam) = make(b)
        s.run(host: "172.20.10.2", platform: platform)
        try await wait(s)
        XCTAssertEqual(states(s), ["reach:ok", "ready:failed", "upload:skipped", "select:skipped", "start:skipped", "streaming:skipped"])
        XCTAssertEqual(s.steps[1].detail, "The camera says it can't stream now: No network connection; Recording in progress.")
        let puts = await cam.log.filter { $0.hasPrefix("PUT") }
        XCTAssertEqual(puts, [], "nothing changed on the camera")
    }

    func testMissingAvailabilityEndpointIsNotAFailure() async throws {
        var b = SimulatedBlackmagicCamera.Behaviour()
        b.servesAvailability = false
        let (s, _) = make(b)
        s.run(host: "172.20.10.2", platform: platform)
        try await wait(s)
        XCTAssertEqual(s.outcome, .ok)
        XCTAssertTrue(s.steps[1].detail?.contains("Availability not reported (HTTP 404)") == true, s.steps[1].detail ?? "")
    }

    func testRefusedUploadReportsTheCamerasAnswer() async throws {
        var b = SimulatedBlackmagicCamera.Behaviour()
        b.refuseUpload = true
        let (s, _) = make(b)
        s.run(host: "172.20.10.2", platform: platform)
        try await wait(s)
        XCTAssertEqual(s.steps[2].state, .failed)
        XCTAssertTrue(s.steps[2].raw?.contains("HTTP 400") == true)
        XCTAssertTrue(s.steps[2].raw?.contains("invalid streaming XML") == true, "the camera's own error text is shown")
    }

    func testUploadThatDidNotRegisterFailsAtSelect() async throws {
        var b = SimulatedBlackmagicCamera.Behaviour()
        b.ignoreUpload = true
        let (s, _) = make(b)
        s.run(host: "172.20.10.2", platform: platform)
        try await wait(s)
        XCTAssertEqual(s.steps[2].state, .warning)
        XCTAssertEqual(s.steps[3].state, .failed)
        XCTAssertTrue(s.steps[3].detail?.contains("doesn't include “Gaffer”") == true)
    }

    func testInterruptedAndStuckConnectingAreClearFailures() async throws {
        var b = SimulatedBlackmagicCamera.Behaviour()
        b.result = .interrupts
        var (s, _) = make(b)
        s.run(host: "172.20.10.2", platform: platform)
        try await wait(s)
        XCTAssertEqual(s.steps[5].state, .failed)
        XCTAssertTrue(s.steps[5].detail?.contains("Interrupted") == true)

        b.result = .staysConnecting
        (s, _) = make(b)
        s.run(host: "172.20.10.2", platform: platform)
        try await wait(s)
        XCTAssertEqual(s.steps[5].state, .failed)
        XCTAssertTrue(s.steps[5].detail?.hasPrefix("After 30 s the camera still says Connecting") == true, s.steps[5].detail ?? "")
    }

    func testRunningStreamIsStoppedFirstAndStopActionWorks() async throws {
        let (s, cam) = make()
        s.run(host: "172.20.10.2", platform: platform)
        try await wait(s)
        s.run(host: "172.20.10.2", platform: platform) // again while streaming
        try await wait(s)
        XCTAssertEqual(s.outcome, .ok)
        XCTAssertTrue(s.steps[1].detail?.contains("Stopped the stream that was running.") == true)
        s.stopStream()
        try await wait(s)
        XCTAssertEqual(states(s), ["stop:ok"])
        XCTAssertEqual(s.status?.state, .idle)
        let last = await cam.log.last
        XCTAssertEqual(last, "GET /livestreams/0")
    }

    func testUnreachableCamera() async throws {
        let (s, _) = make()
        s.run(host: "172.20.10.9", platform: platform)
        try await wait(s)
        XCTAssertEqual(s.steps[0].state, .failed)
        XCTAssertTrue(s.steps[0].raw?.contains("no answer") == true)

        s.check(hosts: ["172.20.10.9"] + BlackmagicCamera.hotspotRange, platform: platform)
        try await wait(s)
        XCTAssertEqual(s.reachable, true, "found by the range scan")
        XCTAssertEqual(s.host, "172.20.10.2")

        let (none, _) = make()
        none.check(hosts: ["172.20.10.9", "172.20.10.10"], platform: platform)
        try await wait(none)
        XCTAssertEqual(none.reachable, false)
        XCTAssertTrue(none.reachProblem?.hasPrefix("No answer from 172.20.10.9 or 172.20.10.10.") == true, none.reachProblem ?? "")
    }

    func testFreshnessSeesAStaleAddress() async throws {
        let old = GafferStreamPlatform(phoneAddress: "172.20.10.3", port: 1935, streamKey: "gaffer")
        let (s, _) = make(installed: Data(old.xml().utf8))
        s.check(hosts: ["172.20.10.2"], platform: platform)
        try await wait(s)
        XCTAssertEqual(s.freshness, .stale(cameraURL: "rtmp://172.20.10.3:1935/live"))

        let (fresh, _) = make(installed: Data(platform.xml().utf8))
        fresh.check(hosts: ["172.20.10.2"], platform: platform)
        try await wait(fresh)
        XCTAssertEqual(fresh.freshness, .current)

        let (none, _) = make()
        none.check(hosts: ["172.20.10.2"], platform: platform)
        try await wait(none)
        XCTAssertEqual(none.freshness, .notInstalled)

        let otherKey = GafferStreamPlatform(phoneAddress: "172.20.10.1", port: 1935, streamKey: "old")
        let (k, _) = make(installed: Data(otherKey.xml().utf8))
        k.check(hosts: ["172.20.10.2"], platform: platform)
        try await wait(k)
        XCTAssertEqual(k.freshness, .stale(cameraURL: "rtmp://172.20.10.1:1935/live"), "a changed key also needs a push")
    }

    func testCancelStopsPollingAndMarksTheStep() async throws {
        var b = SimulatedBlackmagicCamera.Behaviour()
        b.result = .staysConnecting
        b.latency = .milliseconds(20)
        let cam = SimulatedBlackmagicCamera(b)
        var timing = CameraStreamSetup.Timing()
        timing.poll = .milliseconds(10)
        let s = CameraStreamSetup(http: cam, timing: timing)
        s.run(host: "172.20.10.2", platform: platform)
        let end = Date().addingTimeInterval(5)
        while s.steps.count < 6 || s.steps[5].state != .running {
            if Date() > end { return XCTFail("never started polling") }
            try await Task.sleep(for: .milliseconds(5))
        }
        s.cancel()
        XCTAssertFalse(s.isBusy)
        XCTAssertEqual(s.steps[5].state, .skipped)
        let n = await cam.log.count
        try await Task.sleep(for: .milliseconds(150))
        let after = await cam.log.count
        XCTAssertLessThanOrEqual(after - n, 1, "no polling after leaving the screen")
    }
}
