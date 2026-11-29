import Foundation

/// Typed failure from the Gaffer server or the path to it. `userMessage` says what to do.
public enum GafferAPIError: Error, Equatable, Sendable {
    /// Non-2xx with the contract's error body.
    case server(status: Int, code: String, message: String)
    /// Non-2xx without a parseable error body (e.g. a proxy page).
    case http(status: Int, bodySnippet: String)
    /// Could not reach the server (DNS, TLS, offline, timeout…). `urlErrorCode` is URLError.Code.rawValue.
    case unreachable(urlErrorCode: Int, detail: String)
    /// The server answered 2xx but the body did not match the contract.
    case badResponse(detail: String)
    case invalidBaseURL(String)
    case cancelled

    public var userMessage: String {
        switch self {
        case let .server(status, code, message):
            switch code {
            case "no_media": return "Add at least one scout photo or video first. (\(message))"
            case "no_plan": return "Make a plan first (step 3), then come back. (\(message))"
            case "unknown_media": return "The server lost that frame. Capture a new one and try again. (\(message))"
            case "too_large": return "That file is too big for the server (photos 25 MB, video 400 MB, live frames 300 KB). (\(message))"
            case "unknown_light": return "The plan doesn't have that light. Make the plan again with your current lights. (\(message))"
            case "busy": return "The server is still working on the previous request for this shoot. Wait for it to finish, then try again. (\(message))"
            case "guide_timeout": return "The server took too long to judge the frame (over 20 s). Trying again. (\(message))"
            default:
                if status == 401 || status == 403 {
                    return "The server refused this phone (\(code)). Make sure Tailscale on this phone is signed in as the owner. (\(message))"
                }
                return "Server error \(status) \(code): \(message)"
            }
        case let .http(status, snippet):
            let tail = snippet.isEmpty ? "" : " — \(snippet)"
            if status == 502 || status == 503 || status == 504 {
                return "The server is not answering (HTTP \(status)). It may be restarting; try again in a minute\(tail)."
            }
            return "Unexpected HTTP \(status) from the server\(tail)."
        case let .unreachable(code, detail):
            if code == URLError.timedOut.rawValue {
                return "The server took too long to answer. Try again. (\(detail))"
            }
            return "Can't reach the server. Is Tailscale connected on this phone, and is the server URL in Settings right? (\(detail))"
        case let .badResponse(detail):
            return "The server's answer didn't match what this app expects. Update the app or server. (\(detail))"
        case let .invalidBaseURL(s):
            return "The server URL \"\(s)\" isn't valid. Fix it in Settings."
        case .cancelled:
            return "Cancelled."
        }
    }
}

extension GafferAPIError: LocalizedError {
    public var errorDescription: String? { userMessage }
}

/// What to upload: bytes already in memory, or a file (videos — not loaded into memory).
public enum UploadBody: Sendable {
    case data(Data)
    case file(URL)
}

public struct UploadContentType: RawRepresentable, Sendable, Equatable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let jpeg = UploadContentType(rawValue: "image/jpeg")
    public static let png = UploadContentType(rawValue: "image/png")
    public static let heic = UploadContentType(rawValue: "image/heic")
    public static let mp4 = UploadContentType(rawValue: "video/mp4")
    public static let quickTime = UploadContentType(rawValue: "video/quicktime")
}

/// Async client for docs/api.md.
public final class GafferAPI: Sendable {
    public let baseURL: URL
    private let session: URLSession

