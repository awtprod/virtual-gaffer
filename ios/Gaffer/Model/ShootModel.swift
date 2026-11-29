import Foundation
import GafferKit
import Observation
import UIKit

/// App settings, persisted in UserDefaults.
@MainActor
@Observable
final class AppSettings {
    var serverURL: String { didSet { UserDefaults.standard.set(serverURL, forKey: "gaffer.serverURL") } }
    var demoMode: Bool { didSet { UserDefaults.standard.set(demoMode, forKey: "gaffer.demoMode") } }
    var cameraHost: String { didSet { UserDefaults.standard.set(cameraHost, forKey: "gaffer.cameraHost") } }
    /// The in-app RTMP receiver for the camera's stream.
    var rtmpPort: UInt16 { didSet { UserDefaults.standard.set(Int(rtmpPort), forKey: "gaffer.rtmpPort") } }
    var streamKey: String { didSet { UserDefaults.standard.set(streamKey, forKey: "gaffer.streamKey") } }

    static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

    init() {
        let d = UserDefaults.standard
        serverURL = d.string(forKey: "gaffer.serverURL") ?? GafferAPI.defaultBaseURL
        // Demo mode is on by default in the Simulator (no Bluetooth, no tailnet).
        demoMode = d.object(forKey: "gaffer.demoMode") as? Bool ?? Self.isSimulator
        cameraHost = d.string(forKey: "gaffer.cameraHost") ?? ""
        let port = d.integer(forKey: "gaffer.rtmpPort")
        rtmpPort = (1...65535).contains(port) ? UInt16(port) : 1935
        streamKey = d.string(forKey: "gaffer.streamKey") ?? "gaffer"
    }

    func backend() throws -> GafferBackend {
        if demoMode { return DemoBackend() }
        return LiveBackend(api: try GafferAPI(baseURLString: serverURL))
    }
}

struct ScoutItem: Identifiable {
    enum Upload: Equatable {
        case waiting
        case uploading(Double)
        case uploaded(Media)
        case failed(String)
    }

    let id = UUID()
    var thumbnail: UIImage
    var kind: MediaKind
    var contentType: UploadContentType
    var body: UploadBody
    var upload: Upload = .waiting
}

enum Phase: Equatable {
    case idle
    case working(String)
    case failed(String)
}

struct RefineRound: Identifiable {
    let id = UUID()
    var frame: UIImage
    var feedback: String
    var refinement: Refinement
    var applyResults: [String: SendState] = [:]
}

/// One shoot: scout media → look → plan → refine loop.
@MainActor
@Observable
final class ShootModel {
    let settings: AppSettings
    let lights: LightStore

    var step: ShootStep = .scout
    private(set) var sessionId: String?
    var scout: [ScoutItem] = []
    var look = ""
    var notes = ""
    private(set) var plan: Plan?
    private(set) var planPhase: Phase = .idle
    private(set) var sendResults: [String: SendState] = [:]
    private(set) var rounds: [RefineRound] = []
    private(set) var refinePhase: Phase = .idle

    @ObservationIgnored private var backendCache: (key: String, backend: GafferBackend)?
    /// The one create-session call in flight, shared by every upload that needs a session.
    @ObservationIgnored private let sessionCreation = SingleFlight<String>()
    @ObservationIgnored private var uploadTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var planTask: Task<Void, Never>?
    @ObservationIgnored var refineTask: Task<Void, Never>?

    init(settings: AppSettings, lights: LightStore) {
        self.settings = settings
        self.lights = lights
    }

    private func backend() throws -> GafferBackend {
        let key = "\(settings.demoMode)|\(settings.serverURL)"
        if let c = backendCache, c.key == key { return c.backend }
        let b = try settings.backend()
        if backendCache != nil {
            // Server or mode changed: the old session belongs to the old server.
            sessionId = nil
            sessionCreation.reset()
            for i in scout.indices { scout[i].upload = .waiting }
        }
        backendCache = (key, b)
        return b
    }

    /// Start over (keeps lights).
    func newShoot() {
        uploadTasks.values.forEach { $0.cancel() }
        uploadTasks.removeAll()
        planTask?.cancel()
        refineTask?.cancel()
        sessionId = nil
        sessionCreation.reset()
        scout.removeAll()
        look = ""
        notes = ""
        plan = nil
        planPhase = .idle
        sendResults = [:]
        rounds = []
        refinePhase = .idle
        adoptedAt = nil
        step = .scout
    }

