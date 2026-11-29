import CoreGraphics
import CoreML
import Foundation
import ImageIO
import Vision

// Measures the guide frame on the phone (contract `FrameMeasure`, "Measured side"): vision models
// can't tell camera-left from camera-right on a softly lit face, so the app finds the face and sends
// the brightness of each half as numbers the server treats as fact.

/// What one measurement attempt produced.
public enum MeasureOutcome: Sendable, Equatable {
    /// `ms`: wall time spent measuring.
    case measured(FrameMeasure, ms: Double)
    /// Not measured this tick (too slow, cancelled, unreadable); the tick goes out without `measured`.
    case skipped(String)

    public var measure: FrameMeasure? {
        if case let .measured(m, _) = self { return m }
        return nil
    }
}

/// Injected into the guide engine: the guide frame and (position step) the baseline, both as sent, and the
/// face box of the subject measured on an earlier tick (nil until there is one), so the same person is followed.
public typealias GuideMeasure = @Sendable (_ frame: Data, _ baseline: Data?, _ subject: FaceBox?) async -> MeasureOutcome

public enum FrameMeasureError: Error, Equatable, LocalizedError {
    case unreadable
    case cancelled
    /// Several faces and none of them is clearly the subject: nothing is measured, so nothing is forced.
    case ambiguousSubject

    public var errorDescription: String? {
        switch self {
        case .unreadable: return "The frame couldn't be read for measuring."
        case .cancelled: return "Measuring was cancelled."
        case .ambiguousSubject: return "More than one face in frame; not sure which is the subject."
        }
    }
}

/// Luminance of an image, linear light (sRGB decoded, Rec. 709 weights), one Float per pixel, rows top first,
/// plus the brightest channel's 8-bit code value (for clipping).
public struct LinearImage: Sendable {
    public let width: Int
    public let height: Int
    public let luminance: [Float]
    public let maxCode: [UInt8]

    public init(width: Int, height: Int, luminance: [Float], maxCode: [UInt8]) {
        precondition(luminance.count == width * height && maxCode.count == width * height)
        self.width = width
        self.height = height
        self.luminance = luminance
        self.maxCode = maxCode
    }

    /// Pixel columns x0..<x1 and rows y0..<y1 covered by a top-left-origin box.
    static func pixelBounds(_ box: FaceBox, width: Int, height: Int) -> (Int, Int, Int, Int) {
        let W = Double(width), H = Double(height)
        return (max(0, Int((box.x * W).rounded(.down))), min(width, Int(((box.x + box.w) * W).rounded(.up))),
                max(0, Int((box.y * H).rounded(.down))), min(height, Int(((box.y + box.h) * H).rounded(.up))))
    }

    static let decode: [Float] = (0..<256).map { v in
        let c = Float(v) / 255
        return c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
    }

    /// Renders the image into 8-bit sRGB (colour-managed by CoreGraphics) and converts; with `only`, just the
    /// pixels inside that box (top-left origin) are converted and the rest stay 0.
    public init(_ image: CGImage, only box: FaceBox? = nil) throws {
        let w = image.width, h = image.height
        guard w > 0, h > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw FrameMeasureError.unreadable
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let raw = ctx.data else { throw FrameMeasureError.unreadable }
        // A bitmap context's memory is top row first.
        let px = raw.bindMemory(to: UInt8.self, capacity: w * h * 4)
        let lut = Self.decode
        var lum = [Float](repeating: 0, count: w * h)
        var mx = [UInt8](repeating: 0, count: w * h)
        let (x0, x1, y0, y1) = box.map { Self.pixelBounds($0, width: w, height: h) } ?? (0, w, 0, h)
        for y in y0..<max(y0, y1) {
            for x in x0..<max(x0, x1) {
                let i = y * w + x
                let r = px[i * 4], g = px[i * 4 + 1], b = px[i * 4 + 2]
                lum[i] = 0.2126 * lut[Int(r)] + 0.7152 * lut[Int(g)] + 0.0722 * lut[Int(b)]
                mx[i] = max(r, max(g, b))
            }
        }
        self.init(width: w, height: h, luminance: lum, maxCode: mx)
    }
}

/// A thread-safe counter.
final class OSAllocatedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.withLock { n } }
    func add(_ d: Int) { lock.withLock { n += d } }
}

