import Foundation

// Model table and name→model resolution. The model-id table and the per-model command
// variants are ported from keefo/NeewerLite (MIT, Copyright (c) 2021 Xu Lian): its
// `getProjectName`, `getLightType` and Database/lights.json (v4). Where
// taburineagle/NeewerLite-Python (MIT, Copyright (c) 2021-2022 Zach Glenwright)
// disagrees, the profile carries a note, and every field is user-overridable in the app.

/// Everything the app needs to drive one light model.
public struct NeewerProfile: Codable, Sendable, Equatable {
    public enum Confidence: String, Codable, Sendable {
        /// Matched a model in the NeewerLite table.
        case known
        /// Family-level guess (unknown model id/name).
        case guess
        /// The user changed it.
        case userSet
    }

    public var model: String
    public var kind: LightKind
    public var rgb: Bool
    public var gm: Bool
    public var cctMinK: Int
    public var cctMaxK: Int
    public var cct: CCTVariant
    public var power: FrameVariant
    public var hsi: FrameVariant
    public var gmEncoding: GMEncoding
    public var confidence: Confidence
    /// Why this profile might be wrong (source disagreement etc.).
    public var note: String?

    public init(model: String, kind: LightKind, rgb: Bool, gm: Bool, cctMinK: Int, cctMaxK: Int,
                cct: CCTVariant, power: FrameVariant = .classic, hsi: FrameVariant = .classic,
                gmEncoding: GMEncoding = .offset50, confidence: Confidence = .known, note: String? = nil) {
        self.model = model
        self.kind = kind
        self.rgb = rgb
        self.gm = gm
        self.cctMinK = cctMinK
        self.cctMaxK = cctMaxK
        self.cct = cct
        self.power = power
        self.hsi = hsi
        self.gmEncoding = gmEncoding
        self.confidence = confidence
        self.note = note
    }

    /// True if any command for this light embeds the MAC address.
    public var needsMAC: Bool { cct == .infinity || power == .infinity || (rgb && hsi == .infinity) }
}

/// A parsed advertised name.
public struct NeewerName: Equatable, Sendable {
    /// Model name ("RGB660 PRO", "CB60 RGB") or the raw remainder when unknown.
    public var projectName: String
    /// 8-digit model id from `NW-<id>&<hex>` names.
    public var modelId: String?
    /// The 8 hex chars after `&` in `NW-<id>&<hex>` names.
    public var suffix: String?
}

public enum NeewerNames {
    /// Should this advertised name be offered as a Neewer light?
    public static func isNeewerLight(_ name: String?) -> Bool {
        guard let name, !name.isEmpty else { return false }
        let n = name.lowercased()
        if n.hasPrefix("nh-") { return false } // Neewer Home series: different protocol
        if n.hasPrefix("nw-") || n.hasPrefix("neewer-") || n.hasPrefix("sl") { return true }
        return n.contains("nwr") || n.contains("neewer") || n.contains("nee")
    }

    /// Model id → model name (NeewerLite `getProjectName`).
    public static let modelIds: [String: String] = [
        "20200015": "RGB1",
        "20200037": "SL90",
        "20240073": "SL90",
        "20200049": "RGB1200",
        "20210006": "Apollo 150D",
        "20210007": "RGB C80",
        "20210012": "CB60 RGB",
        "20210018": "BH-30S RGB",
        "20210034": "MS60B",
        "20210035": "MS60C",
        "20210036": "TL60 RGB",
        "20210037": "CB200B",
        "20220014": "CB60B",
        "20220016": "PL60C",
        "20220035": "MS150B",
        "20220041": "AS600B",
        "20220043": "FS150B",
        "20220046": "RP19C",
        "20220051": "CB100C",
        "20220055": "CB300B",
        "20220057": "SL90 Pro",
        "20230021": "BH-30S RGB",
        "20230025": "RGB1200",
        "20230031": "TL120C",
        "20230042": "HS60C",
        "20230050": "FS230 5600K",
        "20230051": "FS230B",
        "20230052": "FS150 5600K",
        "20230064": "TL60 RGB",
        "20230112": "CB120B",
        "20240063": "BH20C",
    ]

