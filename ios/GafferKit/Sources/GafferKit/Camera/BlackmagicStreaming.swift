import Darwin
import Foundation

// Getting a Blackmagic camera to stream to this phone. A custom RTMP destination can't be typed on the
// camera: it needs a "streaming XML" file, imported from a disk or uploaded over the camera's REST API.
//
// Verified against Blackmagic's own documents (fetched 2026-11-28):
// - "Blackmagic Streaming XML Format" (StreamingXMLFileFormat.pdf, Jan 2026), pp. 2–8: element and
//   attribute names, nesting, bitrate in bits/s, "only 128 Kb/s" audio, a config covering modes at or below
//   its resolution and fps.
// - "Camera Control REST API" (RESTAPIforBlackmagicCameras.pdf, Aug 2025), p. 2 (base path /control/api/v1,
//   Cinema Camera 6K listed), pp. 4–8 (livestream endpoints), p. 22 (/system/product).
// NOT in those documents, handled tolerantly and shown raw: `GET /livestreams/0/available`, the PUT
// Content-Type for the XML and JSON bodies, the exact `resolution`/`fps` strings the camera reports, and
// whether plain http (vs https in the doc's example URL) is served.

// MARK: Streaming XML

public struct StreamingConfig: Sendable, Equatable {
    /// "1080p", "720p" (the only values in Blackmagic's examples).
    public var resolution: String
    /// Highest frame rate this config covers, e.g. "30" also covers 23.98/24/25/29.97.
    public var fps: String
    public var codec: String
    /// Bits per second.
    public var bitrate: Int
    /// Bits per second; Blackmagic: "only 128 Kb/s is supported".
    public var audioBitrate: Int?

    public init(resolution: String, fps: String, codec: String = "H264", bitrate: Int, audioBitrate: Int? = 128_000) {
        self.resolution = resolution
        self.fps = fps
        self.codec = codec
        self.bitrate = bitrate
        self.audioBitrate = audioBitrate
    }
}

public struct StreamingProfile: Sendable, Equatable {
    public var name: String
    public var configs: [StreamingConfig]

    public init(name: String, configs: [StreamingConfig]) {
        self.name = name
        self.configs = configs
    }
}

/// The custom platform that points the camera at this phone's RTMP receiver.
public struct GafferStreamPlatform: Sendable, Equatable {
    /// Shown on the camera as the Platform (Setup page 7).
    public static let serviceName = "Gaffer"
    /// Shown on the camera as the Server.
    public static let serverName = "This iPhone"
    /// File name on a USB-C disk and the custom-platform file name on the camera.
    public static let fileName = "Gaffer_Stream.xml"
    /// RTMP application path the in-app receiver serves.
    public static let app = "live"

    /// H.264 the iPhone SE (3rd gen) decodes easily. The camera picks the config that covers its video mode.
    public static let profiles: [StreamingProfile] = [
        StreamingProfile(name: "1080p 6 Mb/s", configs: [
            StreamingConfig(resolution: "1080p", fps: "24", bitrate: 6_000_000),
            StreamingConfig(resolution: "1080p", fps: "25", bitrate: 6_000_000),
            StreamingConfig(resolution: "1080p", fps: "30", bitrate: 6_000_000),
            StreamingConfig(resolution: "1080p", fps: "60", bitrate: 9_000_000),
        ]),
        StreamingProfile(name: "720p 3 Mb/s", configs: [
            StreamingConfig(resolution: "720p", fps: "30", bitrate: 3_000_000),
            StreamingConfig(resolution: "720p", fps: "60", bitrate: 4_500_000),
        ]),
    ]
    public static var defaultQuality: String { profiles[0].name }

    public var phoneAddress: String
    public var port: UInt16
    public var streamKey: String

    public init(phoneAddress: String, port: UInt16, streamKey: String) {
        self.phoneAddress = phoneAddress
        self.port = port
        self.streamKey = streamKey
    }

    public var url: String {
        let host = phoneAddress.contains(":") ? "[\(phoneAddress)]" : phoneAddress
        return "rtmp://\(host):\(port)/\(Self.app)"
    }

