import Foundation
import Observation

// The live guide loop (contract "Live guide"): set the plan's lights one at a time, each soloed, by
// asking the server about the current frame until it says "good" twice in a row; then turn every
// placed light on and let the server balance the values. Everything outside this file is injected,
// so the sequencing, solo, lock, speech, backoff, cap and cancellation rules are unit-tested.

/// The lights, as the guide needs them.
@MainActor
public protocol GuideLightControl: AnyObject {
    func isConnected(_ lightId: String) -> Bool
    /// What the light is doing now, as far as the app knows.
    func currentSetting(_ lightId: String) -> LightSetting?
    /// Sends a complete setting; returns once the light accepted it.
    func apply(_ setting: LightSetting) async throws
}

/// The live picture.
@MainActor
public protocol GuideFrameProvider: AnyObject {
    /// The current frame as a JPEG within the contract's limits (long edge ≤ 768, ≤ 300 KB).
    func guideFrameJPEG() async throws -> Data
}

public enum GuideCue: Sendable, Equatable {
    /// A repeated instruction (instead of saying it again).
    case tick
    /// A light was locked in place.
    case locked
    /// The whole setup is done.
    case finished
    /// Something went wrong (server lost, no picture).
    case problem
}

/// Speech and sound. `speak` returns when the line has been spoken, replaced by a newer line, or stopped.
@MainActor
public protocol GuideVoice: AnyObject {
    func speak(_ line: String) async
    func cue(_ cue: GuideCue)
    func stop()
}

/// The server call (`POST /v1/sessions/{id}/guide`), already bound to the session.
public typealias GuideCall = @Sendable (GuideRequest) async throws -> GuideTick

public struct GuideConfig: Sendable {
    /// Consecutive `good` ticks that lock a light.
    public var lockAfterGood = 2
    /// Next tick starts no sooner than this after the previous answer arrived (and after it was spoken).
    public var minTickSpacing: Duration = .seconds(1)
    /// Wait after switching lights before grabbing a frame (the light ramps; the stream lags).
    public var settleDelay: Duration = .milliseconds(700)
    /// How long the "<light> is set" moment stays on screen before the next light.
    public var lockPause: Duration = .milliseconds(1500)
    public var captureBaseline = true
    public var balanceMaxTicks = 20
    public var balanceMaxDuration: Duration = .seconds(180)
    /// Delays after consecutive errors; the last one repeats.
    public var backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)]
    /// Retry delay after 409 `busy`.
    public var busyRetry: Duration = .seconds(1)

    public init() {}
}

/// One plan light in setup order.
public struct GuideLight: Sendable, Equatable, Identifiable {
    public enum Status: Sendable, Equatable {
        case waiting
        case active
        case set
        case skipped(String)
    }

    public var id: String
    public var name: String
    public var role: PlacementRole
    public var position: String
    public var lookFor: String?
    public var planSetting: LightSetting
    /// The plan setting plus whatever the guide changed.
    public var setting: LightSetting
    public var status: Status = .waiting

    public init(id: String, name: String, role: PlacementRole, position: String, lookFor: String?, planSetting: LightSetting) {
        self.id = id
        self.name = name
        self.role = role
        self.position = position
        self.lookFor = lookFor
        self.planSetting = planSetting
        self.setting = planSetting
    }

    public var isSet: Bool { status == .set }
}

public enum GuidePhase: Sendable, Equatable {
    case ready
    case position
    case balance
    case finished
    case stopped
}

/// What the status light on screen shows (always with a word and a shape, not colour alone).
public enum GuideIndicator: Sendable, Equatable {
    case working
    case move
    case good
    case cantTell
    case locked
    case problem
    case paused
    case done
}

public enum GuideOutcome: Sendable, Equatable {
    case lit
    case gaveUp(String)
    case failed(String)
}