/// Holds one measurement's continuation and Vision request so a timeout or task cancellation can end it.
final class MeasureJob: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<MeasureOutcome, Never>?
    private var finished = false
    private var cancelled = false
    private var requests: [VNRequest] = []

    var isCancelled: Bool { lock.withLock { cancelled } }

    func install(_ c: CheckedContinuation<MeasureOutcome, Never>) {
        lock.lock()
        if cancelled {
            finished = true
            lock.unlock()
            c.resume(returning: .skipped("cancelled"))
            return
        }
        continuation = c
        lock.unlock()
    }

    /// Resumes the waiting caller once; later calls are ignored.
    @discardableResult
    func finish(_ outcome: MeasureOutcome) -> Bool {
        lock.lock()
        guard !finished, let c = continuation else {
            lock.unlock()
            return false
        }
        finished = true
        continuation = nil
        lock.unlock()
        c.resume(returning: outcome)
        return true
    }

    /// Returns false when the job was already cancelled (don't start the request).
    func attach(_ r: VNRequest) -> Bool {
        lock.withLock {
            guard !cancelled else { return false }
            requests.append(r)
            return true
        }
    }

    func detach(_ r: VNRequest) { lock.withLock { requests.removeAll { $0 === r } } }

    func cancel(_ why: String) {
        let live: [VNRequest] = lock.withLock {
            cancelled = true
            return requests
        }
        for r in live { r.cancel() }
        finish(.skipped(why))
    }
}

public struct FrameMeasurer: Sendable {
    /// A measurement slower than this is dropped so the tick isn't delayed.
    public var budget: Duration

    public init(budget: Duration = .milliseconds(300)) {
        self.budget = budget
    }

    /// One worker at a time; a slow leftover job makes the next one time out instead of piling up.
    private static let queue = DispatchQueue(label: "gaffer.measure", qos: .userInitiated)

    /// Jobs submitted to `queue` and not yet finished there (a timed-out job keeps running until Vision returns).
    private static let inFlight = OSAllocatedCounter()