    /// The streaming XML (Blackmagic "Streaming XML Format": declaration, <streaming><service>…).
    public func xml() -> String {
        func e(_ s: String) -> String { StreamingXML.escape(s) }
        var out = """
        <?xml version="1.0" encoding="UTF-8"?>
        <streaming>
         <service>
          <name>\(e(Self.serviceName))</name>
          <key>\(e(streamKey))</key>
          <servers>
           <server>
            <name>\(e(Self.serverName))</name>
            <url>\(e(url))</url>
           </server>
          </servers>
          <profiles default="\(e(Self.defaultQuality))">

        """
        for p in Self.profiles {
            out += "   <profile>\n    <name>\(e(p.name))</name>\n"
            for c in p.configs {
                out += "    <config resolution=\"\(e(c.resolution))\" fps=\"\(e(c.fps))\" codec=\"\(e(c.codec))\">\n"
                out += "     <bitrate>\(c.bitrate)</bitrate>\n"
                if let a = c.audioBitrate { out += "     <audio-bitrate>\(a)</audio-bitrate>\n" }
                out += "    </config>\n"
            }
            out += "   </profile>\n"
        }
        out += "  </profiles>\n </service>\n</streaming>\n"
        return out
    }

    /// What `PUT /livestreams/0/activePlatform` gets.
    public var activePlatform: ActivePlatform {
        ActivePlatform(platform: Self.serviceName, server: Self.serverName, key: streamKey, quality: Self.defaultQuality)
    }
}

public enum StreamingXML {
    /// Escapes text and attribute values.
    public static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s.unicodeScalars {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default:
                // XML 1.0 forbids most control characters even escaped; drop them.
                if ch.value < 0x20 && ch != "\t" && ch != "\n" && ch != "\r" { continue }
                out.unicodeScalars.append(ch)
            }
        }
        return out
    }

    public struct Service: Sendable, Equatable {
        public var name: String
        public var key: String?
        public var serverURLs: [String]
        public var profiles: [String]
    }

    /// Reads the services out of a streaming XML (e.g. the file the camera holds). nil when it isn't well-formed.
    public static func parse(_ data: Data) -> [Service]? {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        guard parser.parse(), reader.sawRoot else { return nil }
        return reader.services
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var services: [Service] = []
        var sawRoot = false
        private var path: [String] = []
        private var text = ""
        private var current: Service?

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            if path.isEmpty && name == "streaming" { sawRoot = true }
            path.append(name)
            text = ""
            if name == "service" { current = Service(name: "", key: nil, serverURLs: [], profiles: []) }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let parent = path.dropLast().last
            switch (parent, name) {
            case ("service", "name"): current?.name = value
            case ("service", "key"): current?.key = value
            case ("server", "url"): current?.serverURLs.append(value)
            case ("profile", "name"): current?.profiles.append(value)
            default: break
            }
            if name == "service", let c = current {
                services.append(c)
                current = nil
            }
            path.removeLast()
            text = ""
        }
    }
}

// MARK: REST shapes (parsed tolerantly)

/// `GET/PUT /livestreams/0/activePlatform` (REST API p. 5).
public struct ActivePlatform: Codable, Sendable, Equatable {
    public var platform: String
    public var server: String
    public var key: String?
    public var passphrase: String?
    public var quality: String
    public var url: String?

    public init(platform: String, server: String, key: String? = nil, passphrase: String? = nil, quality: String, url: String? = nil) {
        self.platform = platform
        self.server = server
        self.key = key
        self.passphrase = passphrase
        self.quality = quality
        self.url = url
    }

    public static func parse(_ data: Data) -> ActivePlatform? {
        guard let o = BlackmagicParse.object(data) else { return nil }
        func str(_ k: String) -> String? { o[k] as? String }
        guard let platform = str("platform") else { return nil }
        return ActivePlatform(platform: platform, server: str("server") ?? "", key: str("key"), passphrase: str("passphrase"),
                              quality: str("quality") ?? "", url: str("url"))
    }
}

