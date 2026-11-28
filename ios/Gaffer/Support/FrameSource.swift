@preconcurrency import AVFoundation
import SwiftUI
import UIKit

/// Where a still (refine) frame comes from: the phone's camera pointed at the set or at the camera's
/// monitor. The live guide's sources (LiveSource.swift) extend this with a continuous picture.
@MainActor
protocol FrameSource: AnyObject {
    var title: String { get }
    /// nil when ready; otherwise what's wrong and what to do.
    var problem: String? { get }
    /// A live preview, if the source has one.
    var preview: AnyView? { get }
    func start() async
    func stop()
    func captureJPEG() async throws -> Data
}

enum FrameSourceError: Error, LocalizedError {
    case notReady(String)
    case captureFailed(String)
    case timeout

    var errorDescription: String? {
        switch self {
        case let .notReady(why): return why
        case let .captureFailed(why): return "Capture failed: \(why). Try again."
        case .timeout: return "The camera didn't deliver a frame in 10 s. Try again."
        }
    }
}

/// Back camera via AVCaptureSession: AVCapturePhotoOutput for stills, AVCaptureVideoDataOutput for the
/// live guide's frame grabs (`live: true`).
@MainActor
@Observable
final class PhoneCameraFrameSource: NSObject, FrameSource {
    let title = "iPhone camera"
    private(set) var problem: String?
    let live: Bool
    @ObservationIgnored private let session = AVCaptureSession()
    @ObservationIgnored private let output = AVCapturePhotoOutput()
    @ObservationIgnored private let videoOutput = AVCaptureVideoDataOutput()
    @ObservationIgnored let latest: LatestPixelBuffer
    @ObservationIgnored private let sink: VideoFrameSink

    init(live: Bool = false) {
        self.live = live
        let box = LatestPixelBuffer()
        latest = box
        sink = VideoFrameSink(box: box)
        super.init()
    }
    @ObservationIgnored private var configured = false
    /// Keeps live frames level with the horizon however the phone is held (the app itself is portrait-only).
    @ObservationIgnored private var rotation: AVCaptureDevice.RotationCoordinator?
    @ObservationIgnored private var rotationObservation: NSKeyValueObservation?
    @ObservationIgnored private let queue = DispatchQueue(label: "gaffer.camera")
    @ObservationIgnored private var pending: CheckedContinuation<Data, Error>?

    var preview: AnyView? { problem == nil ? AnyView(CameraPreview(session: session)) : nil }

    func start() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined:
            if await !AVCaptureDevice.requestAccess(for: .video) {
                problem = "Camera access is off. Allow it in Settings → Gaffer → Camera."
                return
            }
        case .denied, .restricted:
            problem = "Camera access is off. Allow it in Settings → Gaffer → Camera."
            return
        case .authorized:
            break
        @unknown default:
            break
        }
        if !configured {
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
                problem = "No camera on this device (the Simulator has none). Use “Pick a photo” instead."
                return
            }
            do {
                let input = try AVCaptureDeviceInput(device: device)
                session.beginConfiguration()
                session.sessionPreset = live ? .high : .photo
                if session.canAddInput(input) { session.addInput(input) }
                if session.canAddOutput(output) { session.addOutput(output) }
                if live {
                    videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                    videoOutput.alwaysDiscardsLateVideoFrames = true
                    videoOutput.setSampleBufferDelegate(sink, queue: DispatchQueue(label: "gaffer.camera.frames"))
                    if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
                    // The guide measures which side of the face is lit, so a phone clamped in landscape
                    // must not hand over sideways frames.
                    let rc = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
                    rotation = rc
                    applyRotation(rc.videoRotationAngleForHorizonLevelCapture)
                    rotationObservation = rc.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] rc, _ in
                        let angle = rc.videoRotationAngleForHorizonLevelCapture
                        Task { @MainActor in self?.applyRotation(angle) }
                    }
                }
                session.commitConfiguration()
                configured = true
            } catch {
                problem = "Couldn't open the camera: \(error.localizedDescription)"
                return
            }
        }
        problem = nil
        let session = self.session
        queue.async { if !session.isRunning { session.startRunning() } }
    }

    private func applyRotation(_ angle: CGFloat) {
        guard let c = videoOutput.connection(with: .video), c.isVideoRotationAngleSupported(angle) else { return }
        c.videoRotationAngle = angle
    }

    func stop() {
        let session = self.session
        queue.async { if session.isRunning { session.stopRunning() } }
        latest.clear()
        if let p = pending {
            pending = nil
            p.resume(throwing: CancellationError())
        }
    }

    func captureJPEG() async throws -> Data {
        if let problem { throw FrameSourceError.notReady(problem) }
        guard configured, pending == nil else { throw FrameSourceError.notReady("The camera is busy. Try again.") }
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(10))
            } catch {
                return // captured in time
            }
            if let p = self?.pending { self?.pending = nil; p.resume(throwing: FrameSourceError.timeout) }
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { c in
            pending = c
            output.capturePhoto(with: AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg]), delegate: self)
        }
    }
}

