import Foundation

// Codable mirror of docs/api.md (contract v1). Field names match the contract exactly.
// Decoding is tolerant: unknown fields are ignored, optional fields may be omitted,
// and integer fields also accept JSON numbers with a fraction (rounded).

public enum LightKind: String, Codable, Sendable, CaseIterable {
    case panel, cob, tube, other

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = LightKind(rawValue: raw) ?? .other
    }
}

public struct Light: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var model: String
    public var kind: LightKind
    public var rgb: Bool
    public var gm: Bool
    public var cctMinK: Int
    public var cctMaxK: Int

    public init(id: String, name: String, model: String, kind: LightKind, rgb: Bool, gm: Bool, cctMinK: Int, cctMaxK: Int) {
        self.id = id
        self.name = name
        self.model = model
        self.kind = kind
        self.rgb = rgb
        self.gm = gm
        self.cctMinK = cctMinK
        self.cctMaxK = cctMaxK
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        model = try c.decode(String.self, forKey: .model)
        kind = try c.decode(LightKind.self, forKey: .kind)
        rgb = try c.decode(Bool.self, forKey: .rgb)
        gm = try c.decode(Bool.self, forKey: .gm)
        cctMinK = try c.decodeFlexibleInt(forKey: .cctMinK)
        cctMaxK = try c.decodeFlexibleInt(forKey: .cctMaxK)
    }
}

public enum LightMode: String, Codable, Sendable, CaseIterable {
    case cct, hsi
}

public struct LightSetting: Codable, Sendable, Equatable {
    public var lightId: String
    public var power: Bool
    public var mode: LightMode
    public var brightness: Int
    public var cctK: Int?
    public var gm: Int?
    public var hue: Int?
    public var saturation: Int?

    public init(lightId: String, power: Bool, mode: LightMode, brightness: Int,
                cctK: Int? = nil, gm: Int? = nil, hue: Int? = nil, saturation: Int? = nil) {
        self.lightId = lightId
        self.power = power
        self.mode = mode
        self.brightness = brightness
        self.cctK = cctK
        self.gm = gm
        self.hue = hue
        self.saturation = saturation
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lightId = try c.decode(String.self, forKey: .lightId)
        power = try c.decode(Bool.self, forKey: .power)
        mode = try c.decode(LightMode.self, forKey: .mode)
        brightness = try c.decodeFlexibleInt(forKey: .brightness)
        cctK = try c.decodeFlexibleIntIfPresent(forKey: .cctK)
        gm = try c.decodeFlexibleIntIfPresent(forKey: .gm)
        hue = try c.decodeFlexibleIntIfPresent(forKey: .hue)
        saturation = try c.decodeFlexibleIntIfPresent(forKey: .saturation)
    }
}

public enum PlacementRole: String, Codable, Sendable, CaseIterable {
    case key, fill, back, hair, background, practical, accent, unused
    /// A role this build does not know (the server added one). Shown as "light".
    case other

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = PlacementRole(rawValue: raw) ?? .other
    }
}

public struct MapPoint: Codable, Sendable, Equatable {
    /// -1...1, subject at 0,0; camera at (0,-1); +x = camera-right.
    public var x: Double
    public var y: Double
    /// Direction the light points, 0 = toward +y, clockwise, degrees.
    public var aimDeg: Double

    public init(x: Double, y: Double, aimDeg: Double) {
        self.x = x
        self.y = y
        self.aimDeg = aimDeg
    }
}

public struct Placement: Codable, Sendable, Equatable {
    public var lightId: String
    public var role: PlacementRole
    public var position: String
    public var modifier: String?
    /// What the frame shows when this light alone is placed right (live guide).
    public var lookFor: String?
    public var map: MapPoint?
    public var setting: LightSetting

    public init(lightId: String, role: PlacementRole, position: String, modifier: String? = nil, lookFor: String? = nil,
                map: MapPoint? = nil, setting: LightSetting) {
        self.lightId = lightId
        self.role = role
        self.position = position
        self.modifier = modifier
        self.lookFor = lookFor
        self.map = map
        self.setting = setting
    }
}

public struct CameraSettings: Codable, Sendable, Equatable {
    public var iso: Int?
    public var shutterAngle: Double?
    public var whiteBalanceK: Int?
    public var tint: Int?
    public var aperture: String?
    public var nd: String?

