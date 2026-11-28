import Foundation

/// Bundled sample data for demo mode (no server, no lights).
public enum DemoData {
    public struct DemoLight: Sendable {
        public var advertisedName: String
        public var label: String
    }

    /// The demo kit: two RGB panels and two RGB COBs.
    public static let lights: [DemoLight] = [
        DemoLight(advertisedName: "NEEWER-RGB660 PRO", label: "Big panel"),
        DemoLight(advertisedName: "NW-RGB660", label: "Panel B"),
        DemoLight(advertisedName: "NW-20210012&1A2B3C4D", label: "CB60 RGB"),
        DemoLight(advertisedName: "NW-20210035&5E6F7A8B", label: "MS60C"),
    ]

    static let iso = "2026-11-28T12:00:00Z"

    static let lookFor = [
        "Far cheek lit, near cheek falling into shadow, a small triangle of light under the far eye.",
        "Shadow side opened up a little: you can see detail in it, but it stays darker than the lit side.",
        "A thin bright edge along the hair and shoulder on camera-right; nothing on the face.",
        "Teal wash on the wall behind, brightest low and fading upward; no teal on the subject.",
    ]

    /// A plan for whatever lights are present (first four get key/fill/back/background).
    public static func plan(lights: [Light], look: String?) -> Plan {
        let roles: [(PlacementRole, String, String?, MapPoint, LightSetting)] = [
            (.key, "Camera-left, 45° off the lens axis, 5 ft from the subject, head height + 1 ft, angled down ~15°, feathered so the edge of the beam hits the face.",
             "Softbox with grid", MapPoint(x: -0.55, y: -0.45, aimDeg: 50),
             LightSetting(lightId: "", power: true, mode: .cct, brightness: 70, cctK: 3800)),
            (.fill, "Camera-right, close to the lens axis, 6 ft back, bounced off foam core so the shadow side reads but stays two stops under.",
             "Bounce (foam core)", MapPoint(x: 0.45, y: -0.6, aimDeg: 320),
             LightSetting(lightId: "", power: true, mode: .cct, brightness: 20, cctK: 4300)),
            (.back, "Behind the subject, camera-right, 4 ft up on a stand, aimed at the back of the head and shoulder for a rim.",
             "Bare, barn doors in", MapPoint(x: 0.4, y: 0.55, aimDeg: 225),
             LightSetting(lightId: "", power: true, mode: .cct, brightness: 45, cctK: 5600, gm: 0)),
            (.background, "On the floor behind the subject, 3 ft from the wall, washing it upward in teal.",
             nil, MapPoint(x: -0.2, y: 0.9, aimDeg: 0),
             LightSetting(lightId: "", power: true, mode: .hsi, brightness: 35, hue: 185, saturation: 80)),
        ]
        var placements: [Placement] = []
        for (i, light) in lights.enumerated() {
            if i < roles.count {
                var (role, position, modifier, map, setting) = roles[i]
                setting.lightId = light.id
                if setting.mode == .hsi && !light.rgb {
                    setting = LightSetting(lightId: light.id, power: true, mode: .cct, brightness: 35, cctK: light.cctMinK)
                }
                if let k = setting.cctK { setting.cctK = min(light.cctMaxK, max(light.cctMinK, k)) }
                if !light.gm { setting.gm = nil }
                placements.append(Placement(lightId: light.id, role: role, position: position, modifier: modifier,
                                            lookFor: lookFor[i], map: map, setting: setting))
            } else {
                placements.append(Placement(lightId: light.id, role: .unused, position: "Not needed for this look — leave it off.",
                                            setting: LightSetting(lightId: light.id, power: false, mode: .cct, brightness: 0, cctK: light.cctMinK)))
            }
        }
        let title = look.map { $0.split(separator: ":").first.map(String.init) ?? $0 } ?? "Moody interview, warm key"
        return Plan(
            id: "demo-plan-\(title.count)",
            createdAt: iso,
            lookTitle: title.isEmpty ? "Moody interview, warm key" : title,
            summary: "Low-key interview: a warm, soft key from camera-left with fast falloff, a gentle bounce fill, a cool rim to separate the subject from the background, and a teal wash on the back wall for depth.",
            placements: placements,
            steps: [
                "Kill the overheads and close the blinds on the window behind camera.",
                "Seat the subject 6 ft from the back wall so the background light doesn't spill onto them.",
                "Set the key first and check the face on the monitor before adding anything else.",
                "Bring in the bounce fill until the shadow side just shows detail.",
                "Add the rim, then the background wash last.",
            ],
            camera: CameraSettings(iso: 800, shutterAngle: 180, whiteBalanceK: 4300, tint: 0, aperture: "f/2.8", nd: "Clear"),
            cameraNote: "Balance at 4300 K so the key reads warm and the rim reads cool.",
            alternatives: [
                LookAlternative(title: "Bright corporate", description: "High-key, soft frontal key, even background, daylight balanced."),
                LookAlternative(title: "Noir window light", description: "Hard single source through the blinds, deep shadows, no fill."),
                LookAlternative(title: "Warm documentary", description: "Practical-motivated warm key, tungsten balanced, lamp in frame."),
            ],
            warnings: [
                "Daylight from the window will fight the warm key — block it or gel it.",
                "The RGB panels top out at 5600 K; the rim can't go cooler than that.",
            ])
    }