/// A value the guide changed on a light (balance step and position-step dimming).
public struct GuideChange: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var lightId: String
    public var lightName: String
    public var from: LightSetting?
    public var to: LightSetting
    public var undone = false

    public init(id: UUID = UUID(), lightId: String, lightName: String, from: LightSetting?, to: LightSetting) {
        self.id = id
        self.lightId = lightId
        self.lightName = lightName
        self.from = from
        self.to = to
    }

    /// "Key 55 → 48 %", "Rim 4300 → 5000 K", "Fill on", "Back hue 185 → 200°".
    public var text: String {
        guard let from else { return "\(lightName) → \(Self.describe(to))" }
        return "\(lightName) \(Self.delta(from, to))"
    }

    static func describe(_ s: LightSetting) -> String {
        guard s.power else { return "off" }
        switch s.mode {
        case .cct: return "\(s.brightness) % \(s.cctK.map { "\($0) K" } ?? "")".trimmingCharacters(in: .whitespaces)
        case .hsi: return "\(s.brightness) % hue \(s.hue ?? 0)°"
        }
    }

    static func delta(_ a: LightSetting, _ b: LightSetting) -> String {
        if a.power != b.power { return b.power ? "on (\(describe(b)))" : "off" }
        if a.mode != b.mode { return "\(describe(a)) → \(describe(b))" }
        var parts: [String] = []
        if a.brightness != b.brightness { parts.append("\(a.brightness) → \(b.brightness) %") }
        if a.cctK != b.cctK, let k = b.cctK { parts.append("\(a.cctK.map(String.init) ?? "?") → \(k) K") }
        if a.gm != b.gm, let g = b.gm { parts.append("G/M \(a.gm ?? 0) → \(g)") }
        if a.hue != b.hue, let h = b.hue { parts.append("hue \(a.hue ?? 0) → \(h)°") }
        if a.saturation != b.saturation, let s = b.saturation { parts.append("sat \(a.saturation ?? 0) → \(s)") }
        return parts.isEmpty ? "unchanged" : parts.joined(separator: ", ")
    }
}

public struct GuideState: Sendable, Equatable {
    public var phase: GuidePhase = .ready
    public var lights: [GuideLight] = []
    /// Index into `lights` during the position step.
    public var index: Int?
    public var indicator: GuideIndicator = .working
    /// The big line on screen (usually what was just said).
    public var instruction = ""
    public var detail: String?
    /// Server/picture trouble, with what to do.
    public var problem: String?
    /// Lights that didn't respond, by name.
    public var lightIssues: [String] = []
    public var goodStreak = 0
    /// Ticks of the current step (this light, or balance), oldest first, ≤ 6.
    public var history: [GuideHistoryItem] = []
    public var pendingFeedback: String?
    public var changes: [GuideChange] = []
    public var balanceTicks = 0
    public var outcome: GuideOutcome?
    public var paused = false
    /// Requests answered (diagnostics).
    public var ticks = 0
    /// Last `say` from the server, unmodified.
    public var lastSay: String?
    /// What the phone measured on the frame behind the answer on screen (nil until the first answer;
    /// `.skipped` when that tick went out without a measurement).
    public var measure: MeasureOutcome?

    public var currentLight: GuideLight? { index.flatMap { lights.indices.contains($0) ? lights[$0] : nil } }
    public var setCount: Int { lights.filter(\.isSet).count }
}

/// "Don't repeat the same line back-to-back more than once": the first time a line is spoken, it may be
/// repeated once; after that an identical line becomes a short tick sound until something new is said.
public struct SpeechDeduper: Sendable, Equatable {
    public enum Decision: Sendable, Equatable { case speak, tick }
    private var last: String?
    private var repeats = 0

    public init() {}

    public mutating func decide(_ line: String) -> Decision {
        let n = Self.normalize(line)
        guard !n.isEmpty else { return .tick }
        if n == last {
            repeats += 1
            return repeats >= 2 ? .tick : .speak
        }
        last = n
        repeats = 0
        return .speak
    }