    public init(iso: Int? = nil, shutterAngle: Double? = nil, whiteBalanceK: Int? = nil, tint: Int? = nil, aperture: String? = nil, nd: String? = nil) {
        self.iso = iso
        self.shutterAngle = shutterAngle
        self.whiteBalanceK = whiteBalanceK
        self.tint = tint
        self.aperture = aperture
        self.nd = nd
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        iso = try c.decodeFlexibleIntIfPresent(forKey: .iso)
        shutterAngle = try c.decodeIfPresent(Double.self, forKey: .shutterAngle)
        whiteBalanceK = try c.decodeFlexibleIntIfPresent(forKey: .whiteBalanceK)
        tint = try c.decodeFlexibleIntIfPresent(forKey: .tint)
        aperture = try c.decodeIfPresent(String.self, forKey: .aperture)
        nd = try c.decodeIfPresent(String.self, forKey: .nd)
    }

    public var isEmpty: Bool {
        iso == nil && shutterAngle == nil && whiteBalanceK == nil && tint == nil && aperture == nil && nd == nil
    }
}

public struct LookAlternative: Codable, Sendable, Equatable, Hashable {
    public var title: String
    public var description: String

    public init(title: String, description: String) {
        self.title = title
        self.description = description
    }

    /// What the app sends as `look` when the user picks this alternative (contract: `title + description`).
    public var lookText: String { "\(title): \(description)" }
}

public struct Plan: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var createdAt: String
    public var lookTitle: String
    public var summary: String
    public var placements: [Placement]
    public var steps: [String]
    public var camera: CameraSettings?
    public var cameraNote: String?
    public var alternatives: [LookAlternative]
    public var warnings: [String]

    public init(id: String, createdAt: String, lookTitle: String, summary: String, placements: [Placement], steps: [String],
                camera: CameraSettings? = nil, cameraNote: String? = nil, alternatives: [LookAlternative], warnings: [String]) {
        self.id = id
        self.createdAt = createdAt
        self.lookTitle = lookTitle
        self.summary = summary
        self.placements = placements
        self.steps = steps
        self.camera = camera
        self.cameraNote = cameraNote
        self.alternatives = alternatives
        self.warnings = warnings
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        lookTitle = try c.decode(String.self, forKey: .lookTitle)
        summary = try c.decode(String.self, forKey: .summary)
        placements = try c.decodeIfPresent([Placement].self, forKey: .placements) ?? []
        steps = try c.decodeIfPresent([String].self, forKey: .steps) ?? []
        camera = try c.decodeIfPresent(CameraSettings.self, forKey: .camera)
        cameraNote = try c.decodeIfPresent(String.self, forKey: .cameraNote)
        alternatives = try c.decodeIfPresent([LookAlternative].self, forKey: .alternatives) ?? []
        warnings = try c.decodeIfPresent([String].self, forKey: .warnings) ?? []
    }
}

public struct Refinement: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var createdAt: String
    public var assessment: String
    public var adjustments: [LightSetting]
    public var physical: [String]
    public var camera: CameraSettings?
    public var done: Bool

    public init(id: String, createdAt: String, assessment: String, adjustments: [LightSetting], physical: [String], camera: CameraSettings? = nil, done: Bool) {
        self.id = id
        self.createdAt = createdAt
        self.assessment = assessment
        self.adjustments = adjustments
        self.physical = physical
        self.camera = camera
        self.done = done
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        assessment = try c.decode(String.self, forKey: .assessment)
        adjustments = try c.decodeIfPresent([LightSetting].self, forKey: .adjustments) ?? []
        physical = try c.decodeIfPresent([String].self, forKey: .physical) ?? []
        camera = try c.decodeIfPresent(CameraSettings.self, forKey: .camera)
        done = try c.decode(Bool.self, forKey: .done)
    }
}

public enum MediaKind: String, Codable, Sendable, CaseIterable {
    case photo, video, frame
}

public enum MediaSource: String, Codable, Sendable {
    case phone, camera
}

public struct Media: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: MediaKind
    public var createdAt: String
    public var frames: Int

    public init(id: String, kind: MediaKind, createdAt: String, frames: Int) {
        self.id = id
        self.kind = kind
        self.createdAt = createdAt
        self.frames = frames
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(MediaKind.self, forKey: .kind)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        frames = try c.decodeFlexibleIntIfPresent(forKey: .frames) ?? 1
    }
}