    /// Demo live-guide answers (see DemoBackend.guide).
    public static func guideTick(_ req: GuideRequest, plan: Plan) -> GuideTick {
        let n = req.history?.count ?? 0
        switch req.step {
        case .position:
            let role = plan.placements.first { $0.lightId == req.lightId }?.role ?? .other
            if let fb = req.feedback {
                return GuideTick(status: .move, say: "OK. Keep the height, swing it toward camera instead.",
                                 detail: "You said \"\(fb)\". Moving it around the subject gets the same shadow.")
            }
            let moves: [PlacementRole: [(String, String)]] = [
                .key: [("Bring it a foot toward the lens.", "The far cheek is still dark; the light sits too far to the side."),
                       ("Raise it about a foot.", "No shadow under the nose yet, so the key is at eye level.")],
                .fill: [("Back it off two feet.", "The fill is almost as bright as the key; the shadow side is flat.")],
                .back: [("Swing it left a little.", "The rim is hitting the ear instead of the hair.")],
                .background: [("Tilt it up a touch.", "The wash stops halfway up the wall.")],
            ]
            let script = moves[role] ?? [("Move it a little closer.", "The light is too weak to read in the frame.")]
            if n < script.count { return GuideTick(status: .move, say: script[n].0, detail: script[n].1) }
            return GuideTick(status: .good, say: n == script.count ? "Good. Hold it there." : "Still good.",
                             detail: "This matches the placement: \(plan.placements.first { $0.lightId == req.lightId }?.lookFor ?? "as planned").")
        case .balance:
            let states = Dictionary(req.lightStates.map { ($0.lightId, $0) }, uniquingKeysWith: { a, _ in a })
            func changed(_ role: PlacementRole, _ f: (inout LightSetting) -> Void) -> [LightSetting] {
                guard let p = plan.placements.first(where: { $0.role == role }) else { return [] }
                var s = states[p.lightId] ?? p.setting
                f(&s)
                return [s]
            }
            switch n {
            case 0:
                return GuideTick(status: .move, say: "Key's a touch hot. Bringing it down.", detail: "The forehead is clipping; the key is about half a stop over.",
                                 adjustments: changed(.key) { $0.brightness = max(5, $0.brightness - 7) })
            case 1:
                return GuideTick(status: .move, say: "Lifting the fill a little.", detail: "The shadow side lost detail after the key came down.",
                                 adjustments: changed(.fill) { $0.brightness = min(100, $0.brightness + 5) })
            default:
                return GuideTick(status: .good, say: n == 2 ? "That's the look." : "Still matches.", detail: "Warm key, soft falloff, rim separates the hair, teal sits under the face.")
            }
        }
    }

    public static func refinement(round: Int, plan: Plan) -> Refinement {
        let done = round >= 2
        var adjustments: [LightSetting] = []
        if !done, let key = plan.placements.first(where: { $0.role == .key }) {
            var s = key.setting
            s.brightness = max(0, s.brightness - 15)
            adjustments.append(s)
        }
        if !done, let fill = plan.placements.first(where: { $0.role == .fill }) {
            var s = fill.setting
            s.brightness = min(100, s.brightness + 5)
            adjustments.append(s)
        }
        return Refinement(
            id: "demo-refine-\(round)",
            createdAt: iso,
            assessment: done
                ? "This matches the look: warm key with soft falloff, the rim separates the hair from the wall, and the teal wash sits a stop under the face."
                : "The key is about a stop too hot on the forehead and the shadow side is crushing. Pull the key down and lift the fill a touch.",
            adjustments: adjustments,
            physical: done ? [] : ["Raise the key 1 ft and tilt it down so the hot spot moves off the forehead.",
                                   "Move the fill bounce 1 ft closer to the subject."],
            camera: done ? nil : CameraSettings(iso: 800, whiteBalanceK: 4300),
            done: done)
    }
}