    public mutating func reset() {
        last = nil
        repeats = 0
    }

    static func normalize(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == " " })
            .split(separator: " ").joined(separator: " ")
    }
}

@MainActor
@Observable
public final class GuideEngine {
    public private(set) var state = GuideState()

    @ObservationIgnored private let lightsControl: GuideLightControl
    @ObservationIgnored private let frames: GuideFrameProvider
    @ObservationIgnored private let voice: GuideVoice
    @ObservationIgnored private let call: GuideCall
    @ObservationIgnored private let measure: GuideMeasure?
    /// The measurement sent with the request in flight; shown once its answer arrives.
    @ObservationIgnored private var sentMeasure: MeasureOutcome?
    @ObservationIgnored private let clock: WriteClock
    @ObservationIgnored public let config: GuideConfig
    /// Every light in the plan (including unused ones) for `lightStates`.
    @ObservationIgnored private let allPlanLightIds: [String]
    /// `unused` placements: switched off with the others while soloing.
    @ObservationIgnored private let unusedOff: [LightSetting]

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var baselines: [String: Data] = [:]
    /// The face measured on the last tick that found one: the measurer follows this person across ticks.
    @ObservationIgnored private var subject: FaceBox?
    @ObservationIgnored private var historyOwner: String?
    @ObservationIgnored private var deduper = SpeechDeduper()
    @ObservationIgnored private var errorStreak = 0
    @ObservationIgnored private var busyStreak = 0
    @ObservationIgnored private var announcedProblem = false
    @ObservationIgnored private var balanceStart: Duration?
    /// When the guide was paused, so paused time is not counted against the balance time cap.
    @ObservationIgnored private var pausedAt: Duration?
    /// Set lights that are still off in balance: not connected when balance turned the lights on, or they did
    /// not take the switch-on. Retried every tick; balance does not finish while any is left.
    @ObservationIgnored private var balanceMissing: Set<String> = []
    /// Lights whose value changes were skipped because they were not connected (reported once each).
    @ObservationIgnored private var skippedOffline: Set<String> = []
    @ObservationIgnored private var balanceLightsOn = false
    /// Demo tour: stop the loop (silently, keeping the screen) when this returns true.
    @ObservationIgnored public var freezeWhen: ((GuideState) -> Bool)?

    /// `names`: light id → the user's label. Placements are kept in plan order; `unused` ones are left out.
    public init(plan: Plan, names: [String: String], lights: GuideLightControl, frames: GuideFrameProvider,
                voice: GuideVoice, call: @escaping GuideCall, measure: GuideMeasure? = nil,
                clock: WriteClock = SystemWriteClock(), config: GuideConfig = GuideConfig()) {
        self.lightsControl = lights
        self.frames = frames
        self.voice = voice
        self.call = call
        self.measure = measure
        self.clock = clock
        self.config = config
        allPlanLightIds = plan.placements.map(\.lightId)
        unusedOff = plan.placements.filter { $0.role == .unused }.map { p in
            var s = p.setting
            s.lightId = p.lightId
            s.power = false
            return s
        }
        state.lights = plan.placements.filter { $0.role != .unused }.map { p in
            var s = p.setting
            s.lightId = p.lightId
            s.power = true
            return GuideLight(id: p.lightId, name: names[p.lightId] ?? p.role.rawValue.capitalized, role: p.role,
                              position: p.position, lookFor: p.lookFor, planSetting: s)
        }
    }

    public var isRunning: Bool { task != nil }

    // MARK: Controls

    public func start() {
        guard state.phase == .ready || state.phase == .stopped else { return }
        state.outcome = nil
        state.paused = false
        if state.lights.isEmpty {
            finish(.failed("The plan has no lights to set. Add lights and plan again."))
            return
        }
        if let first = state.lights.firstIndex(where: { !$0.isSet }) {
            enterLight(first)
        } else {
            enterBalance()
        }
        launch()
    }