/// `GET /livestreams/0` (REST API p. 4).
public struct LivestreamStatus: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case idle, connecting, streaming, flushing, interrupted
        case other(String)

        init(_ raw: String) {
            switch raw.lowercased() {
            case "idle": self = .idle
            case "connecting": self = .connecting
            case "streaming": self = .streaming
            case "flushing": self = .flushing
            case "interrupted": self = .interrupted
            default: self = .other(raw)
            }
        }

        public var word: String {
            switch self {
            case .idle: return "Idle"
            case .connecting: return "Connecting"
            case .streaming: return "Streaming"
            case .flushing: return "Flushing"
            case .interrupted: return "Interrupted"
            case let .other(s): return s
            }
        }
    }

    public var state: State
    /// bits per second
    public var bitrate: Int?
    public var effectiveVideoFormat: String?
    public var duration: Int?
    public var cache: Int?

    public static func parse(_ data: Data) -> LivestreamStatus? {
        guard let o = BlackmagicParse.object(data), let raw = o["status"] as? String else { return nil }
        func int(_ k: String) -> Int? { BlackmagicParse.number(o[k]).map { Int($0.rounded()) } }
        return LivestreamStatus(state: State(raw), bitrate: int("bitrate"), effectiveVideoFormat: o["effectiveVideoFormat"] as? String,
                                duration: int("duration"), cache: int("cache"))
    }

    /// "Streaming 1080p30, 5.9 Mb/s, 12 s"
    public var text: String {
        var parts = [state.word]
        if let f = effectiveVideoFormat, !f.isEmpty { parts.append(f) }
        if let b = bitrate, b > 0 { parts.append(String(format: "%.1f Mb/s", Double(b) / 1_000_000)) }
        if let d = duration { parts.append("\(d) s") }
        if let c = cache, c > 0 { parts.append("cache \(c) %") }
        return parts.joined(separator: ", ")
    }
}

/// `GET /livestreams/0/available` — NOT in Blackmagic's REST document (Aug 2025); parsed if a camera serves it.
public struct LivestreamAvailability: Sendable, Equatable {
    public var available: Bool
    public var reasons: [String]

    public static func parse(_ data: Data) -> LivestreamAvailability? {
        guard let o = BlackmagicParse.object(data) else {
            // A bare boolean.
            if let b = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? Bool {
                return LivestreamAvailability(available: b, reasons: [])
            }
            return nil
        }
        guard let a = o["available"] as? Bool else { return nil }
        let reasons = (o["reasons"] as? [Any] ?? []).map { r -> String in
            if let s = r as? String { return s }
            if let d = r as? [String: Any], let s = (d["reason"] ?? d["message"] ?? d["description"]) as? String { return s }
            return "\(r)"
        }
        return LivestreamAvailability(available: a, reasons: reasons)
    }
}

/// A JSON array of strings (`/livestreams/platforms`, `/livestreams/customPlatforms`).
public enum BlackmagicList {
    public static func parse(_ data: Data) -> [String]? {
        guard let any = try? JSONSerialization.jsonObject(with: data) else { return nil }
        if let a = any as? [String] { return a }
        // Tolerate a wrapped list ({"platforms": [...]}).
        if let o = any as? [String: Any], let a = o.values.first(where: { $0 is [String] }) as? [String] { return a }
        return nil
    }
}

// MARK: Requests

/// Builds the REST requests (base `http://<host>/control/api/v1`, REST API p. 2).
public struct BlackmagicStreamAPI: Sendable {
    public let host: String
    public let scheme: String

    public init(host: String, scheme: String = "http") throws {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, h.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == ":" }) else {
            throw BlackmagicCameraError.invalidHost(host)
        }
        self.host = h
        self.scheme = scheme
    }

    public static let status = "/livestreams/0"
    public static let start = "/livestreams/0/start"
    public static let stop = "/livestreams/0/stop"
    public static let available = "/livestreams/0/available"
    public static let activePlatform = "/livestreams/0/activePlatform"
    public static let platforms = "/livestreams/platforms"
    public static let customPlatforms = "/livestreams/customPlatforms"
    public static let product = "/system/product"
    public static let system = "/system"

    public static func customPlatform(_ filename: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return customPlatforms + "/" + (filename.addingPercentEncoding(withAllowedCharacters: allowed) ?? filename)
    }

    public func url(_ path: String) -> URL {
        let h = host.contains(":") ? "[\(host)]" : host
        // Host validated above; paths are constants or percent-encoded.
        return URL(string: "\(scheme)://\(h)/control/api/v1\(path)")!
    }

    public func get(_ path: String, timeout: TimeInterval = 4) -> URLRequest {
        var r = URLRequest(url: url(path))
        r.httpMethod = "GET"
        r.timeoutInterval = timeout
        return r
    }

    /// PUT with no body (start/stop: REST API pp. 4–5 document no parameters).
    public func put(_ path: String, timeout: TimeInterval = 6) -> URLRequest {
        var r = URLRequest(url: url(path))
        r.httpMethod = "PUT"
        r.timeoutInterval = timeout
        return r
    }

    public func putJSON<T: Encodable>(_ path: String, _ body: T, timeout: TimeInterval = 6) throws -> URLRequest {
        var r = put(path, timeout: timeout)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONEncoder().encode(body)
        return r
    }

    /// The streaming XML as the body (REST API p. 8: "Blackmagic streaming XML file format"; Content-Type not stated).
    public func putXML(_ path: String, _ xml: String, timeout: TimeInterval = 6) -> URLRequest {
        var r = put(path, timeout: timeout)
        r.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        r.httpBody = Data(xml.utf8)
        return r
    }
}