    /// The shoot's session, created once: parallel first uploads all wait for the same create call,
    /// so one shoot never splits across server sessions.
    private func ensureSession(_ b: GafferBackend) async throws -> String {
        if let sessionId { return sessionId }
        let body = CreateSessionRequest(name: "Shoot \(Date().formatted(date: .abbreviated, time: .shortened))",
                                        lights: lights.activeLights.map(\.contractLight))
        let (id, isCurrent) = try await sessionCreation.run { try await b.createSession(body).id }
        // Only the current creation sets the id (not one from before a new shoot or a server switch).
        if isCurrent { sessionId = id }
        return id
    }

    // MARK: Scout

    func addScout(_ item: ScoutItem) {
        scout.append(item)
        startUpload(item.id)
    }

    func removeScout(_ id: UUID) {
        uploadTasks.removeValue(forKey: id)?.cancel()
        scout.removeAll { $0.id == id }
    }

    func retryUpload(_ id: UUID) { startUpload(id) }

    private func setUpload(_ id: UUID, _ u: ScoutItem.Upload) {
        guard let i = scout.firstIndex(where: { $0.id == id }) else { return }
        scout[i].upload = u
    }

    private func startUpload(_ id: UUID) {
        guard let item = scout.first(where: { $0.id == id }) else { return }
        uploadTasks[id]?.cancel()
        setUpload(id, .uploading(0))
        uploadTasks[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let b = try self.backend()
                let sid = try await self.ensureSession(b)
                let media = try await b.upload(sessionId: sid, kind: item.kind, contentType: item.contentType, body: item.body) { [weak self] p in
                    Task { @MainActor in
                        if case .uploading = self?.scout.first(where: { $0.id == id })?.upload { self?.setUpload(id, .uploading(p)) }
                    }
                }
                self.setUpload(id, .uploaded(media))
            } catch GafferAPIError.cancelled {
                self.setUpload(id, .failed("Upload cancelled. Tap to retry."))
            } catch is CancellationError {
                self.setUpload(id, .failed("Upload cancelled. Tap to retry."))
            } catch {
                self.setUpload(id, .failed(error.localizedDescription))
            }
            self.uploadTasks[id] = nil
        }
    }

    var uploadedScoutCount: Int {
        scout.filter { if case .uploaded = $0.upload { return true } else { return false } }.count
    }

    var uploadsInFlight: Bool {
        scout.contains { if case .uploading = $0.upload { return true } else { return false } }
    }

    // MARK: Plan

    /// Plan with `look` (nil/empty = let the server suggest one).
    func makePlan(look: String?) {
        planTask?.cancel()
        let lookText = look?.trimmingCharacters(in: .whitespacesAndNewlines)
        planPhase = .working(lookText?.isEmpty == false ? "Planning the lights…" : "Looking at the location…")
        planTask = Task { [weak self] in
            guard let self else { return }
            do {
                let b = try self.backend()
                // Re-upload anything that never made it (e.g. after switching servers).
                for item in self.scout where !self.isUploaded(item) {
                    self.startUpload(item.id)
                }
                while self.uploadsInFlight {
                    try await Task.sleep(for: .milliseconds(200))
                }
                guard self.uploadedScoutCount > 0 else {
                    self.planPhase = .failed("Add at least one scout photo or video that uploaded, then plan again.")
                    return
                }
                let sid = try await self.ensureSession(b)
                // Only what is still on the scout list: a removed item stays out of the plan.
                let mediaIds = self.scout.compactMap { item -> String? in
                    if case let .uploaded(m) = item.upload { return m.id }
                    return nil
                }
                let p = try await b.plan(sessionId: sid, PlanRequest(look: lookText?.isEmpty == false ? lookText : nil,
                                                                    lights: self.lights.activeLights.map(\.contractLight),
                                                                    notes: self.notes.isEmpty ? nil : self.notes,
                                                                    mediaIds: mediaIds))
                self.plan = p
                self.sendResults = [:]
                self.rounds = []
                self.planPhase = .idle
                self.step = .plan
            } catch GafferAPIError.cancelled {
                self.planPhase = .idle
            } catch is CancellationError {
                self.planPhase = .idle
            } catch {
                self.planPhase = .failed(error.localizedDescription)
            }
        }
    }

    func cancelPlan() {
        planTask?.cancel()
        planPhase = .idle
    }

    private func isUploaded(_ item: ScoutItem) -> Bool {
        if case .uploaded = item.upload { return true }
        return false
    }

    func pickAlternative(_ alt: LookAlternative) {
        look = alt.lookText
        makePlan(look: alt.lookText)
    }

    // MARK: Send to lights

    var isSending: Bool { sendResults.values.contains(.sending) }

    func sendPlanToLights() async {
        guard let plan else { return }
        await send(plan.placements.map(\.setting)) { self.sendResults = $0 }
    }

    private func send(_ settings: [LightSetting], update: @escaping ([String: SendState]) -> Void) async {
        var results: [String: SendState] = [:]
        for s in settings { results[s.lightId] = .sending }
        update(results)
        await withTaskGroup(of: (String, SendState).self) { group in
            for s in settings {
                group.addTask { @MainActor [lights] in
                    do {
                        try await lights.apply(s, to: s.lightId)
                        return (s.lightId, .sent)
                    } catch {
                        return (s.lightId, .failed(error.localizedDescription))
                    }
                }
            }
            for await (id, r) in group {
                results[id] = r
                update(results)
            }
        }
    }

    // MARK: Refine

    func refine(frame: Data, preview: UIImage, feedback: String, camera: CameraSettings?) {
        refineTask?.cancel()
        refinePhase = .working("Uploading the frame…")
        refineTask = Task { [weak self] in
            guard let self else { return }
            do {
                let b = try self.backend()
                let sid = try await self.ensureSession(b)
                let media = try await b.upload(sessionId: sid, kind: .frame, contentType: .jpeg, body: .data(frame), progress: nil)
                self.refinePhase = .working("Comparing the frame with the look…")
                let fb = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
                let r = try await b.refine(sessionId: sid, RefineRequest(frameMediaId: media.id, lightStates: self.lights.lightStates(),
                                                                       camera: camera, feedback: fb.isEmpty ? nil : fb))
                self.rounds.insert(RefineRound(frame: preview, feedback: fb, refinement: r), at: 0)
                self.refinePhase = .idle
            } catch GafferAPIError.cancelled {
                self.refinePhase = .idle
            } catch is CancellationError {
                self.refinePhase = .idle
            } catch {
                self.refinePhase = .failed(error.localizedDescription)
            }
        }
    }

    func cancelRefine() {
        refineTask?.cancel()
        refinePhase = .idle
    }

    func applyRound(_ id: UUID) async {
        guard let i = rounds.firstIndex(where: { $0.id == id }) else { return }
        let settings = rounds[i].refinement.adjustments
        await send(settings) { [weak self] r in
            guard let self, let j = self.rounds.firstIndex(where: { $0.id == id }) else { return }
            self.rounds[j].applyResults = r
        }
    }

    var isDone: Bool { rounds.first?.refinement.done == true }

    // MARK: Live guide

    /// The server call for the live guide, bound to this shoot's session.
    func guideCall() throws -> GuideCall {
        let b = try backend()
        guard plan != nil else { throw GafferAPIError.server(status: 409, code: "no_plan", message: "No plan yet.") }
        guard let sid = sessionId else {
            throw LiveGuideError.noSession
        }
        return { request in try await b.guide(sessionId: sid, request) }
    }

    /// Where the live guide left the lights, kept as this plan's settings on the server too, so the
    /// next guide or refine works toward them.
    private(set) var adoptedAt: Date?
    /// The last settings save asked for; each new save waits for it.
    @ObservationIgnored private var adoptQueue: Task<Void, Error>?

    func adoptSettings(_ settings: [LightSetting]) async throws {
        guard let p = plan else { throw GafferAPIError.server(status: 409, code: "no_plan", message: "No plan yet.") }
        guard let sid = sessionId else { throw LiveGuideError.noSession }
        let b = try backend()
        let planned = Set(p.placements.map(\.lightId))
        let body = PlanSettingsRequest(planId: p.id, settings: settings.filter { planned.contains($0.lightId) })
        // One save at a time, in the order they were asked for: a slow save from an earlier guide run
        // must not land after a later one, on the server or here.
        let previous = adoptQueue
        let save = Task { @MainActor [weak self] in
            _ = await previous?.result
            let saved = try await b.savePlanSettings(sessionId: sid, body)
            // A new plan made while this was saving replaces both copies; keep that one.
            guard let self, self.plan?.id == saved.id else { return }
            self.plan = saved
            self.adoptedAt = Date()
        }
        adoptQueue = save
        try await save.value
    }
}

enum ShootStep: Int, CaseIterable, Identifiable {
    case scout, look, plan, live
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .scout: return "Scout"
        case .look: return "Look"
        case .plan: return "Plan"
        case .live: return "Live"
        }
    }
}