    /// Stop guiding: cancel the request in flight and speech; the lights stay as they are.
    public func stop() {
        halt()
        voice.stop()
        if state.phase != .finished { state.phase = .stopped }
        state.paused = false
    }

    public func pause() {
        guard state.phase == .position || state.phase == .balance, !state.paused else { return }
        halt()
        voice.stop()
        pausedAt = clock.now()
        state.paused = true
        state.indicator = .paused
    }

    public func resume() {
        guard state.paused else { return }
        if let p = pausedAt, let s = balanceStart { balanceStart = s + (clock.now() - p) }
        pausedAt = nil
        state.paused = false
        state.indicator = .working
        launch()
    }

    /// "Looks good, next": lock the current light now.
    public func next() {
        guard state.phase == .position, let i = state.index else { return }
        halt()
        voice.stop()
        state.paused = false
        launch { engine, g in await engine.lock(i, g) }
    }

    /// Back to the previous light (or, from balance, the last light).
    public func back() {
        let target: Int?
        switch state.phase {
        case .position:
            target = state.index.flatMap { $0 > 0 ? $0 - 1 : nil }
        case .balance, .finished:
            target = state.lights.lastIndex(where: { $0.status != .waiting })
        default:
            target = nil
        }
        guard let target else { return }
        halt()
        voice.stop()
        if let i = state.index, state.lights[i].status == .active { state.lights[i].status = .waiting }
        state.paused = false
        state.outcome = nil
        balanceLightsOn = false
        state.phase = .position
        enterLight(target)
        launch()
    }

    /// Typed or quick-chip feedback; sent with the next tick.
    public func sendFeedback(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        state.pendingFeedback = t.isEmpty ? nil : t
    }

    /// Reverts the most recent value change (finished state). Returns what went wrong, if anything.
    @discardableResult
    public func undoLastChange() async -> String? {
        guard !isRunning, let i = state.changes.lastIndex(where: { !$0.undone }) else { return nil }
        let change = state.changes[i]
        guard let from = change.from else {
            state.changes[i].undone = true
            return nil
        }
        do {
            try await lightsControl.apply(from)
        } catch {
            let msg = "\(change.lightName) didn't take the undo: \(error.localizedDescription)"
            state.lightIssues.append(msg)
            return msg
        }
        state.changes[i].undone = true
        if let li = state.lights.firstIndex(where: { $0.id == change.lightId }) { state.lights[li].setting = from }
        return nil
    }

    /// Where every placed light ended up (for "Save these as the plan's settings").
    public var finalSettings: [LightSetting] {
        state.lights.filter(\.isSet).map { lightsControl.currentSetting($0.id) ?? $0.setting }
    }

    // MARK: Loop plumbing

    private func live(_ g: Int) -> Bool { g == generation && !Task.isCancelled }

    private func halt() {
        generation += 1
        task?.cancel()
        task = nil
    }

    private func launch(prelude: (@MainActor (GuideEngine, Int) async -> Void)? = nil) {
        generation += 1
        let g = generation
        task = Task { [weak self] in
            guard let self else { return }
            if let prelude { await prelude(self, g) }
            await self.run(g)
            if self.generation == g { self.task = nil }
        }
    }

    private func checkFreeze(_ g: Int) {
        guard live(g), let freezeWhen, freezeWhen(state) else { return }
        halt()
    }

    private func run(_ g: Int) async {
        while live(g) {
            switch state.phase {
            case .position: await runPosition(g)
            case .balance: await runBalance(g)
            case .ready, .finished, .stopped: return
            }
        }
    }

    private func sleep(_ d: Duration) async -> Bool {
        guard d > .zero else { return true }
        do {
            try await clock.sleep(for: d)
            return true
        } catch {
            return false // cancelled
        }
    }

    private func say(_ line: String, _ g: Int) async {
        guard live(g) else { return }
        await voice.speak(line)
    }