/// The newest camera/stream frame, shared with a capture queue.
final class LatestPixelBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?
    private var at = Date.distantPast

    func set(_ b: CVPixelBuffer) {
        lock.lock(); buffer = b; at = Date(); lock.unlock()
    }

    func clear() {
        lock.lock(); buffer = nil; lock.unlock()
    }

    var value: (buffer: CVPixelBuffer, at: Date)? {
        lock.lock(); defer { lock.unlock() }
        return buffer.map { ($0, at) }
    }
}

final class VideoFrameSink: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let box: LatestPixelBuffer
    init(box: LatestPixelBuffer) { self.box = box }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if let pb = CMSampleBufferGetImageBuffer(sampleBuffer) { box.set(pb) }
    }
}

extension PhoneCameraFrameSource: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let data = photo.fileDataRepresentation()
        let why = error?.localizedDescription
        Task { @MainActor in
            guard let p = self.pending else { return }
            self.pending = nil
            if let why { p.resume(throwing: FrameSourceError.captureFailed(why)) }
            else if let data { p.resume(returning: data) }
            else { p.resume(throwing: FrameSourceError.captureFailed("no image data")) }
        }
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspectFill
        return v
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}

/// Demo: renders a stand-in "monitor frame" so the loop runs without a camera.
@MainActor
final class DemoFrameSource: FrameSource {
    let title = "Demo frame"
    var problem: String? { nil }
    private var count = 0

    var preview: AnyView? { AnyView(Image(uiImage: Self.render(round: count)).resizable().scaledToFill()) }

    func start() async {}
    func stop() {}

    func captureJPEG() async throws -> Data {
        count += 1
        guard let data = Self.render(round: count).jpegData(compressionQuality: 0.8) else {
            throw FrameSourceError.captureFailed("render failed")
        }
        return data
    }

    static func render(round: Int) -> UIImage {
        let size = CGSize(width: 640, height: 360)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let cg = ctx.cgContext
            UIColor(red: 0.05, green: 0.18, blue: 0.2, alpha: 1).setFill()
            cg.fill(CGRect(origin: .zero, size: size))
            let colors = [UIColor(red: 1, green: 0.75, blue: 0.5, alpha: round > 1 ? 0.7 : 0.95).cgColor, UIColor.clear.cgColor] as CFArray
            if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                cg.drawRadialGradient(g, startCenter: CGPoint(x: 260, y: 150), startRadius: 0,
                                      endCenter: CGPoint(x: 260, y: 150), endRadius: 230, options: [])
            }
            UIColor(white: 0.08, alpha: 1).setFill()
            cg.fillEllipse(in: CGRect(x: 270, y: 90, width: 100, height: 130))
            cg.fill(CGRect(x: 230, y: 210, width: 180, height: 150))
        }
    }
}
