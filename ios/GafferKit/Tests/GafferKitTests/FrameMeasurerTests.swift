import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import GafferKit

/// Real photographs (Fixtures/portrait_*.jpg, sources in ios/THIRD_PARTY_NOTICES) and their mirror images:
/// the measured sides must swap. This is the defect the measurement exists to fix.
final class FrameMeasurerTests: XCTestCase {
    static let portraits = ["portrait_rembrandt", "portrait_soft", "portrait_window"]

    func jpeg(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "jpg", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    func image(_ name: String) throws -> CGImage { try FrameMeasurer.image(jpeg(name)) }

    static func context(_ w: Int, _ h: Int) -> CGContext {
        CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    }

    /// Horizontal flip with CoreGraphics.
    static func mirrored(_ img: CGImage) -> CGImage {
        let ctx = context(img.width, img.height)
        ctx.translateBy(x: CGFloat(img.width), y: 0)
        ctx.scaleBy(x: -1, y: 1)
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return ctx.makeImage()!
    }

    static func encode(_ img: CGImage) throws -> Data { try GuideFrameEncoder.encode(img, quality: 0.95) }

    static func describe(_ m: FrameMeasure) -> String {
        func f(_ v: Double?) -> String { v.map { String(format: "%.4f", $0) } ?? "–" }
        let b = m.faceBox.map { String(format: "x %.3f y %.3f w %.3f h %.3f", $0.x, $0.y, $0.w, $0.h) } ?? "none"
        var s = "face \(m.face) L \(f(m.left)) R \(f(m.right)) T \(f(m.top)) B \(f(m.bottom)) clipped \(f(m.clipped)) box [\(b)]"
        if m.lightLeft != nil {
            s += " | light L \(f(m.lightLeft)) R \(f(m.lightRight)) T \(f(m.lightTop)) B \(f(m.lightBottom))"
        }
        return s
    }

    func assertClose(_ a: Double?, _ b: Double?, rel: Double = 0.06, abs: Double = 0.004, _ what: String,
                     file: StaticString = #filePath, line: UInt = #line) {
        guard let a, let b else { return XCTFail("\(what): missing value", file: file, line: line) }
        XCTAssertLessThanOrEqual(Swift.abs(a - b), max(abs, rel * max(a, b)), "\(what): \(a) vs \(b)", file: file, line: line)
    }

    // MARK: Real portraits

    func testPortraitsAndTheirMirrorsSwapSides() throws {
        for name in Self.portraits {
            let img = try image(name)
            let mir = Self.mirrored(img)
            let m = try FrameMeasurer.measure(frame: img, baseline: nil)
            let mm = try FrameMeasurer.measure(frame: mir, baseline: nil)
            print("MEASURE \(name) \(img.width)x\(img.height): \(Self.describe(m))")
            print("MEASURE \(name) mirrored: \(Self.describe(mm))")
            print("MEASURE \(name) summary: \(m.summary.text) | mirrored: \(mm.summary.text)")
            XCTAssertTrue(m.face, "\(name): no face found")
            XCTAssertTrue(mm.face, "\(name) mirrored: no face found")
            guard m.face, mm.face else { continue }
            assertClose(m.left, mm.right, "\(name) left vs mirrored right")
            assertClose(m.right, mm.left, "\(name) right vs mirrored left")
            assertClose(m.top, mm.top, "\(name) top")
            assertClose(m.bottom, mm.bottom, "\(name) bottom")
            let b = try XCTUnwrap(m.faceBox), mb = try XCTUnwrap(mm.faceBox)
            XCTAssertEqual(b.x, 1 - mb.x - mb.w, accuracy: 0.03, "\(name): mirrored box x")
            XCTAssertEqual(b.y, mb.y, accuracy: 0.03, "\(name): box y")
            XCTAssertEqual(b.w, mb.w, accuracy: 0.03, "\(name): box w")
            XCTAssertEqual(b.h, mb.h, accuracy: 0.03, "\(name): box h")
            // Whatever side is brighter, the mirror's brighter side is the other one.
            let l = try XCTUnwrap(m.left), r = try XCTUnwrap(m.right)
            let ml = try XCTUnwrap(mm.left), mr = try XCTUnwrap(mm.right)
            if Swift.abs(l - r) > 0.01 { XCTAssertEqual(l > r, mr > ml, "\(name): brighter side must swap in the mirror") }
        }
    }

    /// The Rembrandt portrait is lit from image-left (its shadow triangle is on the right cheek).
    func testRembrandtPortraitReadsCameraLeft() throws {
        let m = try FrameMeasurer.measure(frame: image("portrait_rembrandt"), baseline: nil)
        let l = try XCTUnwrap(m.left), r = try XCTUnwrap(m.right)
        XCTAssertGreaterThan(l, r * 1.25)
        XCTAssertTrue(m.summary.text.hasPrefix("Measured: camera-left side"), m.summary.text)
        let mm = try FrameMeasurer.measure(frame: Self.mirrored(image("portrait_rembrandt")), baseline: nil)
        XCTAssertTrue(mm.summary.text.hasPrefix("Measured: camera-right side"), mm.summary.text)
    }

    func testFaceBoxIsTopLeftOrigin() throws {
        // The Rembrandt face sits in the upper-middle of a portrait frame: a bottom-left box would put it low.
        let b = try XCTUnwrap(try FrameMeasurer.largestFace(in: image("portrait_rembrandt")))
        XCTAssertLessThan(b.y + b.h / 2, 0.55, "face centre should be in the upper half with a top-left origin: \(b)")
        let conv = FrameMeasurer.topLeftBox(fromVision: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))
        XCTAssertEqual(conv.x, 0.1, accuracy: 1e-9)
        XCTAssertEqual(conv.y, 0.4, accuracy: 1e-9, "top = 1 - (y + h)")
        XCTAssertEqual(conv.w, 0.3, accuracy: 1e-9)
        XCTAssertEqual(conv.h, 0.4, accuracy: 1e-9)
        let clamped = FrameMeasurer.topLeftBox(fromVision: CGRect(x: -0.1, y: 0.8, width: 0.3, height: 0.4))
        XCTAssertEqual(clamped.x, 0, accuracy: 1e-9)
        XCTAssertEqual(clamped.y, 0, accuracy: 1e-9)
        XCTAssertEqual(clamped.w, 0.2, accuracy: 1e-9)
        XCTAssertEqual(clamped.h, 0.2, accuracy: 1e-9)
    }