    private func sayServerLine(_ line: String, _ g: Int) async {
        guard live(g) else { return }
        switch deduper.decide(line) {
        case .speak: await voice.speak(line)
        case .tick: voice.cue(.tick)
        }
    }

    // MARK: Position step

    private func enterLight(_ i: Int) {
        state.phase = .position
        state.index = i
        state.lights[i].status = .active
        if historyOwner != state.lights[i].id {
            historyOwner = state.lights[i].id
            state.history = []
            state.goodStreak = 0
            deduper.reset()
        }
        state.indicator = .working
        state.instruction = "Setting up \(state.lights[i].name)"
        state.detail = state.lights[i].position
    }

    private func advance(from i: Int, _ g: Int) {
        guard live(g) else { return }
        if let next = state.lights.indices.first(where: { $0 > i && state.lights[$0].status == .waiting }) {
            enterLight(next)
        } else {
            enterBalance()
        }
    }

    private func skip(_ i: Int, reason: String, spoken: String, _ g: Int) async {
        state.lights[i].status = .skipped(reason)
        state.lightIssues.append("\(state.lights[i].name): \(reason)")
        state.indicator = .problem
        state.instruction = spoken
        voice.cue(.problem)
        await say(spoken, g)
        advance(from: i, g)
    }

    /// Every other plan light off, this one off for the baseline, then on at its setting.
    /// Returns ids that failed, after reporting them by name.
    private func solo(_ i: Int, _ g: Int) async -> Set<String> {
        let target = state.lights[i]
        var offs: [LightSetting] = []
        for l in state.lights where lightsControl.isConnected(l.id) {
            var off = lightsControl.currentSetting(l.id) ?? l.setting
            off.lightId = l.id
            off.power = false
            if l.id == target.id && !config.captureBaseline { continue }
            offs.append(off)
        }
        for u in unusedOff where lightsControl.isConnected(u.lightId) && lightsControl.currentSetting(u.lightId)?.power != false {
            offs.append(lightsControl.currentSetting(u.lightId).map { var o = $0; o.power = false; return o } ?? u)
        }
        var failed = await applyAll(offs, g)
        guard live(g) else { return failed }
        // A new baseline every time this light is (re)started: after a pause or a Back the subject or the shot may
        // have moved, and an old light-off frame would then compare different pixels.
        baselines[target.id] = nil
        if config.captureBaseline, !failed.contains(target.id) {
            guard await sleep(config.settleDelay), live(g) else { return failed }
            do {
                baselines[target.id] = try await frames.guideFrameJPEG()
            } catch {
                // No baseline is allowed by the contract; the loop below reports a missing picture.
            }
        }
        guard live(g), !failed.contains(target.id) else { return failed }
        failed.formUnion(await applyAll([state.lights[i].setting], g))
        if live(g) { _ = await sleep(config.settleDelay) }
        return failed
    }

    /// Applies settings in parallel; failures are recorded by light name.
    private func applyAll(_ settings: [LightSetting], _ g: Int) async -> Set<String> {
        let control = lightsControl
        var failed: Set<String> = []
        var messages: [String: String] = [:]
        await withTaskGroup(of: (String, String?).self) { group in
            for s in settings {
                group.addTask { @MainActor in
                    do {
                        try await control.apply(s)
                        return (s.lightId, nil)
                    } catch {
                        return (s.lightId, error.localizedDescription)
                    }
                }
            }
            for await (id, err) in group {
                if let err {
                    failed.insert(id)
                    messages[id] = err
                }
            }
        }
        guard live(g) else { return failed }
        for id in failed.sorted() {
            let name = state.lights.first { $0.id == id }?.name ?? "A light"
            let issue = "\(name) didn't respond: \(messages[id] ?? "no answer")"
            if !state.lightIssues.contains(issue) { state.lightIssues.append(issue) }
        }
        return failed
    }

