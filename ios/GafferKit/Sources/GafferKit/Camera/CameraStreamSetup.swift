import Foundation
import Observation

/// "Set up the camera for me": upload the streaming XML, select it with the app's key, start the stream
/// and watch it come up — every step reported with the camera's own answer, so the first hardware test
/// says exactly which step failed.
@MainActor
@Observable
public final class CameraStreamSetup {
    public enum StepState: Sendable, Equatable {
        case pending, running, ok, warning, failed, skipped
    }

    public struct Step: Sendable, Equatable, Identifiable {
        public enum Kind: String, Sendable, CaseIterable {
            case reach, ready, upload, select, start, streaming, receiving, stop
        }

        public var id: Kind
        public var title: String
        public var state: StepState = .pending
        /// One or two sentences: what happened and what to do.
        public var detail: String?
        /// The camera's raw answer ("PUT /livestreams/0/start → HTTP 204").
        public var raw: String?

        public init(id: Kind, title: String) {
            self.id = id
            self.title = title
        }
    }

    /// What the camera holds compared with what this phone needs now.
    public enum Freshness: Sendable, Equatable {
        case unknown
        /// No Gaffer settings on the camera yet.
        case notInstalled
        case current
        /// The camera's Gaffer settings point somewhere else (the phone's address or port changed).
        case stale(cameraURL: String)
    }

    public struct Timing: Sendable {
        public var poll: Duration = .seconds(1)
        public var streamingTimeout: Duration = .seconds(30)
        public var stopTimeout: Duration = .seconds(10)
        public var receivingTimeout: Duration = .seconds(10)
        public init() {}
    }

    public private(set) var host: String?
    public private(set) var product: String?
    /// The camera answered HTTP at all.
    public private(set) var reachable: Bool?
    public private(set) var reachProblem: String?
    public private(set) var steps: [Step] = []
    public private(set) var running = false
    public private(set) var checking = false
    public private(set) var status: LivestreamStatus?
    public private(set) var freshness: Freshness = .unknown
    /// The run reached a final state.
    public private(set) var outcome: StepState?

    @ObservationIgnored private let http: CameraHTTP
    @ObservationIgnored private let clock: WriteClock
    @ObservationIgnored public var timing: Timing
    /// True once the in-app receiver has a picture (final confirmation).
    @ObservationIgnored public var receiving: (@MainActor () -> Bool)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    public init(http: CameraHTTP, clock: WriteClock = SystemWriteClock(), timing: Timing = Timing()) {
        self.http = http
        self.clock = clock
        self.timing = timing
    }

    public var isBusy: Bool { task != nil }

    /// Stops whatever is running (leaving the screen). The camera keeps doing what it was told.
    public func cancel() {
        generation += 1
        task?.cancel()
        task = nil
        running = false
        checking = false
        for i in steps.indices where steps[i].state == .running {
            steps[i].state = .skipped
            steps[i].detail = "Stopped: you left the screen."
        }
    }

    // MARK: Public actions

    /// Finds the camera (the typed address first, then the hotspot range), then reads whether its Gaffer
    /// settings match `platform`.
    public func check(hosts: [String], platform: GafferStreamPlatform?) {
        start { me, g in
            me.checking = true
            defer { if me.generation == g { me.checking = false } }
            await me.find(hosts, g)
            guard me.live(g), me.reachable == true, let platform else { return }
            await me.readFreshness(platform, g)
        }
    }

    /// The whole setup on `host`.
    public func run(host: String, platform: GafferStreamPlatform) {
        self.host = host
        start { me, g in await me.runSteps(platform, g) }
    }

    /// "Stop camera stream".
    public func stopStream() {
        guard let host else { return }
        start { me, g in
            me.steps = [Step(id: .stop, title: "Stop the camera's stream")]
            me.outcome = nil
            me.running = true
            defer { if me.generation == g { me.running = false } }
            guard let api = try? BlackmagicStreamAPI(host: host) else { return }
            let ok = await me.stopAndWait(api, step: .stop, g)
            if me.live(g) { me.outcome = ok ? .ok : .failed }
        }
    }

