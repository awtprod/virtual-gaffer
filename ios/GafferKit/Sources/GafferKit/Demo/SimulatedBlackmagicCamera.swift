import Foundation

/// A pretend Blackmagic camera answering the documented livestream REST endpoints, for demo mode and tests.
/// It behaves the way the documents describe; how a real camera behaves is still unverified.
public actor SimulatedBlackmagicCamera: CameraHTTP {
    public enum StreamResult: Sendable { case streams, interrupts, staysConnecting }

    public struct Behaviour: Sendable {
        public var hosts: Set<String> = ["172.20.10.2"]
        /// Serve the undocumented `/livestreams/0/available`.
        public var servesAvailability = true
        public var unavailableReasons: [String]? = nil
        public var refuseUpload = false
        public var ignoreUpload = false
        public var result: StreamResult = .streams
        /// Status polls spent in Connecting before the result.
        public var connectingPolls = 2
        /// Simulated network delay per request.
        public var latency: Duration = .milliseconds(60)
        public var product = #"{"deviceName":"A-cam","productName":"Blackmagic Cinema Camera 6K","softwareVersion":"9.6"}"#
        public init() {}
    }

    public private(set) var log: [String] = []
    private var behaviour: Behaviour
    private var files: [String: Data] = [:]
    private var active = ActivePlatform(platform: "YouTube", server: "Primary", key: "", quality: "Streaming High")
    private var state = "Idle"
    private var polls = 0

    public init(_ behaviour: Behaviour = Behaviour(), installed: Data? = nil) {
        self.behaviour = behaviour
        if let installed { files[GafferStreamPlatform.fileName] = installed }
    }

    public func setBehaviour(_ b: Behaviour) { behaviour = b }
    public func file(_ name: String) -> Data? { files[name] }

    public func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        guard let url = request.url, let host = url.host, behaviour.hosts.contains(host) else {
            try await Task.sleep(for: .milliseconds(30))
            throw URLError(.timedOut)
        }
        let method = request.httpMethod ?? "GET"
        let path = url.path.replacingOccurrences(of: "/control/api/v1", with: "")
        log.append("\(method) \(path)")
        if behaviour.latency > .zero { try await Task.sleep(for: behaviour.latency) }
        func json(_ s: String, _ code: Int = 200) -> (Int, Data) { (code, Data(s.utf8)) }
        func obj(_ o: Any) -> (Int, Data) { (200, (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()) }
        let custom = BlackmagicStreamAPI.customPlatforms + "/"
        switch (method, path) {
        case ("GET", BlackmagicStreamAPI.product): return json(behaviour.product)
        case ("GET", BlackmagicStreamAPI.status):
            if state == "Connecting" {
                polls += 1
                if polls > behaviour.connectingPolls {
                    switch behaviour.result {
                    case .streams: state = "Streaming"
                    case .interrupts: state = "Interrupted"
                    case .staysConnecting: break
                    }
                }
            }
            var o: [String: Any] = ["status": state, "bitrate": state == "Streaming" ? 5_870_000 : 0, "effectiveVideoFormat": "1080p24", "cache": 0]
            if state == "Streaming" { o["duration"] = polls }
            return obj(o)
        case ("GET", BlackmagicStreamAPI.available):
            guard behaviour.servesAvailability else { return json(#"{"error":"Not Found"}"#, 404) }
            if let r = behaviour.unavailableReasons { return obj(["available": false, "reasons": r]) }
            return obj(["available": true, "reasons": [String]()])
        case ("PUT", BlackmagicStreamAPI.start):
            state = "Connecting"
            polls = 0
            return (204, Data())
        case ("PUT", BlackmagicStreamAPI.stop):
            state = "Idle"
            return (204, Data())
        case ("GET", BlackmagicStreamAPI.platforms):
            var names = ["YouTube", "Twitch", "Facebook"]
            for d in files.values { names += (StreamingXML.parse(d) ?? []).map(\.name) }
            return obj(names)
        case ("GET", BlackmagicStreamAPI.customPlatforms): return obj(files.keys.sorted())
        case ("GET", BlackmagicStreamAPI.activePlatform):
            return (200, (try? JSONEncoder().encode(active)) ?? Data())
        case ("PUT", BlackmagicStreamAPI.activePlatform):
            guard let body = request.httpBody, let p = try? JSONDecoder().decode(ActivePlatform.self, from: body) else {
                return json(#"{"error":"Bad Request"}"#, 400)
            }
            let known = ["YouTube", "Twitch", "Facebook"] + files.values.flatMap { (StreamingXML.parse($0) ?? []).map(\.name) }
            guard known.contains(p.platform) else { return json(#"{"error":"Bad Request"}"#, 400) }
            active = p
            return (204, Data())
        case ("GET", let p) where p.hasPrefix(custom):
            let name = String(p.dropFirst(custom.count))
            guard let d = files[name] else { return json(#"{"error":"Not Found"}"#, 404) }
            return (200, d)
        case ("PUT", let p) where p.hasPrefix(custom):
            if behaviour.refuseUpload { return json(#"{"error":"Bad Request: invalid streaming XML"}"#, 400) }
            guard let body = request.httpBody, StreamingXML.parse(body) != nil else { return json(#"{"error":"Bad Request"}"#, 400) }
            if !behaviour.ignoreUpload { files[String(p.dropFirst(custom.count))] = body }
            return (204, Data())
        default:
            return json(#"{"error":"Not Found"}"#, 404)
        }
    }
}
