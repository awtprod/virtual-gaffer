import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// AVCC H.264 → CVPixelBuffer (BGRA) with VideoToolbox. Not thread-safe: call from one queue.
/// The output handler may run on a VideoToolbox thread; `onFrame` must be thread-safe.
public final class H264Decoder: @unchecked Sendable {
    public enum Result: Equatable, Sendable {
        case submitted
        /// Waiting for a keyframe after a configuration change or an error.
        case skipped
        case failed(String)
    }

    /// Decoded frames in display order (with B-frames VideoToolbox reorders).
    public var onFrame: (@Sendable (CVPixelBuffer, CMTime) -> Void)?

    public private(set) var config: AVCDecoderConfig?
    public private(set) var formatDescription: CMVideoFormatDescription?
    public private(set) var needKeyframe = true
    private var session: VTDecompressionSession?
    private let counters = Counters()

    struct Decoded: @unchecked Sendable {
        var image: CVPixelBuffer
        var pts: CMTime
    }

    final class Counters: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = ReorderBuffer<Decoded>()
        /// Adds a frame; returns frames now due, in presentation order.
        func reorder(_ d: Decoded) -> [Decoded] { lock.lock(); defer { lock.unlock() }; return buffer.push(d, pts: d.pts.seconds) }
        func flushReorder() -> [Decoded] { lock.lock(); defer { lock.unlock() }; return buffer.flush() }
        func resetReorder() { lock.lock(); buffer.reset(); lock.unlock() }
        var reorderDepth: Int { lock.lock(); defer { lock.unlock() }; return buffer.depth }
        private var _decoded = 0
        private var _errors = 0
        private var _needKey = false
        func decoded() { lock.lock(); _decoded += 1; lock.unlock() }
        func error() { lock.lock(); _errors += 1; _needKey = true; lock.unlock() }
        var snapshot: (decoded: Int, errors: Int) { lock.lock(); defer { lock.unlock() }; return (_decoded, _errors) }
        /// True once after an asynchronous decode error.
        func takeNeedKey() -> Bool { lock.lock(); defer { _needKey = false; lock.unlock() }; return _needKey }
    }

    public init() {}

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    public var framesDecoded: Int { counters.snapshot.decoded }
    public var decodeErrors: Int { counters.snapshot.errors }

    public var dimensions: (width: Int, height: Int)? {
        guard let f = formatDescription else { return nil }
        let d = CMVideoFormatDescriptionGetDimensions(f)
        return (Int(d.width), Int(d.height))
    }

    /// A new AVC sequence header. Keeps the session when the decoder can take the new format.
    public func configure(_ c: AVCDecoderConfig) throws {
        let fmt = try Self.formatDescription(for: c)
        config = c
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: fmt) {
            formatDescription = fmt
            return
        }
        invalidate()
        formatDescription = fmt
        needKeyframe = true
    }

    public static func formatDescription(for c: AVCDecoderConfig) throws -> CMVideoFormatDescription {
        let sets = c.sps + c.pps
        guard !c.sps.isEmpty, !c.pps.isEmpty, sets.allSatisfy({ !$0.isEmpty }) else { throw RTMPError.invalid("empty SPS/PPS") }
        let storage: [UnsafeMutablePointer<UInt8>] = sets.map { s in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: s.count)
            p.initialize(from: s, count: s.count)
            return p
        }
        defer { for (p, s) in zip(storage, sets) { p.deinitialize(count: s.count); p.deallocate() } }
        let pointers = storage.map { UnsafePointer($0) }
        let sizes = sets.map(\.count)
        var fmt: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: kCFAllocatorDefault, parameterSetCount: sets.count, parameterSetPointers: pointers,
            parameterSetSizes: sizes, nalUnitHeaderLength: Int32(c.naluLengthSize), formatDescriptionOut: &fmt)
        guard status == noErr, let fmt else { throw RTMPError.invalid("SPS/PPS rejected by the decoder (\(status))") }
        return fmt
    }

    /// One AVCC access unit. `dts` and `compositionTime` in ms.
    @discardableResult
    public func decode(keyframe: Bool, dts: UInt32, compositionTime: Int32, data: [UInt8]) -> Result {
        if counters.takeNeedKey() { needKeyframe = true }
        guard let fmt = formatDescription, let config else { return .skipped }
        if needKeyframe && !keyframe { return .skipped }
        do {
            _ = try FLVVideoPacket.validateAVCC(data, lengthSize: config.naluLengthSize)
        } catch {
            counters.error()
            needKeyframe = true
            return .failed("bad frame: \((error as? RTMPError)?.errorDescription ?? "\(error)")")
        }
        if session == nil {
            do {
                session = try makeSession(fmt)
            } catch {
                counters.error()
                return .failed("decoder: \(error)")
            }
        }
        guard let session else { return .skipped }
        guard let sample = Self.sampleBuffer(data, format: fmt, dts: dts, cts: compositionTime) else {
            counters.error()
            needKeyframe = true
            return .failed("couldn't wrap the frame")
        }
        let counters = self.counters
        let onFrame = self.onFrame
        var info = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [._EnableTemporalProcessing],
                                                       infoFlagsOut: &info) { status, flags, image, pts, _ in
            if flags.contains(.frameDropped) { return }
            guard status == noErr, let image else {
                counters.error()
                return
            }
            counters.decoded()
            for d in counters.reorder(Decoded(image: image, pts: pts)) { onFrame?(d.image, d.pts) }
        }
        if status != noErr {
            counters.error()
            needKeyframe = true
            if status == kVTInvalidSessionErr { invalidate() }
            return .failed("decode error \(status)")
        }
        needKeyframe = false
        return .submitted
    }

    /// Emits frames VideoToolbox is holding for reordering (end of stream).
    public func flush() {
        if let session { VTDecompressionSessionFinishDelayedFrames(session) ; VTDecompressionSessionWaitForAsynchronousFrames(session) }
        for d in counters.flushReorder() { onFrame?(d.image, d.pts) }
    }

    /// Frames held back to restore presentation order (0 for streams without B-frames).
    public var reorderDepth: Int { counters.reorderDepth }

    public func invalidate() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        needKeyframe = true
        counters.resetReorder()
    }

    private func makeSession(_ fmt: CMVideoFormatDescription) throws -> VTDecompressionSession {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary,
        ]
        var s: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fmt, decoderSpecification: nil,
                                                  imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                                  decompressionSessionOut: &s)
        guard status == noErr, let s else { throw RTMPError.unsupported("VideoToolbox couldn't open an H.264 decoder (\(status))") }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        return s
    }

    static func sampleBuffer(_ data: [UInt8], format: CMVideoFormatDescription, dts: UInt32, cts: Int32) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == kCMBlockBufferNoErr, let block else { return nil }
        let copied = data.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: Int64(dts) + Int64(cts), timescale: 1000),
                                        decodeTimeStamp: CMTime(value: Int64(dts), timescale: 1000))
        var size = data.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    /// Wraps a decoded frame for AVSampleBufferDisplayLayer, marked "display immediately".
    public static func displaySample(_ image: CVPixelBuffer, pts: CMTime) -> CMSampleBuffer? {
        var fmt: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image,
                                                           formatDescriptionOut: &fmt) == noErr, let fmt else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: fmt,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0,
           let yes = kCFBooleanTrue {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(yes).toOpaque())
        }
        return sample
    }
}