    public static func parse(_ rawName: String) -> NeewerName {
        let name = rawName.trimmingCharacters(in: .whitespaces)
        let upper = name.uppercased()
        if upper.hasPrefix("NW-"), let amp = name.lastIndex(of: "&") {
            let idPart = String(name[name.index(name.startIndex, offsetBy: 3)..<amp])
            let suffix = String(name[name.index(after: amp)...])
            if idPart.count == 8, idPart.allSatisfy(\.isNumber) {
                return NeewerName(projectName: modelIds[idPart] ?? idPart, modelId: idPart, suffix: suffix)
            }
            return NeewerName(projectName: idPart, modelId: nil, suffix: suffix)
        }
        if upper.hasPrefix("NEEWER-") || upper.hasPrefix("NEEWER ") {
            return NeewerName(projectName: String(name.dropFirst(7)), modelId: nil, suffix: nil)
        }
        if upper.hasPrefix("NWR-") || upper.hasPrefix("NWR ") {
            return NeewerName(projectName: String(name.dropFirst(4)), modelId: nil, suffix: nil)
        }
        if upper.hasPrefix("NW-") {
            return NeewerName(projectName: String(name.dropFirst(3)), modelId: nil, suffix: nil)
        }
        return NeewerName(projectName: name, modelId: nil, suffix: nil)
    }
}

public enum NeewerCatalog {
    private static let rgbPanelNames: Set<String> = ["RGB480", "RGB530", "RGB660", "RGB530 PRO", "RGB660 PRO", "RGB-P200", "RGB450", "RGB650"]

    /// Resolve the profile for an advertised name.
    public static func profile(forAdvertisedName raw: String) -> NeewerProfile {
        let parsed = NeewerNames.parse(raw)
        return profile(forModel: parsed.projectName, modelId: parsed.modelId)
    }