public struct Session: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var createdAt: String
    public var name: String?
    public var look: String?
    public var lights: [Light]
    public var media: [Media]
    public var plan: Plan?
    public var refinements: [Refinement]

    public init(id: String, createdAt: String, name: String? = nil, look: String? = nil, lights: [Light], media: [Media], plan: Plan? = nil, refinements: [Refinement]) {
        self.id = id
        self.createdAt = createdAt
        self.name = name
        self.look = look
        self.lights = lights
        self.media = media
        self.plan = plan
        self.refinements = refinements
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        look = try c.decodeIfPresent(String.self, forKey: .look)
        lights = try c.decodeIfPresent([Light].self, forKey: .lights) ?? []
        media = try c.decodeIfPresent([Media].self, forKey: .media) ?? []
        plan = try c.decodeIfPresent(Plan.self, forKey: .plan)
        refinements = try c.decodeIfPresent([Refinement].self, forKey: .refinements) ?? []
    }
}

public struct SessionSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var createdAt: String
    public var name: String?
    public var look: String?
}

public struct SessionList: Codable, Sendable, Equatable {
    public var sessions: [SessionSummary]
}

public struct Health: Decodable, Sendable, Equatable {
    public var ok: Bool
    /// The contract does not type `version`; strings and numbers are both accepted.
    public var version: String?

    public init(ok: Bool, version: String?) {
        self.ok = ok
        self.version = version
    }

    enum CodingKeys: String, CodingKey { case ok, version }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decode(Bool.self, forKey: .ok)
        if let s = try? c.decodeIfPresent(String.self, forKey: .version) {
            version = s
        } else if let d = try? c.decodeIfPresent(Double.self, forKey: .version) {
            version = String(d)
        } else {
            version = nil
        }
    }
}

// MARK: Request bodies

public struct CreateSessionRequest: Encodable, Sendable, Equatable {
    public var name: String?
    public var look: String?
    public var lights: [Light]

    public init(name: String? = nil, look: String? = nil, lights: [Light]) {
        self.name = name
        self.look = look
        self.lights = lights
    }
}

public struct PlanRequest: Encodable, Sendable, Equatable {
    public var look: String?
    public var lights: [Light]
    public var notes: String?

    public init(look: String? = nil, lights: [Light], notes: String? = nil) {
        self.look = look
        self.lights = lights
        self.notes = notes
    }
}

public struct RefineRequest: Encodable, Sendable, Equatable {
    public var frameMediaId: String
    public var lightStates: [LightSetting]
    public var camera: CameraSettings?
    public var feedback: String?
    /// ISO 8601: when the frame was taken; nil when unknown (a photo from the library).
    public var frameCapturedAt: String?
    /// ISO 8601: when `camera` was read. The settings are read from the camera separately from the frame.
    public var cameraReadAt: String?

    public init(frameMediaId: String, lightStates: [LightSetting], camera: CameraSettings? = nil, feedback: String? = nil,
                frameCapturedAt: Date? = nil, cameraReadAt: Date? = nil) {
        self.frameMediaId = frameMediaId
        self.lightStates = lightStates
        self.camera = camera
        self.feedback = feedback
        self.frameCapturedAt = frameCapturedAt.map(Self.iso)
        self.cameraReadAt = camera == nil ? nil : cameraReadAt.map(Self.iso)
    }

    static func iso(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }
}

// MARK: Live guide

public enum GuideStep: String, Codable, Sendable {
    case position, balance
}

public enum GuideStatus: String, Codable, Sendable {
    case move, good
    case cantTell = "cant_tell"

    /// An unknown status is treated as "can't tell" (the app keeps going and does not lock).
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = GuideStatus(rawValue: raw) ?? .cantTell
    }
}

public struct GuideTick: Codable, Sendable, Equatable {
    public var status: GuideStatus
    /// Spoken aloud: one short instruction.
    public var say: String
    /// One sentence for the screen.
    public var detail: String?
    /// Complete settings the app applies at once.
    public var adjustments: [LightSetting]

    public init(status: GuideStatus, say: String, detail: String? = nil, adjustments: [LightSetting] = []) {
        self.status = status
        self.say = say
        self.detail = detail
        self.adjustments = adjustments
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decode(GuideStatus.self, forKey: .status)
        say = try c.decode(String.self, forKey: .say)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        adjustments = try c.decodeIfPresent([LightSetting].self, forKey: .adjustments) ?? []
    }
}