    private func runPosition(_ g: Int) async {
        guard let i = state.index, state.lights.indices.contains(i) else {
            enterBalance()
            return
        }
        let light = state.lights[i]
        if light.isSet {
            advance(from: i, g)
            return
        }
        if !lightsControl.isConnected(light.id) {
            await skip(i, reason: "not connected", spoken: "\(light.name) isn't connected. Skipping it.", g)
            return
        }
        state.indicator = .working
        let failed = await solo(i, g)
        guard live(g) else { return }
        if failed.contains(light.id) {
            await skip(i, reason: "didn't respond", spoken: "\(light.name) isn't responding. Skipping it.", g)
            return
        }
        checkFreeze(g)
        while live(g), state.phase == .position, state.index == i {
            guard let tick = await tick(step: .position, lightId: light.id, g) else { continue }
            let arrived = clock.now()
            let mine = tick.adjustments.filter { $0.lightId == light.id }
            await applyAdjustments(mine, g)
            guard live(g) else { return }
            record(tick)
            state.goodStreak = tick.status == .good ? state.goodStreak + 1 : 0
            if state.goodStreak >= config.lockAfterGood {
                await lock(i, g)
                return
            }
            checkFreeze(g)
            await sayServerLine(tick.say, g)
            guard live(g) else { return }
            _ = await sleep(arrived + config.minTickSpacing - clock.now())
        }
    }

    fileprivate func lock(_ i: Int, _ g: Int) async {
        guard live(g), state.lights.indices.contains(i) else { return }
        let name = state.lights[i].name
        state.lights[i].status = .set
        if let now = lightsControl.currentSetting(state.lights[i].id), now.power { state.lights[i].setting = now }
        state.indicator = .locked
        state.instruction = "\(name) is set"
        state.detail = nil
        voice.cue(.locked)
        checkFreeze(g)
        await say("\(name) is set", g)
        guard live(g), await sleep(config.lockPause), live(g) else { return }
        advance(from: i, g)
    }

    // MARK: Balance step

    private func enterBalance() {
        state.phase = .balance
        state.index = nil
        historyOwner = "balance"
        state.history = []
        state.goodStreak = 0
        state.balanceTicks = 0
        deduper.reset()
        balanceStart = nil
        pausedAt = nil
        balanceLightsOn = false
        balanceMissing = []
        state.indicator = .working
        state.instruction = "All lights on. Balancing."
        state.detail = nil
    }