    /// Resolve by model name (as shown in the model picker) and optional 8-digit id.
    public static func profile(forModel model: String, modelId: String? = nil) -> NeewerProfile {
        let m = model.trimmingCharacters(in: .whitespaces).uppercased()
        let squashed = m.replacingOccurrences(of: "PRO", with: " PRO").replacingOccurrences(of: "  ", with: " ")

        // RGB LED panels (RGB660 / RGB660 PRO / RGB480 / RGB530 class) — NeewerLite type 3.
        if rgbPanelNames.contains(m) || rgbPanelNames.contains(squashed) {
            return NeewerProfile(model: rgbPanelNames.contains(m) ? m : squashed, kind: .panel, rgb: true, gm: false, cctMinK: 3200, cctMaxK: 5600,
                                 cct: .classic5,
                                 note: "NeewerLite's database sends the 5-byte CCT frame (GM byte fixed at neutral); NeewerLite-Python sends the 3-byte frame. If CCT changes don't take, switch the CCT variant to Classic (78 87 02).")
        }
        // RGB COBs.
        if m.contains("CB60 RGB") || m.contains("CB60RGB") {
            return NeewerProfile(model: "CB60 RGB", kind: .cob, rgb: true, gm: true, cctMinK: 2700, cctMaxK: 6500,
                                 cct: .classic5, gmEncoding: .offset50,
                                 note: "NeewerLite (type 22) uses the 5-byte classic frame; NeewerLite-Python uses Infinity (MAC) and 2500–6500 K. If it ignores commands, enter the MAC and switch all variants to Infinity.")
        }
        if m.contains("CB100C") {
            return NeewerProfile(model: "CB100C", kind: .cob, rgb: true, gm: true, cctMinK: 2700, cctMaxK: 6500,
                                 cct: .classic5, gmEncoding: .signed,
                                 note: "NeewerLite (type 49) encodes GM as a signed byte in the 5-byte frame; unverified on hardware. If green/magenta goes wrong, switch GM encoding to GM + 50.")
        }
        if m.contains("MS60C") {
            return NeewerProfile(model: "MS60C", kind: .cob, rgb: true, gm: true, cctMinK: 3200, cctMaxK: 5600,
                                 cct: .infinity, power: .classic, hsi: .classic,
                                 note: "NeewerLite (type 25) sends CCT as an Infinity frame with the MAC; power and HSI stay classic. Without a MAC, try CCT variant Classic (78 87 02). The real CCT range may be wider (2700–6500 K).")
        }
        if m.contains("CB60B") {
            return NeewerProfile(model: "CB60B", kind: .cob, rgb: false, gm: false, cctMinK: 3200, cctMaxK: 5600, cct: .classic5)
        }
        if m.contains("MS60B") {
            return NeewerProfile(model: "MS60B", kind: .cob, rgb: false, gm: false, cctMinK: 3200, cctMaxK: 5600, cct: .cctOnly,
                                 note: "NeewerLite-Python treats MS60B as Infinity with 2700–6500 K.")
        }
        if m == "RGB1" || m.contains("RGB1-A") {
            return NeewerProfile(model: "RGB1", kind: .panel, rgb: true, gm: false, cctMinK: 3200, cctMaxK: 5600, cct: .classic5,
                                 note: "NeewerLite-Python treats RGB1 as Infinity (MAC).")
        }
        if m.contains("SL90 PRO") {
            return NeewerProfile(model: "SL90 Pro", kind: .panel, rgb: true, gm: true, cctMinK: 2500, cctMaxK: 10000,
                                 cct: .infinity, power: .classic, hsi: .classic,
                                 note: "NeewerLite-Python uses Infinity for power and HSI too.")
        }
        if modelId == "20200037" || modelId == "20240073" {
            return NeewerProfile(model: "SL90", kind: .panel, rgb: true, gm: true, cctMinK: 2500, cctMaxK: 10000,
                                 cct: .infinity, power: .infinity, hsi: .infinity)
        }
        if m.contains("BH-30S RGB") {
            if modelId == "20230021" {
                return NeewerProfile(model: "BH-30S RGB", kind: .tube, rgb: true, gm: true, cctMinK: 2500, cctMaxK: 10000,
                                     cct: .infinity, power: .infinity, hsi: .infinity)
            }
            return NeewerProfile(model: "BH-30S RGB", kind: .tube, rgb: true, gm: true, cctMinK: 3200, cctMaxK: 5600, cct: .infinity)
        }
        if m.contains("TL60 RGB") {
            return NeewerProfile(model: "TL60 RGB", kind: .tube, rgb: true, gm: false, cctMinK: 3200, cctMaxK: 5600, cct: .classic5)
        }
        if m.contains("RGB62") {
            return NeewerProfile(model: "RGB62", kind: .panel, rgb: true, gm: true, cctMinK: 2500, cctMaxK: 8500, cct: .classic5)
        }
        if m.contains("RGB-P280") {
            return NeewerProfile(model: "RGB-P280", kind: .panel, rgb: true, gm: false, cctMinK: 3200, cctMaxK: 5600, cct: .classic3)
        }
        if m.contains("RGB1200") {
            return NeewerProfile(model: "RGB1200", kind: .cob, rgb: true, gm: false, cctMinK: 3200, cctMaxK: 5600,
                                 cct: modelId == "20230025" ? .classic3 : .classic5)
        }
        if m.contains("CL124 RGB(II)") || m.contains("RGB18(II)") {
            return NeewerProfile(model: canonical(m), kind: .panel, rgb: true, gm: false, cctMinK: 3200, cctMaxK: 5600, cct: .classic3)
        }
        if m.contains("RGB168") {
            return NeewerProfile(model: "RGB168", kind: .panel, rgb: true, gm: false, cctMinK: 2500, cctMaxK: 8500, cct: .classic5)
        }
        if m == "SL90" {
            // Old SL90 name without a model id — NeewerLite type 14.
            return NeewerProfile(model: "SL90", kind: .panel, rgb: false, gm: false, cctMinK: 3200, cctMaxK: 5600, cct: .classic5,
                                 note: "Newer SL90s advertise as NW-20200037/20240073 and use Infinity with 2500–10000 K.")
        }
        if m.hasPrefix("SL") && !m.contains("RGB") {
            let max = m.contains("SL140") ? 9000 : 8500
            return NeewerProfile(model: canonical(m), kind: .panel, rgb: false, gm: false, cctMinK: 2500, cctMaxK: max, cct: .cctOnly,
                                 confidence: .guess,
                                 note: "NeewerLite has no database entry for this SL light; NeewerLite-Python sends classic 78 87 02 for SL70/SL80. Some SL lights have RGB — set it if yours does.")
        }
        if m.contains("RGB") {
            // Other RGB panels (RGB176, RGB18, RGB190, RGB960…, RGB C80, CL124-RGB): NeewerLite uses the 5-byte frame.
            return NeewerProfile(model: canonical(m), kind: .panel, rgb: true, gm: false, cctMinK: 3200, cctMaxK: 5600, cct: .classic5,
                                 confidence: .known)
        }
        // Unknown: family guess from the model name. Bi-colour models end in "B", RGB models in "C".
        let kind: LightKind = (m.hasPrefix("CB") || m.hasPrefix("MS") || m.hasPrefix("FS") || m.hasPrefix("AS")) ? .cob
            : (m.hasPrefix("TL") || m.hasPrefix("BH")) ? .tube : .other
        if m.hasSuffix("B") {
            return NeewerProfile(model: canonical(m), kind: kind, rgb: false, gm: false, cctMinK: 3200, cctMaxK: 5600, cct: .cctOnly,
                                 confidence: .guess, note: "Unknown model — guessed bi-colour. Check the variant and CCT range against how the light responds.")
        }
        return NeewerProfile(model: canonical(m), kind: kind, rgb: m.hasSuffix("C"), gm: false, cctMinK: 3200, cctMaxK: 5600, cct: .classic3,
                             confidence: .guess, note: "Unknown model — guessed. Check the variant and CCT range against how the light responds.")
    }