    /// Shown as the example in Settings when the build carries no server address of its own.
    public static let placeholderBaseURL = "https://gaffer.example.ts.net:8451"
    /// The server this build talks to until Settings says otherwise: the app's Info.plist key
    /// `GafferDefaultServerURL` (set from `GAFFER_DEFAULT_SERVER_URL` in ios/Config/Local.xcconfig,
    /// which is not in the repository), else the placeholder.
    public static var defaultBaseURL: String {
        let own = (Bundle.main.object(forInfoDictionaryKey: "GafferDefaultServerURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return own.isEmpty ? placeholderBaseURL : own
    }
    /// Plan and refine run a model call: usually about a minute, but the server allows itself 240 s
    /// in total (one retry included), so the phone must not give up before the server does.
    public static let modelCallTimeout: TimeInterval = 250
    public static let shortTimeout: TimeInterval = 20
    public static let uploadTimeout: TimeInterval = 300
    /// The guide answers within 20 s or returns 504 `guide_timeout`; a little slack for the network.
    public static let guideTimeout: TimeInterval = 25

    public init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    public convenience init(baseURLString: String, session: URLSession = .shared) throws {
        let trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host != nil else {
            throw GafferAPIError.invalidBaseURL(baseURLString)
        }
        self.init(baseURL: url, session: session)
    }

    // MARK: Endpoints

    public func health() async throws -> Health {
        try await send(request("GET", ["health"], timeout: Self.shortTimeout))
    }

    public func createSession(_ body: CreateSessionRequest) async throws -> Session {
        try await send(request("POST", ["v1", "sessions"], body: body, timeout: Self.shortTimeout))
    }

    public func listSessions() async throws -> [SessionSummary] {
        let list: SessionList = try await send(request("GET", ["v1", "sessions"], timeout: Self.shortTimeout))
        return list.sessions
    }

    public func session(id: String) async throws -> Session {
        try await send(request("GET", ["v1", "sessions", id], timeout: Self.shortTimeout))
    }

    public func plan(sessionId: String, _ body: PlanRequest) async throws -> Plan {
        try await send(request("POST", ["v1", "sessions", sessionId, "plan"], body: body, timeout: Self.modelCallTimeout))
    }

    /// Store adopted values as the plan's settings; returns the updated plan.
    public func savePlanSettings(sessionId: String, _ body: PlanSettingsRequest) async throws -> Plan {
        try await send(request("PUT", ["v1", "sessions", sessionId, "plan", "settings"], body: body, timeout: Self.shortTimeout))
    }

    public func refine(sessionId: String, _ body: RefineRequest) async throws -> Refinement {
        try await send(request("POST", ["v1", "sessions", sessionId, "refine"], body: body, timeout: Self.modelCallTimeout))
    }

    /// One live-guide tick (contract "Live guide"). Fast: hard server limit 20 s.
    public func guide(sessionId: String, _ body: GuideRequest) async throws -> GuideTick {
        try await send(request("POST", ["v1", "sessions", sessionId, "guide"], body: body, timeout: Self.guideTimeout))
    }

    /// JPEG bytes for a media item.
    public func mediaJPEG(sessionId: String, mediaId: String) async throws -> Data {
        let req = try request("GET", ["v1", "sessions", sessionId, "media", mediaId], timeout: Self.shortTimeout)
        let (data, _) = try await perform(req)
        return data
    }

    /// Raw-bytes upload. `progress` gets 0...1 as bytes are sent (called on a URLSession delegate queue).
    /// Cancelling the calling Task cancels the upload.
    public func uploadMedia(sessionId: String, kind: MediaKind, source: MediaSource, contentType: UploadContentType,
                            body: UploadBody, progress: (@Sendable (Double) -> Void)? = nil) async throws -> Media {
        var req = try request("POST", ["v1", "sessions", sessionId, "media"],
                              query: [URLQueryItem(name: "kind", value: kind.rawValue),
                                      URLQueryItem(name: "source", value: source.rawValue)],
                              timeout: Self.uploadTimeout)
        req.setValue(contentType.rawValue, forHTTPHeaderField: "Content-Type")
        let delegate = UploadProgressDelegate(progress: progress)
        let data: Data
        let response: URLResponse
        do {
            switch body {
            case let .data(bytes):
                (data, response) = try await session.upload(for: req, from: bytes, delegate: delegate)
            case let .file(url):
                (data, response) = try await session.upload(for: req, fromFile: url, delegate: delegate)
            }
        } catch {
            throw Self.map(error)
        }
        try Self.check(response: response, data: data)
        progress?(1)
        return try Self.decode(data)
    }

    // MARK: Plumbing

    func url(_ path: [String], query: [URLQueryItem] = []) throws -> URL {
        var url = baseURL
        for component in path {
            url.appendPathComponent(component, isDirectory: false)
        }
        if query.isEmpty { return url }
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw GafferAPIError.invalidBaseURL(baseURL.absoluteString)
        }
        comps.queryItems = query
        guard let out = comps.url else { throw GafferAPIError.invalidBaseURL(baseURL.absoluteString) }
        return out
    }

    func request(_ method: String, _ path: [String], query: [URLQueryItem] = [], timeout: TimeInterval) throws -> URLRequest {
        var req = URLRequest(url: try url(path, query: query))
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        return req
    }

    func request<B: Encodable>(_ method: String, _ path: [String], body: B, timeout: TimeInterval) throws -> URLRequest {
        var req = try request(method, path, timeout: timeout)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            req.httpBody = try JSONEncoder().encode(body)
        } catch {
            throw GafferAPIError.badResponse(detail: "could not encode request: \(error)")
        }
        return req
    }

    private func send<T: Decodable>(_ req: URLRequest) async throws -> T {
        let (data, _) = try await perform(req)
        return try Self.decode(data)
    }

    private func perform(_ req: URLRequest) async throws -> (Data, URLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw Self.map(error)
        }
        try Self.check(response: response, data: data)
        return (data, response)
    }

    static func map(_ error: Error) -> Error {
        if error is CancellationError { return GafferAPIError.cancelled }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled { return GafferAPIError.cancelled }
            return GafferAPIError.unreachable(urlErrorCode: urlError.code.rawValue, detail: urlError.localizedDescription)
        }
        return error
    }

    static func check(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw GafferAPIError.badResponse(detail: "not an HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            if let body = try? JSONDecoder().decode(APIErrorBody.self, from: data) {
                throw GafferAPIError.server(status: http.statusCode, code: body.error.code, message: body.error.message)
            }
            let snippet = String(decoding: data.prefix(200), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw GafferAPIError.http(status: http.statusCode, bodySnippet: snippet)
        }
    }

    static func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch let error as DecodingError {
            throw GafferAPIError.badResponse(detail: describe(error))
        }
    }

    static func describe(_ error: DecodingError) -> String {
        func path(_ ctx: DecodingError.Context) -> String {
            ctx.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
        }
        switch error {
        case let .keyNotFound(key, ctx): return "missing \(path(ctx)).\(key.stringValue)"
        case let .typeMismatch(_, ctx): return "wrong type at \(path(ctx)): \(ctx.debugDescription)"
        case let .valueNotFound(_, ctx): return "null at \(path(ctx))"
        case let .dataCorrupted(ctx): return "bad data at \(path(ctx)): \(ctx.debugDescription)"
        @unknown default: return "\(error)"
        }
    }
}

final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let progress: (@Sendable (Double) -> Void)?

    init(progress: (@Sendable (Double) -> Void)?) {
        self.progress = progress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        progress?(min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
    }
}