    private func runBalance(_ g: Int) async {
        guard state.lights.contains(where: \.isSet) else {
            finish(.failed("No light was set, so there is nothing to balance."))
            return
        }
        if !balanceLightsOn {
            let set = state.lights.filter(\.isSet)
            let ready = set.filter { lightsControl.isConnected($0.id) }
            let failedOn = await applyAll(ready.map(\.setting), g)
            guard live(g) else { return }
            balanceMissing.formUnion(failedOn)
            for l in set where !ready.contains(where: { $0.id == l.id }) {
                balanceMissing.insert(l.id)
                state.lightIssues.append("\(l.name) is not connected, so it is still off.")
            }
            balanceLightsOn = true
            _ = await sleep(config.settleDelay)
            guard live(g) else { return }
        }
        if balanceStart == nil { balanceStart = clock.now() }
        while live(g), state.phase == .balance {
            if state.balanceTicks >= config.balanceMaxTicks || clock.now() - (balanceStart ?? clock.now()) >= config.balanceMaxDuration {
                var why = state.balanceTicks >= config.balanceMaxTicks
                    ? "Stopped after \(state.balanceTicks) checks without a match."
                    : "Stopped after \(Self.durationText(config.balanceMaxDuration)) without a match."
                if let off = missingNames { why += " \(off) never came on." }
                finish(.gaveUp(why))
                await say("That's as close as I can get. Check the values.", g)
                return
            }
            // A set light that is still off (offline when balance began, or it did not take the switch-on):
            // turn it on once it is connected; one that fails again stays in the set.
            let back = state.lights.filter { balanceMissing.contains($0.id) && lightsControl.isConnected($0.id) }
            if !back.isEmpty {
                balanceMissing.subtract(back.map(\.id))
                balanceMissing.formUnion(await applyAll(back.map(\.setting), g))
                guard live(g), await sleep(config.settleDelay), live(g) else { return }
            }
            guard let tick = await tick(step: .balance, lightId: nil, g) else { continue }
            let arrived = clock.now()
            state.balanceTicks += 1
            let known = Set(state.lights.filter(\.isSet).map(\.id))
            let adjustments = tick.adjustments.filter { known.contains($0.lightId) }
            await applyAdjustments(adjustments, g)
            guard live(g) else { return }
            record(tick)
            state.goodStreak = tick.status == .good && adjustments.isEmpty ? state.goodStreak + 1 : 0
            if state.goodStreak >= config.lockAfterGood {
                guard let off = missingNames else {
                    finish(.lit)
                    await say("You're lit.", g)
                    return
                }
                // The others look right, but a planned light is still off: not finished. Keep retrying it; the
                // operator can fix the light, go Back to it, or stop (the cap ends it with a reason naming it).
                let line = "\(off) \(balanceMissing.count == 1 ? "is" : "are") still off."
                state.instruction = line
                state.detail = "Balanced with the others. Check \(off): it didn't switch on."
                checkFreeze(g)
                await sayServerLine(line, g)
                guard live(g) else { return }
                _ = await sleep(arrived + config.minTickSpacing - clock.now())
                continue
            }
            checkFreeze(g)
            await sayServerLine(tick.say, g)
            guard live(g) else { return }
            _ = await sleep(arrived + config.minTickSpacing - clock.now())
        }
    }

    /// "Fill" or "Fill and Back" for set lights still off in balance, nil when none.
    private var missingNames: String? {
        let names = state.lights.filter { balanceMissing.contains($0.id) }.map(\.name)
        guard let last = names.last else { return nil }
        return names.count == 1 ? last : "\(names.dropLast().joined(separator: ", ")) and \(last)"
    }

    static func durationText(_ d: Duration) -> String {
        let s = Int(d.components.seconds)
        return s >= 120 ? "\(s / 60) minutes" : "\(s) seconds"
    }

    private func finish(_ outcome: GuideOutcome) {
        state.phase = .finished
        state.outcome = outcome
        state.index = nil
        state.indicator = .done
        switch outcome {
        case .lit:
            state.instruction = "You're lit."
            state.detail = nil
            voice.cue(.finished)
        case let .gaveUp(why):
            state.instruction = "Close, not exact"
            state.detail = why
            voice.cue(.problem)
        case let .failed(why):
            state.instruction = "Guide stopped"
            state.detail = why
            voice.cue(.problem)
        }
    }

    // MARK: One tick

    private func record(_ tick: GuideTick) {
        state.ticks += 1
        state.lastSay = tick.say
        state.history.append(GuideHistoryItem(status: tick.status, say: tick.say))
        if state.history.count > GuideRequest.maxHistory { state.history.removeFirst(state.history.count - GuideRequest.maxHistory) }
        state.instruction = tick.say.isEmpty ? state.instruction : tick.say
        state.detail = tick.detail
        state.measure = sentMeasure
        switch tick.status {
        case .move: state.indicator = .move
        case .good: state.indicator = .good
        case .cantTell: state.indicator = .cantTell
        }
    }