    // MARK: Plumbing

    private func live(_ g: Int) -> Bool { g == generation && !Task.isCancelled }

    private func start(_ body: @escaping @MainActor (CameraStreamSetup, Int) async -> Void) {
        generation += 1
        task?.cancel()
        let g = generation
        task = Task { [weak self] in
            guard let self else { return }
            await body(self, g)
            if self.generation == g { self.task = nil }
        }
    }

    private func sleep(_ d: Duration) async -> Bool {
        do {
            try await clock.sleep(for: d)
            return true
        } catch {
            return false // cancelled
        }
    }

    struct Answer {
        var status: Int?
        var body: Data
        var error: String?
        var line: String
        var ok: Bool { status.map { (200..<300).contains($0) } ?? false }
        var text: String { String(decoding: body.prefix(1500), as: UTF8.self) }
    }

    /// One request; never throws: a transport failure becomes an answer with `error`.
    private func send(_ r: URLRequest) async -> Answer {
        let what = "\(r.httpMethod ?? "GET") \(r.url?.path.replacingOccurrences(of: "/control/api/v1", with: "") ?? "")"
        do {
            let (status, body) = try await http.send(r)
            let shown = body.isEmpty ? "" : "\n" + BlackmagicParse.pretty(body)
            return Answer(status: status, body: body, error: nil, line: "\(what) → HTTP \(status)\(shown)")
        } catch {
            let why = (error as? URLError)?.localizedDescription ?? error.localizedDescription
            return Answer(status: nil, body: Data(), error: why, line: "\(what) → no answer: \(why)")
        }
    }

    private func index(_ k: Step.Kind) -> Int? { steps.firstIndex { $0.id == k } }

    private func set(_ k: Step.Kind, _ state: StepState, _ detail: String? = nil, raw: String? = nil, _ g: Int) {
        guard live(g), let i = index(k) else { return }
        steps[i].state = state
        if let detail { steps[i].detail = detail }
        if let raw { steps[i].raw = [steps[i].raw, raw].compactMap { $0 }.joined(separator: "\n") }
    }

    private func set(_ k: Step.Kind, _ state: StepState, _ g: Int) { set(k, state, nil, raw: nil, g) }

    private func fail(_ k: Step.Kind, _ detail: String, raw: String? = nil, _ g: Int) {
        set(k, .failed, detail, raw: raw, g)
        guard live(g) else { return }
        for i in steps.indices where steps[i].state == .pending { steps[i].state = .skipped }
        outcome = .failed
    }

    // MARK: Find + freshness

    private func find(_ hosts: [String], _ g: Int) async {
        reachable = nil
        reachProblem = nil
        product = nil
        var ordered: [String] = []
        for h in hosts.map({ $0.trimmingCharacters(in: .whitespaces) }) where !h.isEmpty && !ordered.contains(h) { ordered.append(h) }
        guard let first = ordered.first else { return }
        let rest = Array(ordered.dropFirst())
        // The typed/saved address first (longer timeout), then the rest concurrently.
        for batch in [[first], rest] where !batch.isEmpty {
            let found = await withTaskGroup(of: (String, Answer)?.self) { group -> (String, Answer)? in
                for h in batch {
                    guard let api = try? BlackmagicStreamAPI(host: h) else { continue }
                    group.addTask { [http] in
                        let r = api.get(BlackmagicStreamAPI.product, timeout: batch.count == 1 ? 3 : 1.5)
                        guard let (s, b) = try? await http.send(r) else { return nil }
                        return (h, Answer(status: s, body: b, error: nil, line: ""))
                    }
                }
                for await hit in group { if let hit { group.cancelAll(); return hit } }
                return nil
            }
            guard live(g) else { return }
            if let (h, a) = found {
                host = h
                reachable = true
                product = Self.productLine(a)
                return
            }
        }
        reachable = false
        let tried = rest.isEmpty ? first : "\(first) or \(rest.first ?? "")\(rest.count > 1 ? "–" + (rest.last ?? "") : "")"
        reachProblem = "No answer from \(tried). Turn on the camera's network access (Blackmagic Camera Setup → web media manager) and connect it to this phone with USB-C and Personal Hotspot on, or set up the stream on the camera itself."
    }