/// One HTTP exchange with the camera (injected: URLSession on the phone, a simulated camera in demo and tests).
public protocol CameraHTTP: Sendable {
    /// Throws only when no HTTP answer came back.
    func send(_ request: URLRequest) async throws -> (status: Int, body: Data)
}

public struct URLSessionCameraHTTP: CameraHTTP {
    let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }

    public func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BlackmagicCameraError.unreachable("not HTTP") }
        return (http.statusCode, data)
    }
}

// MARK: Which of this phone's addresses the camera can reach

public struct HostAddress: Sendable, Equatable {
    public var interface: String
    public var address: String
    public var netmask: String?

    public init(interface: String, address: String, netmask: String? = nil) {
        self.interface = interface
        self.address = address
        self.netmask = netmask
    }

    public var isIPv4: Bool { Self.ipv4(address) != nil }

    static func ipv4(_ s: String) -> UInt32? {
        var a = in_addr()
        guard inet_pton(AF_INET, s, &a) == 1 else { return nil }
        return UInt32(bigEndian: a.s_addr)
    }

    /// Up, non-loopback interfaces' addresses with netmasks (getifaddrs).
    public static func current() -> [HostAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var out: [HostAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        func numeric(_ sa: UnsafeMutablePointer<sockaddr>?) -> String? {
            guard let sa else { return nil }
            let family = sa.pointee.sa_family
            guard family == UInt8(AF_INET) || family == UInt8(AF_INET6) else { return nil }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = socklen_t(family == UInt8(AF_INET) ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            return String(cString: host)
        }
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }
            let flags = Int32(ifa.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let address = numeric(ifa.pointee.ifa_addr) else { continue }
            let mask = ifa.pointee.ifa_addr.pointee.sa_family == UInt8(AF_INET) ? numeric(ifa.pointee.ifa_netmask) : nil
            out.append(HostAddress(interface: String(cString: ifa.pointee.ifa_name), address: address, netmask: mask))
        }
        return out
    }
}

public enum StreamAddressPicker {
    /// Hotspot bridge first (USB-C tether), then other wired, then Wi-Fi, then a Wi-Fi hotspot.
    public static func rank(_ name: String) -> Int {
        if name.hasPrefix("bridge") { return 0 }
        if name.hasPrefix("en") && name != "en0" { return 1 }
        if name == "en0" { return 2 }
        if name.hasPrefix("ap") { return 3 }
        return 9
    }

    /// The IPv4 address to put in the camera's RTMP URL: the one on the camera's subnet when the camera's
    /// address is known, else the best-ranked tether/LAN address. Cellular and VPN tunnels never.
    public static func pick(cameraHost: String?, addresses: [HostAddress]) -> HostAddress? {
        let v4 = addresses.filter { $0.isIPv4 && rank($0.interface) < 9 }
        if let cam = cameraHost.flatMap({ HostAddress.ipv4($0.trimmingCharacters(in: .whitespaces)) }) {
            let same = v4.filter { a in
                guard let ip = HostAddress.ipv4(a.address), let mask = a.netmask.flatMap(HostAddress.ipv4), mask != 0 else { return false }
                return ip & mask == cam & mask && ip != cam
            }
            if let best = same.min(by: { rank($0.interface) < rank($1.interface) }) { return best }
        }
        return v4.filter { !$0.address.hasPrefix("169.254.") }.min { rank($0.interface) < rank($1.interface) }
            ?? v4.min { rank($0.interface) < rank($1.interface) }
    }
}