    /// Off the calling thread, bounded by `budget`, cancellable (cancels the Vision request). While an earlier,
    /// timed-out frame still occupies the detector (Vision's first load can take long), skips at once.
    public func measure(frame: Data, baseline: Data?, subject: FaceBox? = nil) async -> MeasureOutcome {
        guard Self.inFlight.value == 0 else { return .skipped("still busy with an earlier frame") }
        let job = MeasureJob()
        let budget = self.budget
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<MeasureOutcome, Never>) in
                job.install(c)
                Self.inFlight.add(1)
                Self.queue.async {
                    defer { Self.inFlight.add(-1) }
                    guard !job.isCancelled else { return }
                    let start = DispatchTime.now().uptimeNanoseconds
                    do {
                        let m = try Self.measure(frameData: frame, baselineData: baseline, subject: subject, job: job)
                        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                        job.finish(.measured(m, ms: (ms * 10).rounded() / 10))
                    } catch FrameMeasureError.cancelled {
                        job.finish(.skipped("cancelled"))
                    } catch {
                        job.finish(.skipped(error.localizedDescription))
                    }
                }
                let ms = Int(budget.components.seconds * 1000) + Int(budget.components.attoseconds / 1_000_000_000_000_000)
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(ms)) {
                    job.cancel("took longer than \(ms) ms")
                }
            }
        } onCancel: {
            job.cancel("cancelled")
        }
    }

    /// Loads Vision's face model ahead of the first tick (its first request is several times slower than the
    /// rest, enough to miss the budget). Fire and forget, on the measuring queue.
    public static func warmUp() {
        queue.async {
            guard let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let img = ctx.makeImage() else { return }
            do {
                _ = try detect(in: img, job: nil)
            } catch {
                // Only a warm-up: the real measurement reports its own failures.
                print("Gaffer: face detector warm-up failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Synchronous core (also used by the tests)

    static func measure(frameData: Data, baselineData: Data?, subject: FaceBox? = nil, job: MeasureJob?) throws -> FrameMeasure {
        let frame = try image(frameData)
        let baseline = try baselineData.map(image)
        return try measure(frame: frame, baseline: baseline, subject: subject, job: job)
    }

    public static func image(_ data: Data) throws -> CGImage {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw FrameMeasureError.unreadable }
        return img
    }

    /// Finds the subject in `frame` (see `chooseSubject`) and measures it (and `baseline` through the same box).
    /// Throws `ambiguousSubject` when several faces could be the subject.
    public static func measure(frame: CGImage, baseline: CGImage?, subject: FaceBox? = nil) throws -> FrameMeasure {
        try measure(frame: frame, baseline: baseline, subject: subject, job: nil)
    }

    static func measure(frame: CGImage, baseline: CGImage?, subject: FaceBox?, job: MeasureJob?) throws -> FrameMeasure {
        guard let box = try subjectFace(in: frame, previous: subject, job: job) else { return .noFace }
        if job?.isCancelled == true { throw FrameMeasureError.cancelled }
        let lit = try LinearImage(frame, only: box)
        var base: LinearImage?
        if let baseline, baseline.width == frame.width, baseline.height == frame.height {
            if job?.isCancelled == true { throw FrameMeasureError.cancelled }
            // The baseline was taken earlier: if the face it shows is somewhere else now (he leaned, the shot was
            // reframed), the same pixels are no longer the same skin and the difference is not this light. A dark
            // baseline may show no face at all; the pixel check in `measure(_:baseline:box:)` covers that case.
            let then = try detect(in: baseline, job: job)
            if then.isEmpty || then.contains(where: { overlap($0, box) >= baselineOverlap }) {
                base = try LinearImage(baseline, only: box)
            }
        }
        return measure(lit, baseline: base, box: box)
    }

    /// The baseline's face must overlap the frame's this much (IoU) for the light-only numbers to be sent.
    public static let baselineOverlap = 0.5
    /// Over the face, the frame may be darker than the baseline by at most this share of how much brighter it
    /// is. Adding a light only brightens; a moved subject or an exposure drop darkens about as much as it
    /// brightens. A guess, to tune on real footage.
    public static let baselineDecrease = 0.25
    /// An exposure rise brightens every pixel by the same factor, so frame minus baseline is the baseline
    /// scaled: it favours whichever side the room already lit, by the room's own ratio, and the decrease check
    /// can't see it. A side the light-only numbers name must favour that side at least this many times more
    /// than the baseline does, or they are not sent. A light on the side the room already favours, and no
    /// more lopsided than the room, is withheld too: the model judges it, nothing is forced.
    public static let baselineSideMargin = 1.25
    /// Baseline half means below this (about sRGB code 10) count as this much in that comparison, so a black
    /// baseline's noise doesn't decide it.
    public static let baselineBlack = 0.003
    /// A face overlapping the previous tick's subject this much (IoU) is taken to be the same person.
    public static let followOverlap = 0.3
    /// With no previous subject, a second face at least this share of the largest one's area makes it unclear.
    public static let rivalArea = 0.5

    public enum SubjectChoice: Sendable, Equatable {
        case none
        case face(FaceBox)
        case ambiguous
    }

    /// Which detected face is the subject. One face: that one. Several: the one that overlaps the previous
    /// subject (and only it); with no previous subject, the largest when it is clearly larger than the rest.
    /// Otherwise ambiguous: a person stepping closer to the camera must not take over the readings.
    public static func chooseSubject(_ faces: [FaceBox], previous: FaceBox?) -> SubjectChoice {
        guard let first = faces.first else { return .none }
        if faces.count == 1 { return .face(first) }
        if let previous {
            let ranked = faces.map { ($0, overlap($0, previous)) }.sorted { $0.1 > $1.1 }
            return ranked[0].1 >= followOverlap && ranked[1].1 < followOverlap ? .face(ranked[0].0) : .ambiguous
        }
        let bySize = faces.sorted { $0.w * $0.h > $1.w * $1.h }
        return bySize[1].w * bySize[1].h < rivalArea * bySize[0].w * bySize[0].h ? .face(bySize[0]) : .ambiguous
    }

    /// The largest face, as a top-left-origin box (nil when there is none).
    ///
    /// The detector is not mirror-symmetric: on a face turned to one side its box leans toward the nose,
    /// so a portrait and its mirror image would be split at different places (measured on a 3/4 profile:
    /// 2.2× one way, 1.1× the other). So the face is found in the frame AND in its mirror image, and the
    /// two boxes are averaged; the split then no longer depends on which way the face is turned.
    public static func largestFace(in image: CGImage) throws -> FaceBox? {
        try largestFace(in: image, job: nil)
    }

    static func largestFace(in image: CGImage, job: MeasureJob?) throws -> FaceBox? {
        try face(in: image, job: job) { faces in faces.max { $0.w * $0.h < $1.w * $1.h } }
    }

    /// The subject (`chooseSubject`), mirror-averaged like `largestFace`; throws `ambiguousSubject`.
    static func subjectFace(in image: CGImage, previous: FaceBox?, job: MeasureJob?) throws -> FaceBox? {
        try face(in: image, job: job) { faces in
            switch chooseSubject(faces, previous: previous) {
            case .none: return nil
            case let .face(b): return b
            case .ambiguous: throw FrameMeasureError.ambiguousSubject
            }
        }
    }

    static func face(in image: CGImage, job: MeasureJob?, pick: ([FaceBox]) throws -> FaceBox?) throws -> FaceBox? {
        // Both detections run on the same canonical 8-bit sRGB pixels (the frame's own decode can differ in
        // format from a redrawn copy, and the detector notices), so a mirrored frame sees the same two images.
        guard let canonical = redraw(image, mirrored: false), let flipped = redraw(image, mirrored: true) else {
            throw FrameMeasureError.unreadable
        }
        guard let box = try pick(try detect(in: canonical, job: job)) else { return nil }
        if job?.isCancelled == true { throw FrameMeasureError.cancelled }
        let others = try detect(in: flipped, job: job).map { b in FaceBox(x: 1 - b.x - b.w, y: b.y, w: b.w, h: b.h) }
        guard let twin = others.max(by: { overlap($0, box) < overlap($1, box) }), overlap(twin, box) >= 0.3 else { return box }
        return FaceBox(x: (box.x + twin.x) / 2, y: (box.y + twin.y) / 2, w: (box.w + twin.w) / 2, h: (box.h + twin.h) / 2)
    }

    /// Every face Vision finds, top-left-origin boxes.
    static func detect(in image: CGImage, job: MeasureJob?) throws -> [FaceBox] {
        let request = VNDetectFaceRectanglesRequest()
        #if targetEnvironment(simulator)
        // The Simulator has no Neural Engine/GPU inference context for Vision ("Could not create inference
        // context"): run the detector on the CPU there. Devices keep Vision's default.
        if let cpu = try? request.supportedComputeStageDevices[.main]?.first(where: {
            if case .cpu = $0 { return true }
            return false
        }) {
            request.setComputeDevice(cpu, for: .main)
        }
        #endif
        if let job, !job.attach(request) { throw FrameMeasureError.cancelled }
        defer { job?.detach(request) }
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            if job?.isCancelled == true { throw FrameMeasureError.cancelled }
            throw error
        }
        return (request.results ?? []).map { topLeftBox(fromVision: $0.boundingBox) }
    }

    /// Intersection over union.
    static func overlap(_ a: FaceBox, _ b: FaceBox) -> Double {
        let w = max(0, min(a.x + a.w, b.x + b.w) - max(a.x, b.x))
        let h = max(0, min(a.y + a.h, b.y + b.h) - max(a.y, b.y))
        let inter = w * h
        let union = a.w * a.h + b.w * b.h - inter
        return union > 0 ? inter / union : 0
    }

    static func redraw(_ image: CGImage, mirrored: Bool) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        if mirrored {
            ctx.translateBy(x: CGFloat(image.width), y: 0)
            ctx.scaleBy(x: -1, y: 1)
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    /// Vision's normalised boxes have a bottom-left origin; the contract's is top-left. Clamped to the frame.
    public static func topLeftBox(fromVision r: CGRect) -> FaceBox {
        let x0 = min(max(Double(r.minX), 0), 1), x1 = min(max(Double(r.maxX), 0), 1)
        let y0 = min(max(Double(r.minY), 0), 1), y1 = min(max(Double(r.maxY), 0), 1)
        return FaceBox(x: x0, y: 1 - y1, w: x1 - x0, h: y1 - y0)
    }

    /// Means over the halves of `box` (top-left origin). A pixel whose centre sits exactly on the split
    /// belongs to neither half, so a mirrored image gives exactly swapped numbers.
    public static func measure(_ lit: LinearImage, baseline: LinearImage?, box: FaceBox) -> FrameMeasure {
        let W = Double(lit.width), H = Double(lit.height)
        let (x0, x1, y0, y1) = LinearImage.pixelBounds(box, width: lit.width, height: lit.height)
        guard x1 > x0, y1 > y0 else { return .noFace }
        let midX = (box.x + box.w / 2) * W, midY = (box.y + box.h / 2) * H
        let baseLum = baseline.flatMap { $0.width == lit.width && $0.height == lit.height ? $0.luminance : nil }
        let useBase = baseLum != nil

        var sum = [Double](repeating: 0, count: 4) // left, right, top, bottom
        var lightSum = [Double](repeating: 0, count: 4)
        var baseSum = [Double](repeating: 0, count: 2) // left, right
        var count = [Int](repeating: 0, count: 4)
        var total = 0, clipped = 0
        var increase = 0.0, decrease = 0.0
        for y in y0..<y1 {
            let cy = Double(y) + 0.5
            let vert = cy < midY ? 2 : (cy > midY ? 3 : -1)
            for x in x0..<x1 {
                let i = y * lit.width + x
                let v = Double(lit.luminance[i])
                let b = baseLum.map { Double($0[i]) } ?? 0
                let diff = baseLum == nil ? 0 : v - b
                let d = max(0, diff)
                increase += d
                decrease += max(0, -diff)
                total += 1
                if lit.maxCode[i] >= 250 { clipped += 1 } // 250/255 = 98 % signal
                let cx = Double(x) + 0.5
                let horiz = cx < midX ? 0 : (cx > midX ? 1 : -1)
                if horiz >= 0 {
                    sum[horiz] += v
                    lightSum[horiz] += d
                    baseSum[horiz] += b
                    count[horiz] += 1
                }
                if vert >= 0 {
                    sum[vert] += v
                    lightSum[vert] += d
                    count[vert] += 1
                }
            }
        }
        func mean(_ s: [Double], _ k: Int) -> Double? { count[k] > 0 ? round4(s[k] / Double(count[k])) : nil }
        var m = FrameMeasure(face: true, left: mean(sum, 0), right: mean(sum, 1), top: mean(sum, 2), bottom: mean(sum, 3),
                             clipped: total > 0 ? round4(Double(clipped) / Double(total)) : nil,
                             faceBox: FaceBox(x: round4(box.x), y: round4(box.y), w: round4(box.w), h: round4(box.h)))
        // Only a pair that looks like "same picture plus light" gives the light's own numbers (see `baselineDecrease`).
        if useBase, decrease <= baselineDecrease * increase,
           !looksLikeExposure(light: (mean(lightSum, 0), mean(lightSum, 1)), base: (mean(baseSum, 0), mean(baseSum, 1))) {
            m.lightLeft = mean(lightSum, 0)
            m.lightRight = mean(lightSum, 1)
            m.lightTop = mean(lightSum, 2)
            m.lightBottom = mean(lightSum, 3)
        }
        return m
    }

    /// True when the light-only halves would name a side (by the server's rule) that the baseline already
    /// favours nearly as much: an exposure rise alone explains them (see `baselineSideMargin`).
    static func looksLikeExposure(light: (Double?, Double?), base: (Double?, Double?)) -> Bool {
        guard let l = light.0, let r = light.1, let bl0 = base.0, let br0 = base.1 else { return false }
        let hi = max(l, r), lo = min(l, r)
        guard hi >= FrameMeasure.conclusiveFloor, hi >= FrameMeasure.conclusiveRatio * lo else { return false }
        let bl = max(bl0, baselineBlack), br = max(br0, baselineBlack)
        // Brighter on the left: l/r must be at least the margin times bl/br (cross-multiplied, so r may be 0).
        return l >= r ? l * br < baselineSideMargin * r * bl : r * bl < baselineSideMargin * l * br
    }

    static func round4(_ v: Double) -> Double { (v * 10000).rounded() / 10000 }
}

// MARK: The line on screen

public struct MeasureSummary: Sendable, Equatable {
    /// "Measured: camera-left side 2.6× brighter", "Measured: even, 1.1×", "No face in frame".
    public var text: String
    /// "12 % of the face is clipped" when `clipped` > 0.05.
    public var clipWarning: String?
}

extension FrameMeasure {
    /// Same rule as the server's: conclusive at ≥ 1.25× and ≥ 0.02 on the brighter half.
    public static let conclusiveRatio = 1.25
    public static let conclusiveFloor = 0.02

    /// The pair the server uses: the light's own contribution when present, else the frame.
    public var sides: (left: Double, right: Double, isLightOnly: Bool)? {
        if let l = lightLeft, let r = lightRight { return (l, r, true) }
        if let l = left, let r = right { return (l, r, false) }
        return nil
    }

    public var summary: MeasureSummary {
        guard face, let s = sides else { return MeasureSummary(text: "No face in frame") }
        let warning = (clipped ?? 0) > 0.05 ? "\(Int(((clipped ?? 0) * 100).rounded())) % of the face is clipped" : nil
        let what = s.isLightOnly ? "Measured, this light" : "Measured"
        let hi = max(s.left, s.right), lo = min(s.left, s.right)
        guard hi >= Self.conclusiveFloor else { return MeasureSummary(text: "\(what): too dark to compare sides", clipWarning: warning) }
        let ratio = lo > 0 ? hi / lo : .infinity
        let ratioText = ratio >= 10 ? "over 10×" : String(format: "%.1f×", ratio)
        if ratio >= Self.conclusiveRatio {
            let side = s.left > s.right ? "camera-left" : "camera-right"
            // "side" only when there's room: the light-only label is longer.
            let sideWord = s.isLightOnly ? side : "\(side) side"
            return MeasureSummary(text: "\(what): \(sideWord) \(ratioText) brighter", clipWarning: warning)
        }
        return MeasureSummary(text: "\(what): even, \(ratioText)", clipWarning: warning)
    }
}