    func testNoFaceGivesFaceFalseOnly() throws {
        let ctx = Self.context(640, 360)
        let grad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [CGColor(gray: 0.1, alpha: 1), CGColor(gray: 0.8, alpha: 1)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 640, y: 0), options: [])
        let m = try FrameMeasurer.measure(frame: ctx.makeImage()!, baseline: nil)
        XCTAssertEqual(m, .noFace)
        let json = String(decoding: try JSONEncoder().encode(m), as: UTF8.self)
        XCTAssertEqual(json, #"{"face":false}"#)
        XCTAssertEqual(m.summary.text, "No face in frame")
    }

    /// frame = baseline + light added from the left, with the room (baseline) brighter on the right:
    /// the light's own numbers must say left even though the whole frame doesn't.
    func testBaselineDifferenceRecoversTheLightsSide() throws {
        let base = Self.mirrored(try image("portrait_rembrandt")) // ambient: brighter on image-right
        let w = base.width, h = base.height
        let ctx = Self.context(w, h)
        ctx.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = ctx.data!.bindMemory(to: UInt8.self, capacity: w * h * 4)
        let lut = LinearImage.decode
        func encode(_ lin: Float) -> UInt8 {
            let c = min(max(lin, 0), 1)
            let s = c <= 0.0031308 ? c * 12.92 : 1.055 * powf(c, 1 / 2.4) - 0.055
            return UInt8((s * 255).rounded())
        }
        for y in 0..<h {
            for x in 0..<w {
                // Known gradient: +0.10 linear at the left edge, falling to 0 at 80 % of the width.
                let add = 0.10 * max(0, 1 - Float(x) / (Float(w) * 0.8))
                for c in 0..<3 {
                    let i = (y * w + x) * 4 + c
                    px[i] = encode(lut[Int(px[i])] + add)
                }
            }
        }
        let lit = ctx.makeImage()!
        let m = try FrameMeasurer.measure(frameData: Self.encode(lit), baselineData: Self.encode(base), job: nil)
        let ambient = try FrameMeasurer.measure(frame: base, baseline: nil)
        print("MEASURE baseline (ambient) frame: \(Self.describe(ambient))")
        print("MEASURE baseline + left gradient: \(Self.describe(m)) | \(m.summary.text)")
        XCTAssertTrue(m.face)
        let ll = try XCTUnwrap(m.lightLeft), lr = try XCTUnwrap(m.lightRight)
        XCTAssertGreaterThan(try XCTUnwrap(ambient.right), try XCTUnwrap(ambient.left), "the room is brighter on the right")
        XCTAssertGreaterThan(ll, lr * 1.25, "the light's own contribution is on the left")
        XCTAssertTrue(m.summary.text.hasPrefix("Measured, this light: camera-left"), m.summary.text)
    }