    static func productLine(_ a: Answer) -> String? {
        guard a.ok, let o = BlackmagicParse.object(a.body) else { return a.status.map { "answered HTTP \($0)" } }
        let name = [o["productName"] as? String, (o["deviceName"] as? String).map { "“\($0)”" }].compactMap { $0 }.joined(separator: " ")
        let sw = (o["softwareVersion"] as? String).map { ", software \($0)" } ?? ""
        return name.isEmpty ? nil : name + sw
    }

    private func readFreshness(_ platform: GafferStreamPlatform, _ g: Int) async {
        guard let host, let api = try? BlackmagicStreamAPI(host: host) else { return }
        let a = await send(api.get(BlackmagicStreamAPI.customPlatform(GafferStreamPlatform.fileName)))
        guard live(g) else { return }
        freshness = Self.freshness(a, platform)
        let s = await send(api.get(BlackmagicStreamAPI.status))
        guard live(g) else { return }
        status = LivestreamStatus.parse(s.body)
    }

    static func freshness(_ a: Answer, _ platform: GafferStreamPlatform) -> Freshness {
        if a.status == 404 { return .notInstalled }
        guard a.ok, let services = StreamingXML.parse(a.body) else { return .unknown }
        let urls = services.filter { $0.name == GafferStreamPlatform.serviceName }.flatMap(\.serverURLs)
        guard let first = urls.first else { return .notInstalled }
        let keyOK = services.first { $0.name == GafferStreamPlatform.serviceName }?.key.map { $0 == platform.streamKey } ?? true
        return urls.contains(platform.url) && keyOK ? .current : .stale(cameraURL: first)
    }

    // MARK: The run

