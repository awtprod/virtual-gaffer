import XCTest
@testable import GafferKit

final class NeewerModelTests: XCTestCase {
    func testNameFilter() {
        for name in ["NEEWER-RGB660 PRO", "NW-20210012&1A2B3C4D", "NW-RGB480", "NWR-RGB530", "SL90", "neewer cb60", "NEE-xyz"] {
            XCTAssertTrue(NeewerNames.isNeewerLight(name), name)
        }
        for name in ["NH-PD1&00000000", "nh-anything", "JBL Flip 5", "", "Tesla", "Island"] {
            XCTAssertFalse(NeewerNames.isNeewerLight(name), name)
        }
        XCTAssertFalse(NeewerNames.isNeewerLight(nil))
    }

    func testNameParsing() {
        XCTAssertEqual(NeewerNames.parse("NEEWER-RGB660 PRO"), NeewerName(projectName: "RGB660 PRO", modelId: nil, suffix: nil))
        XCTAssertEqual(NeewerNames.parse("NW-RGB660"), NeewerName(projectName: "RGB660", modelId: nil, suffix: nil))
        XCTAssertEqual(NeewerNames.parse("NWR-RGB530"), NeewerName(projectName: "RGB530", modelId: nil, suffix: nil))
        XCTAssertEqual(NeewerNames.parse("NW-20210012&1A2B3C4D"), NeewerName(projectName: "CB60 RGB", modelId: "20210012", suffix: "1A2B3C4D"))
        XCTAssertEqual(NeewerNames.parse("NW-20230112&03440600"), NeewerName(projectName: "CB120B", modelId: "20230112", suffix: "03440600"))
        XCTAssertEqual(NeewerNames.parse("NW-29999999&00000000").projectName, "29999999", "unknown id kept as-is")
    }

    func testRGBPanels() {
        for name in ["NEEWER-RGB660 PRO", "NW-RGB660", "NEEWER-RGB480", "NW-RGB530", "NEEWER-RGB530 PRO", "NW-RGB660PRO"] {
            let p = NeewerCatalog.profile(forAdvertisedName: name)
            XCTAssertEqual(p.kind, .panel, name)
            XCTAssertTrue(p.rgb, name)
            XCTAssertFalse(p.gm, name)
            XCTAssertEqual(p.cct, .classic5, name)
            XCTAssertEqual(p.power, .classic, name)
            XCTAssertEqual(p.hsi, .classic, name)
            XCTAssertEqual(p.cctMinK, 3200, name)
            XCTAssertEqual(p.cctMaxK, 5600, name)
            XCTAssertFalse(p.needsMAC, name)
            XCTAssertEqual(p.confidence, .known, name)
        }
        XCTAssertEqual(NeewerCatalog.profile(forAdvertisedName: "NW-RGB660PRO").model, "RGB660 PRO")
    }

    func testRGBCOBs() {
        let cb60 = NeewerCatalog.profile(forAdvertisedName: "NW-20210012&1A2B3C4D")
        XCTAssertEqual(cb60.model, "CB60 RGB")
        XCTAssertEqual(cb60.kind, .cob)
        XCTAssertTrue(cb60.rgb)
        XCTAssertTrue(cb60.gm)
        XCTAssertEqual(cb60.cct, .classic5)
        XCTAssertEqual(cb60.gmEncoding, .offset50)
        XCTAssertEqual([cb60.cctMinK, cb60.cctMaxK], [2700, 6500])

        let ms60c = NeewerCatalog.profile(forAdvertisedName: "NW-20210035&5E6F7A8B")
        XCTAssertEqual(ms60c.model, "MS60C")
        XCTAssertEqual(ms60c.cct, .infinity)
        XCTAssertEqual(ms60c.power, .classic)
        XCTAssertEqual(ms60c.hsi, .classic)
        XCTAssertTrue(ms60c.needsMAC)

        let cb100c = NeewerCatalog.profile(forAdvertisedName: "NW-20220051&00112233")
        XCTAssertEqual(cb100c.model, "CB100C")
        XCTAssertEqual(cb100c.cct, .classic5)
        XCTAssertEqual(cb100c.gmEncoding, .signed)
        XCTAssertTrue(cb100c.rgb && cb100c.gm)
    }

    func testOtherFamilies() {
        XCTAssertEqual(NeewerCatalog.profile(forAdvertisedName: "NW-20210034&00000000").cct, .cctOnly) // MS60B
        let sl90 = NeewerCatalog.profile(forAdvertisedName: "NW-20240073&00000000")
        XCTAssertEqual([sl90.cct.rawValue, sl90.power.rawValue, sl90.hsi.rawValue], ["infinity", "infinity", "infinity"])
        XCTAssertEqual(NeewerCatalog.profile(forAdvertisedName: "NW-20220057&00000000").model, "SL90 Pro")
        let unknownBi = NeewerCatalog.profile(forAdvertisedName: "NW-FOO200B")
        XCTAssertEqual(unknownBi.confidence, .guess)
        XCTAssertFalse(unknownBi.rgb)
        XCTAssertEqual(NeewerCatalog.profile(forAdvertisedName: "NEEWER-MYSTERY").confidence, .guess)
    }

