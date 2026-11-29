import Foundation
import GafferKit

/// The server, or the bundled demo.
protocol GafferBackend: Sendable {
    var isDemo: Bool { get }
    func health() async throws -> Health
    func createSession(_ body: CreateSessionRequest) async throws -> Session
    func upload(sessionId: String, kind: MediaKind, contentType: UploadContentType, body: UploadBody,
                progress: (@Sendable (Double) -> Void)?) async throws -> Media
    func plan(sessionId: String, _ body: PlanRequest) async throws -> Plan
    func savePlanSettings(sessionId: String, _ body: PlanSettingsRequest) async throws -> Plan
    func refine(sessionId: String, _ body: RefineRequest) async throws -> Refinement
    func guide(sessionId: String, _ body: GuideRequest) async throws -> GuideTick
}

struct LiveBackend: GafferBackend {
    let api: GafferAPI
    var isDemo: Bool { false }

    func health() async throws -> Health { try await api.health() }
    func createSession(_ body: CreateSessionRequest) async throws -> Session { try await api.createSession(body) }
    func upload(sessionId: String, kind: MediaKind, contentType: UploadContentType, body: UploadBody,
                progress: (@Sendable (Double) -> Void)?) async throws -> Media {
        try await api.uploadMedia(sessionId: sessionId, kind: kind, source: .phone, contentType: contentType, body: body, progress: progress)
    }
    func plan(sessionId: String, _ body: PlanRequest) async throws -> Plan { try await api.plan(sessionId: sessionId, body) }
    func savePlanSettings(sessionId: String, _ body: PlanSettingsRequest) async throws -> Plan {
        try await api.savePlanSettings(sessionId: sessionId, body)
    }
    func refine(sessionId: String, _ body: RefineRequest) async throws -> Refinement { try await api.refine(sessionId: sessionId, body) }
    func guide(sessionId: String, _ body: GuideRequest) async throws -> GuideTick { try await api.guide(sessionId: sessionId, body) }
}

/// Bundled sample answers with realistic delays; no network.
actor DemoBackend: GafferBackend {
    nonisolated var isDemo: Bool { true }
    private var rounds = 0
    private var lastPlan: Plan?
    private var mediaCount = 0

    func health() async throws -> Health {
        try await Task.sleep(for: .milliseconds(300))
        return Health(ok: true, version: "demo")
    }

    func createSession(_ body: CreateSessionRequest) async throws -> Session {
        try await Task.sleep(for: .milliseconds(200))
        return Session(id: "demo-session", createdAt: ISO8601DateFormatter().string(from: Date()), name: body.name, look: body.look,
                       lights: body.lights, media: [], refinements: [])
    }

    func upload(sessionId: String, kind: MediaKind, contentType: UploadContentType, body: UploadBody,
                progress: (@Sendable (Double) -> Void)?) async throws -> Media {
        for step in 1...5 {
            try await Task.sleep(for: .milliseconds(120))
            progress?(Double(step) / 5)
        }
        mediaCount += 1
        return Media(id: "demo-media-\(mediaCount)", kind: kind, createdAt: ISO8601DateFormatter().string(from: Date()),
                     frames: kind == .video ? 8 : 1)
    }

    func plan(sessionId: String, _ body: PlanRequest) async throws -> Plan {
        try await Task.sleep(for: .seconds(1.5))
        let p = DemoData.plan(lights: body.lights, look: body.look)
        lastPlan = p
        rounds = 0
        return p
    }

    func savePlanSettings(sessionId: String, _ body: PlanSettingsRequest) async throws -> Plan {
        try await Task.sleep(for: .milliseconds(200))
        guard var plan = lastPlan, plan.id == body.planId else {
            throw GafferAPIError.server(status: 409, code: "plan_changed", message: "Make a plan first.")
        }
        for s in body.settings {
            if let i = plan.placements.firstIndex(where: { $0.lightId == s.lightId }) { plan.placements[i].setting = s }
        }
        lastPlan = plan
        return plan
    }

    func refine(sessionId: String, _ body: RefineRequest) async throws -> Refinement {
        try await Task.sleep(for: .seconds(1.2))
        guard let plan = lastPlan else {
            throw GafferAPIError.server(status: 409, code: "no_plan", message: "Make a plan first.")
        }
        rounds += 1
        return DemoData.refinement(round: rounds, plan: plan)
    }

    /// Scripted live guide: a couple of "move" ticks then "good" per light, then a balance pass with
    /// value changes. Stateless: the tick number is the length of `history` (the app resets it per step).
    func guide(sessionId: String, _ body: GuideRequest) async throws -> GuideTick {
        try await Task.sleep(for: .milliseconds(1100))
        guard let plan = lastPlan else {
            throw GafferAPIError.server(status: 409, code: "no_plan", message: "Make a plan first.")
        }
        return DemoData.guideTick(body, plan: plan)
    }
}