    private func runSteps(_ platform: GafferStreamPlatform, _ g: Int) async {
        guard let host, let api = try? BlackmagicStreamAPI(host: host) else { return }
        running = true
        outcome = nil
        defer { if generation == g { running = false } }
        steps = [
            Step(id: .reach, title: "Reach the camera at \(host)"),
            Step(id: .ready, title: "Check the camera can stream"),
            Step(id: .upload, title: "Upload the stream settings (\(GafferStreamPlatform.fileName))"),
            Step(id: .select, title: "Choose “\(GafferStreamPlatform.serviceName)” with this phone's key"),
            Step(id: .start, title: "Start the stream"),
            Step(id: .streaming, title: "Wait for the camera to say Streaming"),
        ]
        if receiving != nil { steps.append(Step(id: .receiving, title: "Picture arrives on this phone")) }

        // 1. Reach
        set(.reach, .running, g)
        var a = await send(api.get(BlackmagicStreamAPI.product))
        guard live(g) else { return }
        if a.status == nil {
            return fail(.reach, "No answer from \(api.url("").absoluteString). Turn on the camera's network access (Blackmagic Camera Setup → web media manager) and check it is tethered to this phone.", raw: a.line, g)
        }
        reachable = true
        product = Self.productLine(a)
        set(.reach, .ok, product ?? "The camera answered.", raw: a.line, g)

        // 2. Ready: status (documented), availability (undocumented), stop a running stream first.
        set(.ready, .running, g)
        a = await send(api.get(BlackmagicStreamAPI.status))
        guard live(g) else { return }
        guard a.ok else {
            return fail(.ready, a.status == 404 || a.status == 501
                        ? "This camera's REST API has no livestream control (HTTP \(a.status ?? 0)). Set the stream up on the camera instead (below)."
                        : "The camera didn't give its stream status.", raw: a.line, g)
        }
        status = LivestreamStatus.parse(a.body)
        var notes: [String] = []
        var raw = a.line
        let av = await send(api.get(BlackmagicStreamAPI.available))
        guard live(g) else { return }
        raw += "\n" + av.line
        if av.ok, let availability = LivestreamAvailability.parse(av.body) {
            if !availability.available {
                let why = availability.reasons.isEmpty ? "it gave no reason" : availability.reasons.joined(separator: "; ")
                return fail(.ready, "The camera says it can't stream now: \(why).", raw: raw, g)
            }
            notes.append("The camera says it can stream.")
        } else {
            notes.append("Availability not reported (HTTP \(av.status.map(String.init) ?? "none")); carrying on.")
        }
        if let s = status, s.state != .idle {
            set(.ready, .running, "Stopping the camera's current stream (\(s.state.word)) first…", raw: raw, g)
            raw = ""
            guard await stopAndWait(api, step: .ready, g) else { return }
            notes.append("Stopped the stream that was running.")
        }
        set(.ready, .ok, (["Stream status: \(status?.text ?? "unreadable")."] + notes).joined(separator: " "), raw: raw.isEmpty ? nil : raw, g)

        // 3. Upload
        set(.upload, .running, "Server \(platform.url)", g)
        a = await send(api.putXML(BlackmagicStreamAPI.customPlatform(GafferStreamPlatform.fileName), platform.xml()))
        guard live(g) else { return }
        guard a.ok else {
            return fail(.upload, "The camera refused the stream settings (HTTP \(a.status.map(String.init) ?? "none")). Its answer is below.", raw: a.line, g)
        }
        let list = await send(api.get(BlackmagicStreamAPI.customPlatforms))
        guard live(g) else { return }
        let files = BlackmagicList.parse(list.body) ?? []
        if files.contains(GafferStreamPlatform.fileName) {
            set(.upload, .ok, "Stored on the camera for \(platform.url).", raw: a.line + "\n" + list.line, g)
        } else {
            set(.upload, .warning, "Uploaded, but the camera's list of custom platforms doesn't show \(GafferStreamPlatform.fileName).", raw: a.line + "\n" + list.line, g)
        }
        freshness = .current

        // 4. Select
        set(.select, .running, g)
        let plats = await send(api.get(BlackmagicStreamAPI.platforms))
        guard live(g) else { return }
        var selectRaw = plats.line
        let names = BlackmagicList.parse(plats.body)
        if let names, !names.contains(GafferStreamPlatform.serviceName) {
            return fail(.select, "The camera's platform list doesn't include “\(GafferStreamPlatform.serviceName)”, so it didn't take the uploaded settings. Its list is below.", raw: selectRaw, g)
        }
        guard let put = try? api.putJSON(BlackmagicStreamAPI.activePlatform, platform.activePlatform) else { return }
        a = await send(put)
        guard live(g) else { return }
        selectRaw += "\n" + a.line
        guard a.ok else {
            return fail(.select, "The camera refused the platform choice (HTTP \(a.status.map(String.init) ?? "none")).", raw: selectRaw, g)
        }
        let back = await send(api.get(BlackmagicStreamAPI.activePlatform))
        guard live(g) else { return }
        selectRaw += "\n" + back.line
        if let active = ActivePlatform.parse(back.body) {
            if active.platform != GafferStreamPlatform.serviceName || (active.key ?? "") != platform.streamKey {
                return fail(.select, "The camera still has “\(active.platform)” selected (key \(active.key.map { "“\($0)”" } ?? "none")).", raw: selectRaw, g)
            }
            set(.select, .ok, "Platform \(active.platform), server \(active.server), quality \(active.quality).", raw: selectRaw, g)
        } else {
            set(.select, .warning, "Chosen, but the camera's answer couldn't be read back.", raw: selectRaw, g)
        }

        // 5. Start
        set(.start, .running, g)
        a = await send(api.put(BlackmagicStreamAPI.start))
        guard live(g) else { return }
        guard a.ok else {
            return fail(.start, "The camera didn't start the stream (HTTP \(a.status.map(String.init) ?? "none")).", raw: a.line, g)
        }
        set(.start, .ok, "Asked the camera to start.", raw: a.line, g)

        // 6. Poll status
        set(.streaming, .running, g)
        let startedAt = clock.now()
        let deadline = startedAt + timing.streamingTimeout
        var lastLine = ""
        while live(g) {
            a = await send(api.get(BlackmagicStreamAPI.status))
            guard live(g) else { return }
            lastLine = a.line
            let s = LivestreamStatus.parse(a.body)
            if let s { status = s }
            switch s?.state {
            case .streaming?:
                set(.streaming, .ok, s?.text, raw: lastLine, g)
            case .interrupted?:
                return fail(.streaming, "The camera lost the connection to \(platform.url) (Interrupted). Keep this screen open (the receiver only runs here) and check the address below matches the phone's.", raw: lastLine, g)
            case .idle? where clock.now() - startedAt >= .seconds(3):
                return fail(.streaming, "The camera went back to Idle without streaming.", raw: lastLine, g)
            default:
                set(.streaming, .running, "Camera: \(s?.text ?? "status unreadable")", g)
            }
            if s?.state == .streaming { break }
            if clock.now() >= deadline {
                return fail(.streaming, "After \(Int(timing.streamingTimeout.components.seconds)) s the camera still says \(s?.state.word ?? "nothing readable"). It can't reach \(platform.url): check Personal Hotspot is on and the phone's address below.", raw: lastLine, g)
            }
            guard await sleep(timing.poll) else { return }
        }
        guard live(g) else { return }

        // 7. The phone's own receiver
        if let receiving {
            set(.receiving, .running, g)
            let until = clock.now() + timing.receivingTimeout
            while live(g), !receiving(), clock.now() < until {
                guard await sleep(timing.poll) else { return }
            }
            guard live(g) else { return }
            if receiving() {
                set(.receiving, .ok, "The picture is arriving.", g)
            } else {
                set(.receiving, .warning, "The camera says Streaming, but no picture reached this phone's receiver. The camera may be sending to another address; push the settings again.", g)
                outcome = .warning
                return
            }
        }
        outcome = .ok
    }

