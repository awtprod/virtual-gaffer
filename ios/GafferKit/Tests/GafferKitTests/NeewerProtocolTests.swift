import XCTest
@testable import GafferKit

final class NeewerProtocolTests: XCTestCase {
    let mac = MACAddress(string: "AA:BB:CC:DD:EE:FF")!

    func hex(_ s: String) -> [UInt8] {
        s.split(separator: " ").map { UInt8($0, radix: 16)! }
    }

    func testChecksumIsSumOfPrecedingBytesMod256() {
        XCTAssertEqual(NeewerFrame.checksum([0x78, 0x81, 0x01, 0x01]), 0xFB)
        XCTAssertEqual(NeewerFrame.checksum([0xFF, 0xFF, 0x02]), 0x00)
        XCTAssertEqual(NeewerFrame.checksum([]), 0x00)
    }

    func testClassicPower() throws {
        XCTAssertEqual(try NeewerFrame.power(true), hex("78 81 01 01 FB"))
        XCTAssertEqual(try NeewerFrame.power(false), hex("78 81 01 02 FC"))
    }

    func testClassicCCT5600At50() throws {
        let three = try NeewerFrame.cct(brightness: 50, kelvin: 5600, variant: .classic3)
        XCTAssertEqual(three.map(\.bytes), [hex("78 87 02 32 38 6B")])
        let five = try NeewerFrame.cct(brightness: 50, kelvin: 5600, gm: 0, variant: .classic5)
        XCTAssertEqual(five.map(\.bytes), [hex("78 87 05 32 38 32 00 00 A0")])
    }

    func testClassic5GMEncodings() throws {
        let offset = try NeewerFrame.cct(brightness: 50, kelvin: 5600, gm: -10, variant: .classic5, gmEncoding: .offset50)
        XCTAssertEqual(offset[0].bytes[5], 40)
        let signed = try NeewerFrame.cct(brightness: 50, kelvin: 5600, gm: -10, variant: .classic5, gmEncoding: .signed)
        XCTAssertEqual(signed[0].bytes[5], 0xF6)
        XCTAssertEqual(signed[0].bytes.last, NeewerFrame.checksum(signed[0].bytes.dropLast()))
    }

    func testCCTOnlyLightSendsBrightnessThenTemperature() throws {
        let cmds = try NeewerFrame.cct(brightness: 50, kelvin: 5600, variant: .cctOnly)
        XCTAssertEqual(cmds.map(\.kind), [.brightness, .cctOnlyTemperature])
        XCTAssertEqual(cmds[0].bytes, hex("78 82 01 32 2D"))
        XCTAssertEqual(cmds[1].bytes, hex("78 83 01 38 34"))
    }

    func testClassicHSI() throws {
        XCTAssertEqual(try NeewerFrame.hsi(hue: 240, saturation: 100, brightness: 50), hex("78 86 04 F0 00 64 32 88"))
        // Hue above 255 uses the high byte.
        let h300 = try NeewerFrame.hsi(hue: 300, saturation: 100, brightness: 100)
        XCTAssertEqual(Array(h300[3...4]), [0x2C, 0x01])
    }

    func testInfinityVectors() throws {
        XCTAssertEqual(try NeewerFrame.power(true, variant: .infinity, mac: mac), hex("78 8D 08 AA BB CC DD EE FF 81 01 8A"))
        let cct = try NeewerFrame.cct(brightness: 50, kelvin: 5600, gm: 0, variant: .infinity, mac: mac)
        XCTAssertEqual(cct.map(\.bytes), [hex("78 90 0B AA BB CC DD EE FF 87 32 38 32 04 35")])
        XCTAssertEqual(try NeewerFrame.hsi(hue: 240, saturation: 100, brightness: 50, variant: .infinity, mac: mac),
                       hex("78 8F 0C AA BB CC DD EE FF 86 F0 00 64 32 00 1A"))
    }

    func testInfinityWithoutMACThrows() {
        XCTAssertThrowsError(try NeewerFrame.power(true, variant: .infinity, mac: nil)) {
            XCTAssertEqual($0 as? NeewerEncodingError, .macRequired)
        }
        XCTAssertThrowsError(try NeewerFrame.cct(brightness: 1, kelvin: 3200, variant: .infinity))
        XCTAssertThrowsError(try NeewerFrame.hsi(hue: 1, saturation: 1, brightness: 1, variant: .infinity))
    }

    func testStatusRequestAndParse() {
        XCTAssertEqual(NeewerFrame.statusRequest, hex("78 85 00 FD"))
        XCTAssertEqual(NeewerFrame.parseStatus(hex("78 02 01 01 7C")), .on)
        XCTAssertEqual(NeewerFrame.parseStatus(hex("78 02 01 02 7D")), .standby)
        XCTAssertNil(NeewerFrame.parseStatus(hex("78 02 01 01 00")), "bad checksum")
        XCTAssertNil(NeewerFrame.parseStatus(hex("78 01 01 01 7B")), "other tag")
    }

    func testMACParsing() {
        XCTAssertEqual(MACAddress(string: "aa-bb-cc-dd-ee-ff")?.description, "AA:BB:CC:DD:EE:FF")
        XCTAssertEqual(MACAddress(string: "AABBCCDDEEFF")?.description, "AA:BB:CC:DD:EE:FF")
        XCTAssertEqual(MACAddress(string: " aa:bb:cc:dd:ee:ff ")?.description, "AA:BB:CC:DD:EE:FF")
        XCTAssertNil(MACAddress(string: "AA:BB:CC:DD:EE"))
        XCTAssertNil(MACAddress(string: "AA:BB:CC:DD:EE:FG"))
        XCTAssertNil(MACAddress(string: "AA:BB:CC:DD:EE:FF:00"))
    }

    func testMACGuessFromManufacturerData() {
        // company id 0x0001 + 6 bytes
        let data = Data([0x01, 0x00, 0xC4, 0xAC, 0x05, 0x12, 0x34, 0x56])
        let guesses = MACGuess.candidates(manufacturerData: data)
        XCTAssertEqual(guesses.map(\.description), ["C4:AC:05:12:34:56", "56:34:12:05:AC:C4"])
        XCTAssertEqual(MACGuess.candidates(manufacturerData: Data([0x01, 0x00, 0, 0, 0, 0, 0, 0])), [])
        XCTAssertEqual(MACGuess.candidates(manufacturerData: Data([0x01, 0x00, 0x01])), [])
        XCTAssertEqual(MACGuess.candidates(manufacturerData: nil), [])
    }
}