/// Puts decoded frames back in presentation order. VideoToolbox may hand B-frame streams back in decode
/// order; this holds up to `depth` frames and grows `depth` (to `maxDepth`) the first time a frame arrives
/// older than one already emitted. Streams without B-frames keep depth 0 (no added latency).
public struct ReorderBuffer<Element>: Sendable where Element: Sendable {
    public private(set) var depth = 0
    public let maxDepth: Int
    private var held: [(pts: Double, item: Element)] = []
    private var lastEmitted = -Double.infinity
    /// Frames dropped because they arrived after a later frame was already shown.
    public private(set) var dropped = 0

    public init(maxDepth: Int = 4) {
        self.maxDepth = maxDepth
    }

    /// A frame this far behind the last one shown is a restarted timeline, not a late B-frame.
    public static var discontinuity: Double { 1.0 }

    public mutating func push(_ item: Element, pts: Double) -> [Element] {
        if pts < lastEmitted - Self.discontinuity {
            // The camera restarted its encoder or its stream: timestamps began again. Start over
            // instead of dropping every frame until the new clock passes the old one.
            held.removeAll()
            lastEmitted = -.infinity
        }
        if pts < lastEmitted {
            dropped += 1
            depth = min(maxDepth, depth + 1)
            return []
        }
        let i = held.firstIndex { $0.pts > pts } ?? held.count
        held.insert((pts, item), at: i)
        var out: [Element] = []
        while held.count > depth {
            let f = held.removeFirst()
            lastEmitted = f.pts
            out.append(f.item)
        }
        return out
    }

    public mutating func flush() -> [Element] {
        let out = held.map(\.item)
        if let last = held.last { lastEmitted = last.pts }
        held.removeAll()
        return out
    }

    public mutating func reset() {
        held.removeAll()
        lastEmitted = -.infinity
    }
}