    func testBaselineOfAnotherSizeIsIgnored() throws {
        let img = try image("portrait_rembrandt")
        let ctx = Self.context(100, 100)
        let m = try FrameMeasurer.measure(frame: img, baseline: ctx.makeImage()!)
        XCTAssertTrue(m.face)
        XCTAssertNil(m.lightLeft)
    }

    // MARK: VG-02: a baseline that no longer matches the frame

    /// Same light, the subject leaned: frame and baseline differ only by motion. No light-only numbers.
    func testMotionOnlyPairGivesNoLightNumbers() throws {
        let img = try image("portrait_rembrandt")
        let w = img.width, h = img.height
        for shift in [0.02, 0.06, -0.06] {
            let ctx = Self.context(w, h)
            ctx.setFillColor(CGColor(gray: 0.15, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(img, in: CGRect(x: CGFloat(Double(w) * shift), y: 0, width: CGFloat(w), height: CGFloat(h)))
            let moved = ctx.makeImage()!
            let m = try FrameMeasurer.measure(frameData: Self.encode(moved), baselineData: Self.encode(img), job: nil)
            print("MEASURE motion-only pair, shift \(shift): \(Self.describe(m))")
            XCTAssertTrue(m.face, "shift \(shift)")
            XCTAssertNil(m.lightLeft, "shift \(shift): a motion-only pair must not give light-only numbers")
            XCTAssertNil(m.lightRight)
            XCTAssertFalse(m.summary.text.hasPrefix("Measured, this light"), m.summary.text)
        }
    }

    /// The pixels of `img` in linear light, rewritten by `f(x, linear)` and re-encoded as sRGB.
    static func relit(_ img: CGImage, _ f: (_ x: Int, _ w: Int, _ lin: Float) -> Float) -> CGImage {
        let w = img.width, h = img.height
        let ctx = context(w, h)
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = ctx.data!.bindMemory(to: UInt8.self, capacity: w * h * 4)
        let lut = LinearImage.decode
        for y in 0..<h {
            for x in 0..<w {
                for c in 0..<3 {
                    let i = (y * w + x) * 4 + c
                    let v = min(max(f(x, w, lut[Int(px[i])]), 0), 1)
                    let s = v <= 0.0031308 ? v * 12.92 : 1.055 * powf(v, 1 / 2.4) - 0.055
                    px[i] = UInt8((s * 255).rounded())
                }
            }
        }
        return ctx.makeImage()!
    }

    // MARK: Exposure drift: the camera brightens, no light changed

    /// The Rembrandt face is lit from camera-left by the room. The camera's exposure rises (auto exposure, or
    /// someone opened the iris) between the light-off baseline and the frame; no light is added. The difference
    /// is the room's own light scaled up, so it is brighter on the left just like the room. It must not be sent
    /// as this light's contribution: a fill planned on camera-right would be told it is on the wrong side.
    func testExposureRiseAloneGivesNoLightSide() throws {
        let base = try image("portrait_rembrandt")
        for gain: Float in [1.3, 1.6, 2.0] {
            let brighter = Self.relit(base) { _, _, v in v * gain }
            let m = try FrameMeasurer.measure(frameData: Self.encode(brighter), baselineData: Self.encode(base), job: nil)
            print("MEASURE exposure-only ×\(gain): \(Self.describe(m)) | \(m.summary.text)")
            XCTAssertTrue(m.face, "×\(gain)")
            XCTAssertNil(m.lightLeft, "×\(gain): an exposure rise is not this light")
            XCTAssertNil(m.lightRight, "×\(gain)")
            XCTAssertFalse(m.summary.text.hasPrefix("Measured, this light"), m.summary.text)
        }
    }

    /// A real light added on the side the room already lights (camera-left on the Rembrandt face), more
    /// lopsided than the room: still this light's numbers, still camera-left.
    func testGenuineLightOnTheRoomsBrightSideStillCounts() throws {
        let base = try image("portrait_rembrandt")
        let lit = Self.relit(base) { x, w, v in v + 0.15 * max(0, 1 - Float(x) / (Float(w) * 0.5)) }
        let m = try FrameMeasurer.measure(frameData: Self.encode(lit), baselineData: Self.encode(base), job: nil)
        print("MEASURE room-side light: \(Self.describe(m)) | \(m.summary.text)")
        let ll = try XCTUnwrap(m.lightLeft), lr = try XCTUnwrap(m.lightRight)
        XCTAssertGreaterThan(ll, lr * 1.25)
        XCTAssertTrue(m.summary.text.hasPrefix("Measured, this light: camera-left"), m.summary.text)
    }

    /// Exposure rose and a real light was added on the side the room does not favour: the light's side wins.
    func testExposureRisePlusLightOnTheOtherSideStillCounts() throws {
        let base = try image("portrait_rembrandt")
        let lit = Self.relit(base) { x, w, v in v * 1.3 + 0.4 * max(0, 1 - Float(w - 1 - x) / (Float(w) * 0.5)) }
        let m = try FrameMeasurer.measure(frameData: Self.encode(lit), baselineData: Self.encode(base), job: nil)
        print("MEASURE exposure ×1.3 + right light: \(Self.describe(m)) | \(m.summary.text)")
        XCTAssertNotNil(m.lightLeft)
        XCTAssertTrue(m.summary.text.hasPrefix("Measured, this light: camera-right"), m.summary.text)
    }

    /// Exposure rose and a weak fill was added on camera-right, its planned side. Frame minus baseline is still
    /// brighter on the left (the room, scaled up). That must not be sent as this light being on camera-left.
    func testExposureRisePlusWeakFillIsNotCalledTheOtherSide() throws {
        let base = try image("portrait_rembrandt")
        let lit = Self.relit(base) { x, w, v in v * 1.6 + 0.03 * max(0, 1 - Float(w - 1 - x) / (Float(w) * 0.8)) }
        let m = try FrameMeasurer.measure(frameData: Self.encode(lit), baselineData: Self.encode(base), job: nil)
        print("MEASURE exposure ×1.6 + weak right fill: \(Self.describe(m)) | \(m.summary.text)")
        XCTAssertFalse(m.summary.text.hasPrefix("Measured, this light: camera-left"), m.summary.text)
    }

    func testExposureRuleOnSyntheticPixels() {
        func img(_ cols: [Float]) -> LinearImage {
            var lum = [Float]()
            for _ in 0..<4 { lum += cols }
            return LinearImage(width: 4, height: 4, luminance: lum, maxCode: [UInt8](repeating: 10, count: 16))
        }
        let all = FaceBox(x: 0, y: 0, w: 1, h: 1)
        let base = img([0.4, 0.3, 0.1, 0.1]) // the room lights the left: 0.35 vs 0.1
        // Exposure ×1.5: light-only would read left 3.5×, the room's own ratio.
        XCTAssertNil(FrameMeasurer.measure(img([0.6, 0.45, 0.15, 0.15]), baseline: base, box: all).lightLeft)
        // A light on the left, more lopsided than the room (0.2 vs 0.01 = 20×): kept.
        let left = FrameMeasurer.measure(img([0.6, 0.5, 0.11, 0.11]), baseline: base, box: all)
        XCTAssertEqual(left.lightLeft ?? -1, 0.2, accuracy: 1e-4)
        XCTAssertEqual(left.lightRight ?? -1, 0.01, accuracy: 1e-4)
        // A light on the right, against the room: kept.
        XCTAssertNotNil(FrameMeasurer.measure(img([0.4, 0.3, 0.2, 0.2]), baseline: base, box: all).lightRight)
        // An even contribution names no side: sent as before (the server finds it inconclusive).
        XCTAssertNotNil(FrameMeasurer.measure(img([0.45, 0.35, 0.15, 0.15]), baseline: base, box: all).lightLeft)
        // A black baseline: its noise does not withhold a real light.
        let black = img([0.002, 0.001, 0.001, 0.001])
        XCTAssertNotNil(FrameMeasurer.measure(img([0.3, 0.3, 0.2, 0.2]), baseline: black, box: all).lightLeft)
    }

    func testBaselineConsistencyRuleOnSyntheticPixels() {
        func img(_ cols: [Float]) -> LinearImage {
            var lum = [Float]()
            for _ in 0..<4 { lum += cols }
            return LinearImage(width: 4, height: 4, luminance: lum, maxCode: [UInt8](repeating: 10, count: 16))
        }
        let all = FaceBox(x: 0, y: 0, w: 1, h: 1)
        let base = img([0.1, 0.2, 0.3, 0.4])
        // Light added on the left: only brighter.
        let lit = FrameMeasurer.measure(img([0.2, 0.3, 0.3, 0.4]), baseline: base, box: all)
        XCTAssertEqual(lit.lightLeft ?? -1, 0.1, accuracy: 1e-4)
        XCTAssertEqual(lit.lightRight ?? -1, 0, accuracy: 1e-4)
        // The same pixels moved one column: as much darker as brighter.
        XCTAssertNil(FrameMeasurer.measure(img([0.2, 0.3, 0.4, 0.1]), baseline: base, box: all).lightLeft)
        // Exposure dropped: darker everywhere.
        XCTAssertNil(FrameMeasurer.measure(img([0.08, 0.16, 0.24, 0.32]), baseline: base, box: all).lightLeft)
        // A little noise against a clear added light still counts (decrease 0.02 ≤ 0.25 × 0.2).
        XCTAssertNotNil(FrameMeasurer.measure(img([0.3, 0.3, 0.29, 0.39]), baseline: base, box: all).lightLeft)
    }

    // MARK: VG-05: more than one face

    func testChooseSubject() {
        let a = FaceBox(x: 0.1, y: 0.2, w: 0.2, h: 0.3), b = FaceBox(x: 0.6, y: 0.2, w: 0.25, h: 0.35)
        let small = FaceBox(x: 0.6, y: 0.1, w: 0.05, h: 0.07)
        XCTAssertEqual(FrameMeasurer.chooseSubject([], previous: nil), .none)
        XCTAssertEqual(FrameMeasurer.chooseSubject([b], previous: a), .face(b), "one face: that one, wherever it is")
        XCTAssertEqual(FrameMeasurer.chooseSubject([a, b], previous: nil), .ambiguous, "two faces of similar size, no subject yet")
        XCTAssertEqual(FrameMeasurer.chooseSubject([a, small], previous: nil), .face(a), "a clearly larger face is the subject")
        let leaned = FaceBox(x: 0.13, y: 0.2, w: 0.2, h: 0.3)
        XCTAssertEqual(FrameMeasurer.chooseSubject([b, leaned], previous: a), .face(leaned), "the larger face does not take over")
        XCTAssertEqual(FrameMeasurer.chooseSubject([b, FaceBox(x: 0.4, y: 0.6, w: 0.1, h: 0.1)], previous: a), .ambiguous, "subject gone, two strangers")
        let overlapping = FaceBox(x: 0.12, y: 0.22, w: 0.2, h: 0.3)
        XCTAssertEqual(FrameMeasurer.chooseSubject([leaned, overlapping], previous: a), .ambiguous, "two faces where the subject was")
    }

    /// Two real faces side by side, the non-subject drawn larger (closer to the camera).
    func testTwoFacesFollowTheSubjectNotTheLargest() throws {
        let subjectImg = try image("portrait_rembrandt"), other = try image("portrait_soft")
        let w = subjectImg.width, h = subjectImg.height
        let ctx = Self.context(w * 2, h)
        ctx.setFillColor(CGColor(gray: 0.2, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w * 2, height: h))
        ctx.draw(subjectImg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let scale = 1.4 * Double(h) / Double(other.height)
        let ow = Double(other.width) * scale, oh = Double(other.height) * scale
        ctx.saveGState()
        ctx.clip(to: CGRect(x: w, y: 0, width: w, height: h))
        ctx.draw(other, in: CGRect(x: Double(w) + (Double(w) - ow) / 2, y: (Double(h) - oh) / 2, width: ow, height: oh))
        ctx.restoreGState()
        let both = ctx.makeImage()!

        let faces = try FrameMeasurer.detect(in: both, job: nil)
        print("MEASURE two faces: \(faces)")
        XCTAssertGreaterThanOrEqual(faces.count, 2, "both faces found")
        let left = try XCTUnwrap(faces.min { $0.x < $1.x }), right = try XCTUnwrap(faces.max { $0.x < $1.x })
        XCTAssertGreaterThan(right.w * right.h, left.w * left.h, "the other person is the larger face")
        let largest = try XCTUnwrap(FrameMeasurer.largestFace(in: both))
        XCTAssertGreaterThan(largest.x + largest.w / 2, 0.5, "largest-face selection would pick the other person")

        let followed = try FrameMeasurer.measure(frame: both, baseline: nil, subject: left)
        let fb = try XCTUnwrap(followed.faceBox)
        XCTAssertLessThan(fb.x + fb.w / 2, 0.5, "follows the subject on the left: \(fb)")
        let alone = try FrameMeasurer.measure(frame: subjectImg, baseline: nil)
        assertClose(followed.left, alone.left, rel: 0.15, abs: 0.01, "same subject, same numbers (left)")
        assertClose(followed.right, alone.right, rel: 0.15, abs: 0.01, "same subject, same numbers (right)")
    }

    func testTwoSimilarFacesWithoutASubjectAreNotMeasured() async throws {
        let img = try image("portrait_rembrandt")
        let w = img.width, h = img.height
        let ctx = Self.context(w * 2, h)
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(Self.mirrored(img), in: CGRect(x: w, y: 0, width: w, height: h))
        let both = ctx.makeImage()!
        XCTAssertThrowsError(try FrameMeasurer.measure(frame: both, baseline: nil)) { error in
            XCTAssertEqual(error as? FrameMeasureError, .ambiguousSubject)
        }
        let outcome = await FrameMeasurer(budget: .seconds(5)).measure(frame: try Self.encode(both), baseline: nil)
        XCTAssertEqual(outcome, .skipped(FrameMeasureError.ambiguousSubject.localizedDescription), "the tick goes out without `measured`")
    }

    // MARK: Pixel maths on synthetic data

    func testHalvesLinearLuminanceAndClipping() {
        // 4×4: left two columns code 255 (clipped, linear 1.0), right two code 128 (linear ≈ 0.2158).
        let w = 4, h = 4
        var lum = [Float](), mx = [UInt8]()
        for _ in 0..<h {
            for x in 0..<w {
                let code: UInt8 = x < 2 ? 255 : 128
                lum.append(LinearImage.decode[Int(code)])
                mx.append(code)
            }
        }
        let img = LinearImage(width: w, height: h, luminance: lum, maxCode: mx)
        let m = FrameMeasurer.measure(img, baseline: nil, box: FaceBox(x: 0, y: 0, w: 1, h: 1))
        XCTAssertEqual(m.left!, 1, accuracy: 1e-4)
        XCTAssertEqual(m.right!, 0.2158, accuracy: 1e-3)
        XCTAssertEqual(m.clipped!, 0.5, accuracy: 1e-9)
        XCTAssertEqual(m.top!, m.bottom!, accuracy: 1e-9)
        // Top rows brighter → top > bottom (rows are stored top first).
        var lum2 = [Float](repeating: 0.05, count: 16)
        for i in 0..<8 { lum2[i] = 0.5 }
        let m2 = FrameMeasurer.measure(LinearImage(width: 4, height: 4, luminance: lum2, maxCode: [UInt8](repeating: 10, count: 16)),
                                       baseline: nil, box: FaceBox(x: 0, y: 0, w: 1, h: 1))
        XCTAssertGreaterThan(m2.top!, m2.bottom!)
        XCTAssertEqual(m2.clipped, 0)
    }

    func testSummaryLines() {
        XCTAssertEqual(FrameMeasure(face: true, left: 0.26, right: 0.1).summary.text, "Measured: camera-left side 2.6× brighter")
        XCTAssertEqual(FrameMeasure(face: true, left: 0.1, right: 0.11).summary.text, "Measured: even, 1.1×")
        XCTAssertEqual(FrameMeasure(face: true, left: 0.01, right: 0.2, lightLeft: 0.01, lightRight: 0.05).summary.text,
                       "Measured, this light: camera-right 5.0× brighter")
        XCTAssertEqual(FrameMeasure(face: true, left: 0.3, right: 0).summary.text, "Measured: camera-left side over 10× brighter")
        XCTAssertEqual(FrameMeasure(face: true, left: 0.01, right: 0.005).summary.text, "Measured: too dark to compare sides")
        XCTAssertEqual(FrameMeasure(face: true, left: 0.3, right: 0.1, clipped: 0.12).summary.clipWarning, "12 % of the face is clipped")
        XCTAssertNil(FrameMeasure(face: true, left: 0.3, right: 0.1, clipped: 0.05).summary.clipWarning)
        XCTAssertEqual(FrameMeasure.noFace.summary.text, "No face in frame")
    }

    // MARK: Off-thread, bounded, cancellable

    func testAsyncMeasureTimesEachFrame() async throws {
        let measurer = FrameMeasurer(budget: .seconds(5))
        // Warm Vision up once (its first request loads the model) so the times below are per-frame costs.
        let t0 = Date()
        _ = try FrameMeasurer.largestFace(in: image("portrait_soft"))
        print(String(format: "MEASURE-TIME first (cold) face detection: %.1f ms", Date().timeIntervalSince(t0) * 1000))
        for name in Self.portraits {
            let data = try jpeg(name)
            var times: [Double] = []
            for _ in 0..<5 {
                guard case let .measured(m, ms) = await measurer.measure(frame: data, baseline: data) else {
                    return XCTFail("\(name) not measured")
                }
                XCTAssertTrue(m.face)
                XCTAssertEqual(m.lightLeft ?? -1, 0, accuracy: 1e-9, "frame minus itself is zero")
                times.append(ms)
            }
            let img = try image(name)
            let t0 = Date()
            _ = try FrameMeasurer.largestFace(in: img)
            let visionMs = Date().timeIntervalSince(t0) * 1000
            print(String(format: "MEASURE-TIME %@ face detection alone (2 passes): %.1f ms", name, visionMs))
            print("MEASURE-TIME \(name): \(times.map { String(format: "%.1f", $0) }.joined(separator: ", ")) ms (with baseline)")
        }
    }

    func testOverBudgetIsSkippedNotWaitedFor() async throws {
        let data = try jpeg("portrait_rembrandt")
        let start = Date()
        let outcome = await FrameMeasurer(budget: .milliseconds(1)).measure(frame: data, baseline: data)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.25)
        guard case let .skipped(why) = outcome else { return XCTFail("expected a skip, got \(outcome)") }
        XCTAssertTrue(why.contains("longer than"), why)
        // While the timed-out job still runs, the next frame is skipped at once instead of waiting.
        let t1 = Date()
        let busy = await FrameMeasurer(budget: .seconds(5)).measure(frame: data, baseline: nil)
        if case let .skipped(why) = busy {
            XCTAssertEqual(why, "still busy with an earlier frame")
            XCTAssertLessThan(Date().timeIntervalSince(t1), 0.05)
        }
        // Once the queue drains, frames measure normally.
        var next = MeasureOutcome.skipped("")
        for _ in 0..<50 {
            next = await FrameMeasurer(budget: .seconds(5)).measure(frame: data, baseline: nil)
            if next.measure != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(next.measure)
    }

    func testCancellingTheTaskEndsTheMeasurement() async throws {
        let data = try jpeg("portrait_rembrandt")
        let task = Task { await FrameMeasurer(budget: .seconds(5)).measure(frame: data, baseline: data) }
        task.cancel()
        let outcome = await task.value
        if case .measured = outcome { return } // finished before the cancel landed: allowed
        XCTAssertEqual(outcome, .skipped("cancelled"))
    }

    func testUnreadableFrameIsSkipped() async {
        let outcome = await FrameMeasurer().measure(frame: Data([0xFF, 0xD8, 0x00]), baseline: nil)
        XCTAssertEqual(outcome, .skipped(FrameMeasureError.unreadable.localizedDescription))
    }

    // MARK: Wire format

    func testGuideRequestCarriesMeasured() throws {
        let m = FrameMeasure(face: true, left: 0.2, right: 0.1, top: 0.15, bottom: 0.14, clipped: 0,
                             faceBox: FaceBox(x: 0.3, y: 0.2, w: 0.25, h: 0.4))
        let r = GuideRequest(step: .position, lightId: "K", frame: Data([1]), measured: m, lightStates: [])
        let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) as! [String: Any]
        let mo = try XCTUnwrap(obj["measured"] as? [String: Any])
        XCTAssertEqual(mo["face"] as? Bool, true)
        XCTAssertEqual(mo["left"] as? Double, 0.2)
        XCTAssertNil(mo["lightLeft"], "omitted without a baseline")
        XCTAssertEqual((mo["faceBox"] as? [String: Any])?["y"] as? Double, 0.2)
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(GuideRequest(step: .balance, frame: Data([1]), lightStates: []))) as! [String: Any]
        XCTAssertNil(plain["measured"])
        XCTAssertEqual(try JSONDecoder().decode(FrameMeasure.self, from: JSONEncoder().encode(m)), m)
    }
}