    /// PUT stop, then poll until Idle. Reports into `step`.
    private func stopAndWait(_ api: BlackmagicStreamAPI, step: Step.Kind, _ g: Int) async -> Bool {
        set(step, .running, g)
        let a = await send(api.put(BlackmagicStreamAPI.stop))
        guard live(g) else { return false }
        guard a.ok else {
            fail(step, "The camera didn't accept Stop (HTTP \(a.status.map(String.init) ?? "none")).", raw: a.line, g)
            return false
        }
        var raw = a.line
        let deadline = clock.now() + timing.stopTimeout
        while live(g) {
            let s = await send(api.get(BlackmagicStreamAPI.status))
            guard live(g) else { return false }
            let parsed = LivestreamStatus.parse(s.body)
            if let parsed { status = parsed }
            if parsed?.state == .idle {
                raw += "\n" + s.line
                if step == .stop { set(step, .ok, "The camera's stream is stopped.", raw: raw, g) } else { set(step, .running, raw: raw, g) }
                return true
            }
            if clock.now() >= deadline {
                fail(step, "The camera still says \(parsed?.state.word ?? "nothing readable") after Stop.", raw: raw + "\n" + s.line, g)
                return false
            }
            guard await sleep(timing.poll) else { return false }
        }
        return false
    }
}
