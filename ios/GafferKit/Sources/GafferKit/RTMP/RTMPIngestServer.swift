import CoreMedia
import CoreVideo
import Foundation
import Network
import os

/// An RTMP ingest server for one publisher (the Blackmagic camera's streaming encoder): listens on TCP,
/// runs `RTMPServerSession` per connection, decodes H.264 and keeps the latest frame.
/// All socket and session work runs on `queue`; `onStatus`/`onFrame` are called from it or from a
/// VideoToolbox thread, and `latestFrame()`/`status` are safe from any thread.
public final class RTMPIngestServer: @unchecked Sendable {
    public struct Status: Equatable, Sendable {
        public enum State: Equatable, Sendable {
            case stopped
            case starting
            case listening
            case failed(String)
        }

        public var state: State = .stopped
        public var port: UInt16
        /// Remote address of the publisher, while connected.
        public var peer: String?
        public var publishing: String?
        /// "H.264 High 4.1"
        public var codec: String?
        public var width: Int?
        public var height: Int?
        /// Decoded frames per second over the last 2 s.
        public var fps: Double = 0
        public var framesReceived = 0
        public var framesDecoded = 0
        public var decodeErrors = 0
        public var bytesReceived: UInt64 = 0
        public var lastFrameAt: Date?
        /// From `publish` to the first decoded frame.
        public var firstFrameLatency: TimeInterval?
        /// What's wrong right now, in words for the user (wrong codec, wrong key…).
        public var problem: String?
        /// Recent events, newest last.
        public var log: [String] = []
        /// Total log lines ever written (the ring above keeps the last 30).
        public var logSequence = 0
        public var connections = 0
        /// Number of the connection now publishing (counts from 1, strays included).
        public var publisherConnection: Int?

        public init(port: UInt16) {
            self.port = port
        }

        public var isReceiving: Bool {
            guard let lastFrameAt else { return false }
            return Date().timeIntervalSince(lastFrameAt) < 2
        }
    }

    public struct Options: Sendable {
        public var port: UInt16 = 1935
        /// nil/empty: any key is accepted.
        public var streamKey: String?
        public var limits = RTMPLimits()
        public var handshakeTimeout: TimeInterval = 10
        /// Drop a publisher that sends nothing for this long.
        public var idleTimeout: TimeInterval = 15
        /// Open connections at once (the publisher plus candidates still handshaking). A new connection
        /// replaces the current publisher only when it publishes itself, so a stray client (a port scanner,
        /// a browser) can never knock the camera off.
        public var maxConnections = 3

        public init(port: UInt16 = 1935, streamKey: String? = nil) {
            self.port = port
            self.streamKey = streamKey
        }
    }

    public let options: Options
    public let queue = DispatchQueue(label: "gaffer.rtmp")
    public var onStatus: (@Sendable (Status) -> Void)?
    public var onFrame: (@Sendable (CVPixelBuffer, CMTime) -> Void)?

    private let lock = NSLock()
    private var _status: Status
    private var latest: (image: CVPixelBuffer, pts: CMTime, at: Date)?

    // queue-confined
    private var listener: NWListener?
    /// The publisher whose video is used.
    private var current: Connection?
    private var open: [Int: Connection] = [:]
    private var connectionCount = 0
    private var notifyScheduled = false
    private var frameTimes: [Date] = []
    private var publishAt: Date?
    private var unsupportedLogged = false

    private final class Connection {
        let id: Int
        let nw: NWConnection
        var session: RTMPServerSession
        let decoder = H264Decoder()
        var lastDataAt = Date()
        var timer: DispatchSourceTimer?
        var peer = ""
        let openedAt = Date()
        var closed = false

        init(id: Int, nw: NWConnection, session: RTMPServerSession) {
            self.id = id
            self.nw = nw
            self.session = session
        }
    }

    public init(options: Options = Options()) {
        self.options = options
        _status = Status(port: options.port)
    }

    public var status: Status {
        lock.lock(); defer { lock.unlock() }
        return _status
    }

    public func latestFrame() -> (image: CVPixelBuffer, pts: CMTime, at: Date)? {
        lock.lock(); defer { lock.unlock() }
        return latest
    }