    /// Frame → request → answer, with error handling. nil = try again (after backoff) or cancelled.
    private func tick(step: GuideStep, lightId: String?, _ g: Int) async -> GuideTick? {
        let frame: Data
        do {
            frame = try await frames.guideFrameJPEG()
        } catch {
            guard live(g) else { return nil }
            await problem("No picture: \(error.localizedDescription)", spoken: "I can't see the picture.", g)
            return nil
        }
        guard live(g) else { return nil }
        let baseline = lightId.flatMap { baselines[$0] }
        var outcome: MeasureOutcome?
        if let measure {
            // Bounded and cancellable by the measurer itself; a slow frame is skipped, not waited for.
            outcome = await measure(frame, baseline, subject)
            guard live(g) else { return nil }
            if let m = outcome?.measure, m.face, let box = m.faceBox { subject = box }
        }
        let feedback = state.pendingFeedback
        let request = GuideRequest(step: step, lightId: lightId, frame: frame, baseline: baseline,
                                   measured: outcome?.measure,
                                   lightStates: allPlanLightIds.compactMap { lightsControl.currentSetting($0) },
                                   history: state.history.isEmpty ? nil : state.history,
                                   feedback: feedback)
        if state.indicator != .problem { state.indicator = .working }
        do {
            let tick = try await call(request)
            guard live(g) else { return nil }
            sentMeasure = outcome
            if state.pendingFeedback == feedback { state.pendingFeedback = nil }
            errorStreak = 0
            busyStreak = 0
            announcedProblem = false
            state.problem = nil
            return tick
        } catch {
            guard live(g) else { return nil }
            await handle(error, lightId: lightId, g)
            return nil
        }
    }

    private func handle(_ error: Error, lightId: String?, _ g: Int) async {
        if error is CancellationError || (error as? GafferAPIError) == .cancelled {
            // A cancelled request outside stop/pause: retry shortly.
            _ = await sleep(config.busyRetry)
            return
        }
        if case let .server(_, code, _)? = error as? GafferAPIError {
            switch code {
            case "busy":
                busyStreak += 1
                if busyStreak < 5 {
                    _ = await sleep(config.busyRetry)
                    return
                }
            case "no_plan":
                finish(.failed((error as? GafferAPIError)?.userMessage ?? "The server has no plan for this shoot."))
                await say("The server has no plan. Make the plan again.", g)
                return
            case "unknown_light":
                if let lightId, let i = state.lights.firstIndex(where: { $0.id == lightId }) {
                    await skip(i, reason: "not in the server's plan",
                               spoken: "The plan doesn't have \(state.lights[i].name). Skipping it.", g)
                    return
                }
            default:
                break
            }
        }
        let message = (error as? GafferAPIError)?.userMessage ?? error.localizedDescription
        await problem(message, spoken: "I lost the server.", g)
    }

    private func problem(_ message: String, spoken: String, _ g: Int) async {
        errorStreak += 1
        state.problem = message
        state.indicator = .problem
        if !announcedProblem {
            announcedProblem = true
            voice.cue(.problem)
            await say(spoken, g)
        }
        let d = config.backoff.isEmpty ? Duration.seconds(2) : config.backoff[min(errorStreak - 1, config.backoff.count - 1)]
        _ = await sleep(d)
    }

    private func applyAdjustments(_ all: [LightSetting], _ g: Int) async {
        // A light that dropped out is reconnecting on its own; writing to it would only stall this check.
        let adjustments = all.filter { lightsControl.isConnected($0.lightId) }
        for a in all where !lightsControl.isConnected(a.lightId) && skippedOffline.insert(a.lightId).inserted {
            let name = state.lights.first { $0.id == a.lightId }?.name ?? "A light"
            state.lightIssues.append("\(name) is not connected, so its values were not changed.")
        }
        guard !adjustments.isEmpty else { return }
        var before: [String: LightSetting] = [:]
        for a in adjustments { before[a.lightId] = lightsControl.currentSetting(a.lightId) }
        let failed = await applyAll(adjustments, g)
        guard live(g) else { return }
        for a in adjustments where !failed.contains(a.lightId) {
            guard let li = state.lights.firstIndex(where: { $0.id == a.lightId }) else { continue }
            let from = before[a.lightId]
            state.lights[li].setting = a
            if from != a {
                state.changes.append(GuideChange(lightId: a.lightId, lightName: state.lights[li].name, from: from, to: a))
            }
        }
    }
}
