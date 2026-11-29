import Foundation

// TENTATIVE client for the Blackmagic camera REST API (`http://<ip>/control/api/v1/…`).
// Shapes come from the OpenAPI dump at gist GarthDB/10ec325f4b002bd6bd9f25c41a59796a
// (taken from a Micro Studio Camera 4K G2) and dylanspeiser/BM-API-Tutorial — NOT verified
// on a Cinema Camera 6K. Parsing is deliberately tolerant: every field is optional and
// numbers may arrive as ints or floats. Video ingest from the camera is out of scope.

public enum BlackmagicEndpoint: String, CaseIterable, Sendable {
    case system = "/system"
    case iso = "/video/iso"
    case shutter = "/video/shutter"
    case whiteBalance = "/video/whiteBalance"
    case whiteBalanceTint = "/video/whiteBalanceTint"
    case iris = "/lens/iris"
    case ndFilter = "/video/ndFilter"
}

public struct BlackmagicProbeResult: Sendable, Equatable {
    public var endpoint: BlackmagicEndpoint
    public var url: String
    /// HTTP status, nil when the request failed before a response.
    public var status: Int?
    /// Raw body (pretty-printed when it is JSON), or the error text.
    public var body: String
    public var ok: Bool { status.map { (200..<300).contains($0) } ?? false }
}

public enum BlackmagicCameraError: Error, Equatable, Sendable, LocalizedError {
    case invalidHost(String)
    case unreachable(String)
    case http(Int, String)
    case notJSON(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidHost(h): return "\"\(h)\" isn't an IP address or host name."
        case let .unreachable(why): return "No answer from the camera: \(why). Is the camera's network control enabled (Blackmagic Camera Setup → network protocols) and is this phone on the same network?"
        case let .http(code, body): return "The camera answered HTTP \(code): \(body)"
        case let .notJSON(body): return "The camera's answer wasn't JSON: \(body)"
        }
    }
}

/// Parsers for the documented response shapes (pure, unit-tested).
public enum BlackmagicParse {
    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func number(_ v: Any?) -> Double? {
        switch v {
        case let n as NSNumber:
            // JSONSerialization booleans are NSNumbers too; don't read them as numbers.
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return n.doubleValue
        case let s as String: return Double(s)
        default: return nil
        }
    }

    /// `{"iso": 400}`
    public static func iso(_ data: Data) -> Int? {
        number(object(data)?["iso"]).map { Int($0.rounded()) }
    }

    /// `{"shutterAngle": 18000}` (hundredths of a degree) or `{"shutterSpeed": 50}` (1/50 s). Returns degrees.
    /// A shutter speed is converted to an angle when the frame rate is known: angle = 360 × fps / speed.
    public static func shutterAngle(_ data: Data, frameRate: Double?) -> Double? {
        guard let o = object(data) else { return nil }
        if let a = number(o["shutterAngle"]) {
            // The camera's OpenAPI schema: an integer in hundredths of a degree, 100…36000 (1°…360°).
            // Always that unit (200 is 2°, not 200°); a value outside the range is unreadable, not rescaled.
            guard (100...36000).contains(a) else { return nil }
            return a / 100
        }
        if let speed = number(o["shutterSpeed"]), speed > 0, let fps = frameRate, fps > 0 {
            return (360 * fps / speed * 10).rounded() / 10
        }
        return nil
    }

    /// `{"whiteBalance": 5600}` (Kelvin)
    public static func whiteBalance(_ data: Data) -> Int? {
        number(object(data)?["whiteBalance"]).map { Int($0.rounded()) }
    }

    /// `{"whiteBalanceTint": 10}` (-50…50)
    public static func tint(_ data: Data) -> Int? {
        number(object(data)?["whiteBalanceTint"]).map { Int($0.rounded()) }
    }

    /// `{"apertureStop": 4.4, "normalised": 0.02, "apertureNumber": 328, …}` → "f/4.4".
    /// `apertureStop` looks like the f-number in the one real capture we have; `apertureNumber`'s unit is unknown, so it is ignored.
    public static func aperture(_ data: Data) -> String? {
        guard let stop = number(object(data)?["apertureStop"]), stop > 0 else { return nil }
        return "f/" + format(stop)
    }

    /// `{"stop": 2.0}` → "ND 2 stops" (0 → "Clear").
    public static func nd(_ data: Data) -> String? {
        guard let stop = number(object(data)?["stop"]) else { return nil }
        return stop == 0 ? "Clear" : "ND \(format(stop)) stops"
    }

    /// Frame rate from `/system` → `videoFormat.frameRate` (a string like "23.98") if present.
    public static func frameRate(fromSystem data: Data) -> Double? {
        guard let o = object(data) else { return nil }
        if let vf = o["videoFormat"] as? [String: Any], let fr = number(vf["frameRate"]) { return fr }
        return number(o["frameRate"])
    }