    /// Models offered in the picker (RGB panels and RGB COBs first).
    public static let pickerModels: [String] = [
        "RGB660 PRO", "RGB660", "RGB480", "RGB530", "RGB530 PRO", "CB60 RGB", "MS60C", "CB100C",
        "RGB450", "RGB650", "RGB-P200", "RGB1", "RGB62", "RGB168", "RGB1200", "RGB-P280", "TL60 RGB", "BH-30S RGB",
        "CB60B", "MS60B", "SL90", "SL90 Pro", "SL80",
    ]

    private static func canonical(_ upper: String) -> String { upper }
}

/// Clamping and encoding of a contract `LightSetting` for one light.
public enum NeewerEncoder {
    /// Clamp a setting to what the light can do. Throws only for HSI on a non-RGB light.
    public static func clamp(_ s: LightSetting, to p: NeewerProfile) throws -> LightSetting {
        var out = s
        out.brightness = min(100, max(0, s.brightness))
        switch s.mode {
        case .cct:
            let lo = min(p.cctMinK, p.cctMaxK), hi = max(p.cctMinK, p.cctMaxK)
            let k = s.cctK ?? (5600 < lo || 5600 > hi ? (lo + hi) / 2 : 5600)
            out.cctK = min(hi, max(lo, k))
            out.gm = p.gm ? min(50, max(-50, s.gm ?? 0)) : nil
            out.hue = nil
            out.saturation = nil
        case .hsi:
            guard p.rgb else { throw NeewerEncodingError.hsiUnsupported }
            out.hue = min(360, max(0, s.hue ?? 0))
            out.saturation = min(100, max(0, s.saturation ?? 100))
            out.cctK = nil
            out.gm = nil
        }
        return out
    }

    /// The frames to send, in order. Power off sends only the power frame.
    public static func commands(for setting: LightSetting, profile p: NeewerProfile, mac: MACAddress?) throws -> [NeewerCommand] {
        let s = try clamp(setting, to: p)
        if !s.power {
            return [NeewerCommand(kind: .power, bytes: try NeewerFrame.power(false, variant: p.power, mac: mac))]
        }
        var out = [NeewerCommand(kind: .power, bytes: try NeewerFrame.power(true, variant: p.power, mac: mac))]
        switch s.mode {
        case .cct:
            out += try NeewerFrame.cct(brightness: s.brightness, kelvin: s.cctK ?? p.cctMinK, gm: s.gm ?? 0,
                                       variant: p.cct, gmEncoding: p.gmEncoding, mac: mac)
        case .hsi:
            out.append(NeewerCommand(kind: .hsi, bytes: try NeewerFrame.hsi(hue: s.hue ?? 0, saturation: s.saturation ?? 100,
                                                                             brightness: s.brightness, variant: p.hsi, mac: mac)))
        }
        return out
    }
}