    func testPickerModelsAllResolve() {
        for m in NeewerCatalog.pickerModels {
            let p = NeewerCatalog.profile(forModel: m)
            XCTAssertLessThan(p.cctMinK, p.cctMaxK, m)
        }
    }

    // MARK: Clamp + encode

    let panel = NeewerCatalog.profile(forModel: "RGB660 PRO")
    let cob = NeewerCatalog.profile(forModel: "CB60 RGB")

    func testClampCCTToLightRange() throws {
        let s = LightSetting(lightId: "x", power: true, mode: .cct, brightness: 140, cctK: 2000, gm: 30)
        let c = try NeewerEncoder.clamp(s, to: panel)
        XCTAssertEqual(c.brightness, 100)
        XCTAssertEqual(c.cctK, 3200)
        XCTAssertNil(c.gm, "panel has no GM")
        let hot = try NeewerEncoder.clamp(LightSetting(lightId: "x", power: true, mode: .cct, brightness: -5, cctK: 9000, gm: -80), to: cob)
        XCTAssertEqual(hot.brightness, 0)
        XCTAssertEqual(hot.cctK, 6500)
        XCTAssertEqual(hot.gm, -50)
    }

    func testClampHSI() throws {
        let c = try NeewerEncoder.clamp(LightSetting(lightId: "x", power: true, mode: .hsi, brightness: 50, hue: 400, saturation: 120), to: panel)
        XCTAssertEqual(c.hue, 360)
        XCTAssertEqual(c.saturation, 100)
        let ms60b = NeewerCatalog.profile(forModel: "MS60B")
        XCTAssertThrowsError(try NeewerEncoder.clamp(LightSetting(lightId: "x", power: true, mode: .hsi, brightness: 50, hue: 10, saturation: 10), to: ms60b)) {
            XCTAssertEqual($0 as? NeewerEncodingError, .hsiUnsupported)
        }
    }

    func testEncodeClampsBeforeEncoding() throws {
        // 9000 K on a 3200–5600 K panel encodes as 56 (5600 K).
        let cmds = try NeewerEncoder.commands(for: LightSetting(lightId: "x", power: true, mode: .cct, brightness: 50, cctK: 9000), profile: panel, mac: nil)
        XCTAssertEqual(cmds.map(\.kind), [.power, .cct])
        XCTAssertEqual(cmds[0].bytes, [0x78, 0x81, 0x01, 0x01, 0xFB])
        XCTAssertEqual(cmds[1].bytes, [0x78, 0x87, 0x05, 0x32, 0x38, 0x32, 0x00, 0x00, 0xA0])
    }

    func testEncodePowerOffOnlySendsPower() throws {
        let cmds = try NeewerEncoder.commands(for: LightSetting(lightId: "x", power: false, mode: .cct, brightness: 50, cctK: 4000), profile: panel, mac: nil)
        XCTAssertEqual(cmds, [NeewerCommand(kind: .power, bytes: [0x78, 0x81, 0x01, 0x02, 0xFC])])
    }

    func testEncodeMS60CNeedsMAC() throws {
        let ms60c = NeewerCatalog.profile(forModel: "MS60C")
        let s = LightSetting(lightId: "x", power: true, mode: .cct, brightness: 50, cctK: 5600)
        XCTAssertThrowsError(try NeewerEncoder.commands(for: s, profile: ms60c, mac: nil))
        let mac = MACAddress(string: "AA:BB:CC:DD:EE:FF")!
        let cmds = try NeewerEncoder.commands(for: s, profile: ms60c, mac: mac)
        XCTAssertEqual(cmds[0].bytes, [0x78, 0x81, 0x01, 0x01, 0xFB], "MS60C power stays classic")
        XCTAssertEqual(NeewerFrame.hex(cmds[1].bytes), "78 90 0B AA BB CC DD EE FF 87 32 38 32 04 35")
    }

    func testEncodeHSIOnPanel() throws {
        let cmds = try NeewerEncoder.commands(for: LightSetting(lightId: "x", power: true, mode: .hsi, brightness: 50, hue: 240, saturation: 100), profile: panel, mac: nil)
        XCTAssertEqual(NeewerFrame.hex(cmds[1].bytes), "78 86 04 F0 00 64 32 88")
    }
}