    static func format(_ d: Double) -> String {
        let r = (d * 10).rounded() / 10
        return r == r.rounded() ? String(Int(r)) : String(r)
    }

    public static func pretty(_ data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data),
           let out = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            return String(decoding: out, as: UTF8.self)
        }
        return String(decoding: data.prefix(2000), as: UTF8.self)
    }
}

public final class BlackmagicCamera: Sendable {
    public let host: String
    private let session: URLSession
    public let timeout: TimeInterval

    public init(host: String, session: URLSession = .shared, timeout: TimeInterval = 3) throws {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, h.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == ":" }) else {
            throw BlackmagicCameraError.invalidHost(host)
        }
        self.host = h
        self.session = session
        self.timeout = timeout
    }

    public func url(_ endpoint: BlackmagicEndpoint) -> URL {
        // Host was validated above; force-unwrap cannot fail for [A-Za-z0-9.-:].
        URL(string: "http://\(host)/control/api/v1\(endpoint.rawValue)")!
    }

    public func get(_ endpoint: BlackmagicEndpoint) async throws -> Data {
        var req = URLRequest(url: url(endpoint))
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch let e as URLError {
            throw BlackmagicCameraError.unreachable(e.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw BlackmagicCameraError.unreachable("not HTTP") }
        guard (200..<300).contains(http.statusCode) else {
            throw BlackmagicCameraError.http(http.statusCode, String(decoding: data.prefix(200), as: UTF8.self))
        }
        return data
    }

    /// Raw answers from every endpoint, for the camera link test screen.
    public func probeAll() async -> [BlackmagicProbeResult] {
        var out: [BlackmagicProbeResult] = []
        for ep in BlackmagicEndpoint.allCases {
            if Task.isCancelled { break }
            out.append(await probe(ep))
        }
        return out
    }

    public func probe(_ ep: BlackmagicEndpoint) async -> BlackmagicProbeResult {
        var req = URLRequest(url: url(ep))
        req.timeoutInterval = timeout
        do {
            let (data, response) = try await session.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode
            return BlackmagicProbeResult(endpoint: ep, url: req.url?.absoluteString ?? "", status: status, body: BlackmagicParse.pretty(data))
        } catch {
            return BlackmagicProbeResult(endpoint: ep, url: req.url?.absoluteString ?? "", status: nil, body: error.localizedDescription)
        }
    }

    /// Reads what it can into the contract's `CameraSettings`. Endpoints that fail are left nil;
    /// throws only when not one endpoint answered.
    public func readSettings() async throws -> CameraSettings {
        var settings = CameraSettings()
        var anyAnswer = false
        var lastError: Error?
        func fetch(_ ep: BlackmagicEndpoint) async -> Data? {
            do {
                let d = try await get(ep)
                anyAnswer = true
                return d
            } catch {
                lastError = error
                return nil
            }
        }
        let fps = await fetch(.system).flatMap(BlackmagicParse.frameRate(fromSystem:))
        settings.iso = await fetch(.iso).flatMap(BlackmagicParse.iso)
        settings.shutterAngle = await fetch(.shutter).flatMap { BlackmagicParse.shutterAngle($0, frameRate: fps) }
        settings.whiteBalanceK = await fetch(.whiteBalance).flatMap(BlackmagicParse.whiteBalance)
        settings.tint = await fetch(.whiteBalanceTint).flatMap(BlackmagicParse.tint)
        settings.aperture = await fetch(.iris).flatMap(BlackmagicParse.aperture)
        settings.nd = await fetch(.ndFilter).flatMap(BlackmagicParse.nd)
        if !anyAnswer { throw lastError ?? BlackmagicCameraError.unreachable("no endpoint answered") }
        return settings
    }

    /// iPhone Personal Hotspot hands out 172.20.10.2…14.
    public static let hotspotRange: [String] = (2...14).map { "172.20.10.\($0)" }

    /// Probes `/system` on each host concurrently (short timeout) and returns hosts that answered HTTP at all.
    public static func scan(hosts: [String], session: URLSession = .shared, timeout: TimeInterval = 1.5) async -> [BlackmagicProbeResult] {
        await withTaskGroup(of: BlackmagicProbeResult?.self) { group in
            for h in hosts {
                group.addTask {
                    guard let cam = try? BlackmagicCamera(host: h, session: session, timeout: timeout) else { return nil }
                    let r = await cam.probe(.system)
                    return r.status == nil ? nil : r
                }
            }
            var out: [BlackmagicProbeResult] = []
            for await r in group { if let r { out.append(r) } }
            return out.sorted { $0.url < $1.url }
        }
    }
}