    /// The latest decoded frame as a guide JPEG.
    public func currentGuideJPEG() throws -> Data {
        guard let f = latestFrame() else { throw RTMPError.unsupported("No picture from the camera yet.") }
        guard Date().timeIntervalSince(f.at) < 3 else {
            throw RTMPError.unsupported("The camera's picture stopped \(Int(Date().timeIntervalSince(f.at))) s ago.")
        }
        return try GuideFrameEncoder.jpeg(from: f.image)
    }

    // MARK: Lifecycle

    public func start() {
        queue.async { self.startOnQueue() }
    }

    public func stop() {
        queue.async { self.stopOnQueue() }
    }

    private func startOnQueue() {
        guard listener == nil else { return }
        guard let port = NWEndpoint.Port(rawValue: options.port) else {
            update { $0.state = .failed("Port \(self.options.port) isn't valid.") }
            return
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: params, on: port)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self] st in self?.listenerState(st) }
            listener = l
            update { $0.state = .starting; $0.problem = nil }
            l.start(queue: queue)
        } catch {
            update { $0.state = .failed("Couldn't listen on port \(self.options.port): \(error.localizedDescription)") }
        }
    }

    private func stopOnQueue() {
        listener?.cancel()
        listener = nil
        for c in open.values { close(c, reason: nil) }
        open = [:]
        current = nil
        lock.lock(); latest = nil; lock.unlock()
        update {
            $0.state = .stopped
            $0.peer = nil
            $0.publishing = nil
            $0.fps = 0
        }
    }

    private func listenerState(_ st: NWListener.State) {
        switch st {
        case .ready:
            update { $0.state = .listening }
            log("Listening on port \(options.port)")
        case let .failed(err):
            let why: String
            if case let .posix(code) = err, code == .EADDRINUSE {
                why = "Port \(options.port) is already in use by another app."
            } else {
                why = err.localizedDescription
            }
            update { $0.state = .failed(why) }
            log("Listener failed: \(why)")
            listener?.cancel()
            listener = nil
        case let .waiting(err):
            update { $0.problem = "Waiting for the network: \(err.localizedDescription)" }
        case .cancelled:
            break
        default:
            break
        }
    }

    // MARK: Connections

    private func accept(_ nw: NWConnection) {
        let peer = Self.describe(nw.endpoint)
        guard open.count < options.maxConnections else {
            log("Refused a connection from \(peer) (\(open.count) already open)")
            nw.cancel()
            return
        }
        connectionCount += 1
        let n = connectionCount
        let c = Connection(id: n, nw: nw, session: RTMPServerSession(streamKey: options.streamKey, limits: options.limits))
        c.peer = peer
        c.decoder.onFrame = { [weak self] image, pts in self?.decoded(image, pts, connection: n) }
        open[n] = c
        let showPeer = current == nil
        update {
            $0.connections = n
            if showPeer { $0.peer = peer }
        }
        log("Connection from \(peer)")
        nw.stateUpdateHandler = { [weak self, weak c] st in
            guard let self, let c else { return }
            switch st {
            case .ready: self.receive(c)
            case let .failed(err): self.close(c, reason: "connection failed: \(err.localizedDescription)")
            case .cancelled: self.close(c, reason: nil)
            default: break
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self, weak c] in
            guard let self, let c, !c.closed else { return }
            let age = Date().timeIntervalSince(c.openedAt)
            if !c.session.isHandshakeDone && age > self.options.handshakeTimeout {
                self.close(c, reason: "no RTMP handshake within \(Int(self.options.handshakeTimeout)) s (is it really an RTMP encoder?)")
            } else if Date().timeIntervalSince(c.lastDataAt) > self.options.idleTimeout {
                self.close(c, reason: "nothing received for \(Int(self.options.idleTimeout)) s")
            }
            self.refreshFPS()
        }
        c.timer = timer
        timer.resume()
        nw.start(queue: queue)
    }

    private func receive(_ c: Connection) {
        c.nw.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, weak c] data, _, complete, error in
            guard let self, let c, !c.closed else { return }
            if let data, !data.isEmpty {
                c.lastDataAt = Date()
                self.ingest([UInt8](data), c)
                if c.closed { return }
            }
            if let error {
                self.close(c, reason: "receive error: \(error.localizedDescription)")
            } else if complete {
                self.close(c, reason: "the camera closed the connection")
            } else {
                self.receive(c)
            }
        }
    }

    private func ingest(_ bytes: [UInt8], _ c: Connection) {
        let out: RTMPServerSession.Output
        do {
            out = try c.session.receive(bytes)
        } catch {
            let why = (error as? RTMPError)?.errorDescription ?? "\(error)"
            // Before the handshake it's usually not the camera (a port scanner, a browser): log only.
            if c.session.isHandshakeDone && (current == nil || current === c) {
                update { $0.problem = "The stream was rejected: \(why)" }
            }
            close(c, reason: "protocol error: \(why)")
            return
        }
        let received = c.session.bytesReceived
        if c === current { update { $0.bytesReceived = received } }
        if !out.bytes.isEmpty {
            c.nw.send(content: Data(out.bytes), completion: .contentProcessed { [weak self, weak c] err in
                guard let self, let c, let err else { return }
                self.close(c, reason: "send failed: \(err.localizedDescription)")
            })
        }
        for e in out.events { handle(e, c) }
        if out.close {
            c.nw.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self, weak c] _ in
                guard let self, let c else { return }
                self.close(c, reason: "closed by Gaffer")
            })
        }
    }

    private func handle(_ e: RTMPServerSession.Event, _ c: Connection) {
        switch e {
        case .handshakeDone:
            log("RTMP handshake OK")
        case let .connect(app, tcUrl):
            log("connect app=\"\(app)\"\(tcUrl.map { " url=\($0)" } ?? "")")
        case let .publish(name, accepted):
            if accepted {
                if let old = current, old !== c { close(old, reason: "replaced by a new publish from \(c.peer)") }
                current = c
                publishAt = Date()
                unsupportedLogged = false
                frameTimes = []
                lock.lock(); latest = nil; lock.unlock()
                update {
                    $0.peer = c.peer
                    $0.publisherConnection = c.id
                    $0.publishing = name
                    $0.problem = nil
                    $0.codec = nil
                    $0.width = nil
                    $0.height = nil
                    $0.framesReceived = 0
                    $0.framesDecoded = 0
                    $0.decodeErrors = 0
                    $0.firstFrameLatency = nil
                    $0.bytesReceived = c.session.bytesReceived
                }
                log("Publishing \"\(name)\"")
            } else {
                let key = options.streamKey ?? ""
                update { $0.problem = "The camera used stream key \"\(name)\". Type \"\(key)\" as the stream key." }
                log("Rejected stream key \"\(name)\"")
            }
        case .unpublish:
            guard c === current else { return }
            c.decoder.flush()
            update { $0.publishing = nil }
            log("Camera stopped streaming")
        case let .metadata(w, h, fps, codec):
            var parts: [String] = []
            if let w, let h { parts.append("\(Int(w))×\(Int(h))") }
            if let fps { parts.append(String(format: "%.2f fps", fps)) }
            if let codec { parts.append(codec) }
            if !parts.isEmpty { log("Metadata: " + parts.joined(separator: ", ")) }
        case let .video(packet, ts):
            guard c === current else { return } // only a connection that published is shown
            video(packet, ts, c)
        case let .badVideo(why):
            guard c === current else { return }
            update { $0.decodeErrors += 1 }
            log("Bad video message: \(why)")
        case .audio:
            break
        }
    }

    private func video(_ p: FLVVideoPacket, _ ts: UInt32, _ c: Connection) {
        switch p {
        case let .avcConfig(cfg):
            do {
                try c.decoder.configure(cfg)
                let dims = c.decoder.dimensions
                update {
                    $0.codec = "H.264 \(cfg.profileName)"
                    $0.width = dims?.width
                    $0.height = dims?.height
                    $0.problem = nil
                }
                log("H.264 \(cfg.profileName) \(dims.map { "\($0.width)×\($0.height)" } ?? "")")
            } catch {
                let why = (error as? RTMPError)?.errorDescription ?? "\(error)"
                update { $0.problem = "The camera's H.264 settings couldn't be read: \(why)"; $0.decodeErrors += 1 }
                log("Bad AVC sequence header: \(why)")
            }
        case let .avcFrame(key, ct, data):
            update { $0.framesReceived += 1 }
            let result = c.decoder.decode(keyframe: key, dts: ts, compositionTime: ct, data: data)
            if case let .failed(why) = result {
                let errs = c.decoder.decodeErrors
                update { $0.decodeErrors = errs }
                if errs <= 5 || errs % 50 == 0 { log("Decode error (\(errs)): \(why); waiting for the next keyframe") }
            }
        case .endOfSequence:
            c.decoder.flush()
        case .info:
            break
        case let .unsupported(desc):
            update { $0.problem = desc; $0.codec = nil }
            if !unsupportedLogged {
                unsupportedLogged = true
                log(desc)
            }
        }
    }

    private func decoded(_ image: CVPixelBuffer, _ pts: CMTime, connection: Int) {
        let now = Date()
        lock.lock()
        latest = (image, pts, now)
        lock.unlock()
        onFrame?(image, pts)
        queue.async {
            guard self.current?.id == connection, let c = self.current else { return }
            self.frameTimes.append(now)
            let decodedCount = c.decoder.framesDecoded
            let errs = c.decoder.decodeErrors
            let first = self.status.firstFrameLatency == nil ? self.publishAt.map { now.timeIntervalSince($0) } : nil
            if let first { self.log(String(format: "First picture %.2f s after publish", first)) }
            self.update {
                $0.lastFrameAt = now
                $0.framesDecoded = decodedCount
                $0.decodeErrors = errs
                $0.width = CVPixelBufferGetWidth(image)
                $0.height = CVPixelBufferGetHeight(image)
                if let first { $0.firstFrameLatency = first }
            }
        }
    }

    private func refreshFPS() {
        let cutoff = Date().addingTimeInterval(-2)
        frameTimes.removeAll { $0 < cutoff }
        let fps = Double(frameTimes.count) / 2
        update { $0.fps = fps }
    }

    private func close(_ c: Connection, reason: String?) {
        guard !c.closed else { return }
        c.closed = true
        c.timer?.cancel()
        c.timer = nil
        c.decoder.invalidate()
        c.nw.stateUpdateHandler = nil
        c.nw.cancel()
        open[c.id] = nil
        if current === c {
            current = nil
            update { $0.peer = nil; $0.publishing = nil; $0.publisherConnection = nil; $0.fps = 0 }
        }
        if let reason {
            log("Disconnected: \(reason) (\(c.decoder.framesDecoded) frames decoded, \(c.decoder.decodeErrors) decode errors)")
        }
    }

    // MARK: Status

    private static let osLog = Logger(subsystem: "com.awtprod.gaffer", category: "rtmp")

    private func log(_ line: String) {
        Self.osLog.notice("\(line, privacy: .public)")
        let stamp = Self.timeFormatter.string(from: Date())
        update {
            $0.log.append("\(stamp) \(line)")
            $0.logSequence += 1
            if $0.log.count > 30 { $0.log.removeFirst($0.log.count - 30) }
        }
    }

    private func update(_ change: (inout Status) -> Void) {
        lock.lock()
        change(&_status)
        lock.unlock()
        scheduleNotify()
    }

    /// Coalesces status callbacks to ≤ 5 per second.
    private func scheduleNotify() {
        queue.async {
            guard !self.notifyScheduled else { return }
            self.notifyScheduled = true
            self.queue.asyncAfter(deadline: .now() + 0.2) {
                self.notifyScheduled = false
                self.onStatus?(self.status)
            }
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static func describe(_ e: NWEndpoint) -> String {
        switch e {
        case let .hostPort(host, _):
            switch host {
            case let .ipv4(a): return "\(a)"
            case let .ipv6(a): return "\(a)"
            case let .name(n, _): return n
            @unknown default: return "\(host)"
            }
        default:
            return "\(e)"
        }
    }
}