public struct GuideHistoryItem: Codable, Sendable, Equatable {
    public var status: GuideStatus
    public var say: String

    public init(status: GuideStatus, say: String) {
        self.status = status
        self.say = say
    }
}

/// `FrameMeasure.faceBox`: 0..1 of the frame, origin TOP-LEFT.
public struct FaceBox: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double

    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }
}

/// Numbers the phone measured on the guide frame (contract `FrameMeasure`); the server treats them as fact.
/// Image-left IS camera-left. All luminances are mean LINEAR luminance, 0..1.
public struct FrameMeasure: Codable, Sendable, Equatable {
    public var face: Bool
    public var left: Double?
    public var right: Double?
    public var top: Double?
    public var bottom: Double?
    /// (frame − baseline) floored at 0: the soloed light's own contribution. Only with a baseline.
    public var lightLeft: Double?
    public var lightRight: Double?
    public var lightTop: Double?
    public var lightBottom: Double?
    /// Share of face pixels at or above 98 % signal.
    public var clipped: Double?
    public var faceBox: FaceBox?

    public init(face: Bool, left: Double? = nil, right: Double? = nil, top: Double? = nil, bottom: Double? = nil,
                lightLeft: Double? = nil, lightRight: Double? = nil, lightTop: Double? = nil, lightBottom: Double? = nil,
                clipped: Double? = nil, faceBox: FaceBox? = nil) {
        self.face = face
        self.left = left
        self.right = right
        self.top = top
        self.bottom = bottom
        self.lightLeft = lightLeft
        self.lightRight = lightRight
        self.lightTop = lightTop
        self.lightBottom = lightBottom
        self.clipped = clipped
        self.faceBox = faceBox
    }

    public static let noFace = FrameMeasure(face: false)
}

public struct GuideRequest: Encodable, Sendable, Equatable {
    public var step: GuideStep
    public var lightId: String?
    public var frameJpegBase64: String
    public var baselineJpegBase64: String?
    /// What the phone measured on this frame (contract "Measured side").
    public var measured: FrameMeasure?
    public var lightStates: [LightSetting]
    public var history: [GuideHistoryItem]?
    public var feedback: String?
    /// Which camera the live picture comes from (contract "Live guide"); nil = not stated.
    public var source: MediaSource?

    /// The contract allows at most this many history items.
    public static let maxHistory = 6

    public init(step: GuideStep, lightId: String? = nil, frameJpegBase64: String, baselineJpegBase64: String? = nil,
                measured: FrameMeasure? = nil, lightStates: [LightSetting], history: [GuideHistoryItem]? = nil,
                feedback: String? = nil) {
        self.step = step
        self.lightId = lightId
        self.frameJpegBase64 = frameJpegBase64
        self.baselineJpegBase64 = baselineJpegBase64
        self.measured = measured
        self.lightStates = lightStates
        self.history = history.map { Array($0.suffix(Self.maxHistory)) }
        self.feedback = feedback
    }

    public init(step: GuideStep, lightId: String? = nil, frame: Data, baseline: Data? = nil, measured: FrameMeasure? = nil,
                lightStates: [LightSetting], history: [GuideHistoryItem]? = nil, feedback: String? = nil) {
        self.init(step: step, lightId: lightId, frameJpegBase64: frame.base64EncodedString(),
                  baselineJpegBase64: baseline?.base64EncodedString(), measured: measured, lightStates: lightStates,
                  history: history, feedback: feedback)
    }
}

public struct APIErrorBody: Decodable, Sendable, Equatable {
    public struct Inner: Decodable, Sendable, Equatable {
        public var code: String
        public var message: String
    }
    public var error: Inner
}

// MARK: Tolerant number decoding

extension KeyedDecodingContainer {
    func decodeFlexibleInt(forKey key: Key) throws -> Int {
        if let i = try? decode(Int.self, forKey: key) { return i }
        let d = try decode(Double.self, forKey: key)
        guard d.isFinite else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "Non-finite number")
        }
        return Int(d.rounded())
    }

    func decodeFlexibleIntIfPresent(forKey key: Key) throws -> Int? {
        guard contains(key), try !decodeNil(forKey: key) else { return nil }
        return try decodeFlexibleInt(forKey: key)
    }
}

// MARK: Dates

public enum ContractDate {
    /// Parses the contract's `createdAt` (ISO 8601, with or without fractional seconds).
    public static func parse(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}
