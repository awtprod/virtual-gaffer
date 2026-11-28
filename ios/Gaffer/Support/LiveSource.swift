@preconcurrency import AVFoundation
import CoreMedia
import GafferKit
import SwiftUI
import UIKit

/// A continuous picture for the live guide: something to show all the time, and "the current frame as
/// a small JPEG, now" for the server.
@MainActor
protocol LiveSource: AnyObject {
    var kind: LiveSourceKind { get }
    /// nil when it can work; otherwise what's wrong and what to do.
    var problem: String? { get }
    /// A live preview.
    var livePreview: AnyView { get }
    func start() async
    func stop()
    /// Long edge ≤ 768 px, ≤ 300 KB (contract "Live guide").
    func guideFrameJPEG() async throws -> Data
}

enum LiveSourceKind: String, CaseIterable, Identifiable {
    case blackmagic, phone, demo
    var id: String { rawValue }

    var title: String {
        switch self {
        case .blackmagic: return "Blackmagic stream"
        case .phone: return "iPhone camera"
        case .demo: return "Demo picture"
        }
    }

    var subtitle: String {
        switch self {
        case .blackmagic: return "The camera streams to this phone over USB or the hotspot"
        case .phone: return "Prop the phone beside the lens, pointed at the subject"
        case .demo: return "A simulated set; no camera needed"
        }
    }

    var symbol: String {
        switch self {
        case .blackmagic: return "video.badge.waveform"
        case .phone: return "iphone.rear.camera"
        case .demo: return "sparkles.tv"
        }
    }
}

enum LiveGuideError: Error, LocalizedError {
    case noSession
    case noPicture(String)

    var errorDescription: String? {
        switch self {
        case .noSession: return "This plan belongs to another server session. Make the plan again (step 3)."
        case let .noPicture(why): return why
        }
    }
}

/// Bridges a LiveSource to the engine.
@MainActor
final class LiveSourceFrames: GuideFrameProvider {
    weak var source: LiveSource?
    init(_ source: LiveSource) { self.source = source }

    func guideFrameJPEG() async throws -> Data {
        guard let source else { throw LiveGuideError.noPicture("The picture source was closed.") }
        return try await source.guideFrameJPEG()
    }
}

// MARK: iPhone camera

extension PhoneCameraFrameSource: LiveSource {
    var kind: LiveSourceKind { .phone }

    var livePreview: AnyView {
        if let p = preview { return p }
        return AnyView(SourceMessage(text: problem ?? "Starting the camera…"))
    }

    func guideFrameJPEG() async throws -> Data {
        if let problem { throw LiveGuideError.noPicture(problem) }
        guard let frame = latest.value, Date().timeIntervalSince(frame.at) < 2 else {
            throw LiveGuideError.noPicture("The iPhone camera isn't delivering frames. Is another app using it?")
        }
        let buffer = frame.buffer
        return try await Task.detached(priority: .userInitiated) { try GuideFrameEncoder.jpeg(from: buffer) }.value
    }
}

// MARK: Blackmagic RTMP stream

/// The in-app RTMP ingest server (GafferKit) with a display layer for the decoded picture.
@MainActor
@Observable
final class RTMPLiveSource: LiveSource {
    let kind = LiveSourceKind.blackmagic
    let port: UInt16
    let streamKey: String
    private(set) var status: RTMPIngestServer.Status
    @ObservationIgnored let displayLayer = AVSampleBufferDisplayLayer()
    @ObservationIgnored private var server: RTMPIngestServer?

    init(port: UInt16, streamKey: String) {
        self.port = port
        self.streamKey = streamKey
        status = RTMPIngestServer.Status(port: port)
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
    }

    var problem: String? {
        if case let .failed(why) = status.state { return why }
        return nil
    }

    var livePreview: AnyView { AnyView(RTMPPreview(source: self)) }

    func start() async {
        guard server == nil else { return }
        let s = RTMPIngestServer(options: RTMPIngestServer.Options(port: port, streamKey: streamKey))
        s.onStatus = { [weak self] st in
            Task { @MainActor in self?.status = st }
        }
        nonisolated(unsafe) let layer = displayLayer
        s.onFrame = { image, pts in
            guard let made = H264Decoder.displaySample(image, pts: pts) else { return }
            nonisolated(unsafe) let sample = made
            DispatchQueue.main.async {
                let r = layer.sampleBufferRenderer
                if r.status == .failed || r.requiresFlushToResumeDecoding { r.flush() }
                r.enqueue(sample)
            }
        }
        server = s
        s.start()
    }

    func stop() {
        // The handlers are read on the RTMP queue; clearing them here would race. stop() ends the calls.
        server?.stop()
        server = nil
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true) {}
        status = RTMPIngestServer.Status(port: port)
    }

    func guideFrameJPEG() async throws -> Data {
        guard let server else { throw LiveGuideError.noPicture("The stream receiver isn't running.") }
        do {
            return try await Task.detached(priority: .userInitiated) { try server.currentGuideJPEG() }.value
        } catch let e as RTMPError {
            throw LiveGuideError.noPicture(e.errorDescription ?? "No picture from the camera.")
        }
    }

    /// The one-line status under the picture.
    func statusLine(now: Date = Date()) -> String {
        switch status.state {
        case .stopped: return "Not listening"
        case .starting: return "Starting the receiver…"
        case let .failed(why): return why
        case .listening:
            if status.publishing != nil {
                if let w = status.width, let h = status.height, let last = status.lastFrameAt {
                    let age = max(0, now.timeIntervalSince(last))
                    return String(format: "Receiving %d×%d H.264, %.0f fps, %.1f s since last frame", w, h, status.fps, age)
                }
                return "Camera connected, waiting for the first picture"
            }
            if let peer = status.peer { return "Camera connected from \(peer), not streaming yet" }
            return "Listening on port \(port). Start streaming on the camera."
        }
    }
}

struct RTMPPreview: View {
    var source: RTMPLiveSource

    var body: some View {
        ZStack {
            DisplayLayerView(layer: source.displayLayer)
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                if !source.status.isReceiving {
                    SourceMessage(text: source.status.problem ?? source.statusLine())
                }
            }
        }
    }
}

struct DisplayLayerView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    final class Host: UIView {
        var hosted: CALayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            hosted?.frame = bounds
        }
    }

    func makeUIView(context: Context) -> Host {
        let v = Host()
        v.backgroundColor = .black
        layer.removeFromSuperlayer()
        v.layer.addSublayer(layer)
        v.hosted = layer
        return v
    }

    func updateUIView(_ uiView: Host, context: Context) {}
}

struct SourceMessage: View {
    var text: String
    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(Theme.dimChalk)
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
    }
}

// MARK: Demo

/// A synthetic, gently moving picture of a subject lit by whichever plan lights are on — so the guide
/// can be run end to end in the Simulator. The subject is a real photograph (Resources/demo_portrait.jpg,
/// see THIRD_PARTY_NOTICES) dimmed to room light, with each front light revealing its side of the face,
/// so the on-phone measurement has a real face to find.
@MainActor
final class DemoLiveSource: LiveSource {
    let kind = LiveSourceKind.demo
    var problem: String? { nil }
    private let lights: LightStore
    private let plan: () -> Plan?
    private let start0 = Date()

    init(lights: LightStore, plan: @escaping () -> Plan?) {
        self.lights = lights
        self.plan = plan
    }

    var livePreview: AnyView {
        AnyView(TimelineView(.animation(minimumInterval: 1.0 / 12)) { ctx in
            let glows = self.glows()
            let t = ctx.date.timeIntervalSince(self.start0)
            Canvas { gc, size in
                gc.withCGContext { cg in Self.draw(cg, size: size, t: t, glows: glows) }
            }
        })
    }

    func start() async {}
    func stop() {}

    func guideFrameJPEG() async throws -> Data {
        let glows = glows()
        let t = Date().timeIntervalSince(start0)
        let img = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 360)).image { ctx in
            Self.draw(ctx.cgContext, size: CGSize(width: 640, height: 360), t: t, glows: glows)
        }
        guard let cg = img.cgImage else { throw LiveGuideError.noPicture("The demo picture couldn't be drawn.") }
        return try GuideFrameEncoder.jpeg(from: cg)
    }

    struct Glow {
        var color: UIColor
        var level: CGFloat
        var x: CGFloat
        var y: CGFloat
    }

    private func glows() -> [Glow] {
        guard let plan = plan() else { return [] }
        return plan.placements.compactMap { p in
            guard let s = lights.current[p.lightId], s.power, s.brightness > 0 else { return nil }
            let m = p.map ?? MapPoint(x: 0, y: -0.5, aimDeg: 0)
            return Glow(color: UIColor(Color.emitted(by: s)), level: CGFloat(s.brightness) / 100, x: m.x, y: m.y)
        }
    }

    nonisolated static let portrait: UIImage? = Bundle.main.url(forResource: "demo_portrait", withExtension: "jpg")
        .flatMap { UIImage(contentsOfFile: $0.path) }

    nonisolated static func draw(_ cg: CGContext, size: CGSize, t: Double, glows: [Glow]) {
        let w = size.width, h = size.height
        cg.setFillColor(UIColor(white: 0.06, alpha: 1).cgColor)
        cg.fill(CGRect(origin: .zero, size: size))
        let space = CGColorSpaceCreateDeviceRGB()
        // Background washes (lights behind the subject).
        for g in glows where g.y > 0.7 {
            let c = CGPoint(x: w * (0.5 + g.x * 0.4), y: h * 0.95)
            if let grad = CGGradient(colorsSpace: space, colors: [g.color.withAlphaComponent(0.8 * g.level).cgColor, UIColor.clear.cgColor] as CFArray, locations: [0, 1]) {
                cg.drawRadialGradient(grad, startCenter: c, startRadius: 0, endCenter: c, endRadius: h * 0.9, options: [])
            }
        }
        let sway = CGFloat(sin(t * 0.9)) * w * 0.006
        if let portrait {
            drawPortrait(portrait, cg, size: size, sway: sway, t: t, glows: glows)
            drawOffNote(cg, size: size, glows: glows)
            return
        }
        // Subject: head and shoulders, swaying a little.
        let head = CGRect(x: w * 0.44 + sway, y: h * 0.18, width: w * 0.12, height: h * 0.34)
        let body = CGRect(x: w * 0.33 + sway, y: h * 0.5, width: w * 0.34, height: h * 0.6)
        let silhouette = CGMutablePath()
        silhouette.addEllipse(in: head)
        silhouette.addRoundedRect(in: body, cornerWidth: w * 0.08, cornerHeight: w * 0.08)
        cg.addPath(silhouette)
        cg.setFillColor(UIColor(white: 0.13, alpha: 1).cgColor)
        cg.fillPath()
        // Front lights: light the side of the subject they sit on, with a little drift (it's "live").
        cg.saveGState()
        cg.addPath(silhouette)
        cg.clip()
        for g in glows where g.y <= 0.3 {
            let drift = CGFloat(sin(t * 1.7 + Double(g.x) * 3)) * w * 0.01
            let c = CGPoint(x: w * (0.5 + g.x * 0.22) + drift, y: h * 0.32)
            if let grad = CGGradient(colorsSpace: space, colors: [g.color.withAlphaComponent(0.95 * g.level).cgColor, UIColor.clear.cgColor] as CFArray, locations: [0, 1]) {
                cg.drawRadialGradient(grad, startCenter: c, startRadius: 0, endCenter: c, endRadius: w * 0.22, options: [])
            }
        }
        cg.restoreGState()
        // Back/hair lights: a rim on the matching edge.
        for g in glows where g.y > 0.3 && g.y <= 0.7 {
            cg.saveGState()
            cg.addPath(silhouette)
            cg.setStrokeColor(g.color.withAlphaComponent(min(1, 0.4 + g.level)).cgColor)
            cg.setLineWidth(2 + 4 * g.level)
            cg.clip(to: CGRect(x: g.x >= 0 ? w * 0.5 : 0, y: 0, width: w * 0.5, height: h))
            cg.addPath(silhouette)
            cg.strokePath()
            cg.restoreGState()
        }
        drawOffNote(cg, size: size, glows: glows)
    }

    /// The photograph at room level, then each front light adds the same photograph back through a soft
    /// spot on its side (tinted by the light's colour).
    nonisolated static func drawPortrait(_ img: UIImage, _ cg: CGContext, size: CGSize, sway: CGFloat, t: Double, glows: [Glow]) {
        let w = size.width, h = size.height
        let ih = h, iw = ih * img.size.width / max(1, img.size.height)
        let rect = CGRect(x: (w - iw) / 2 + sway, y: 0, width: iw, height: ih)
        let space = CGColorSpaceCreateDeviceRGB()
        UIGraphicsPushContext(cg)
        defer { UIGraphicsPopContext() }
        img.draw(in: rect, blendMode: .normal, alpha: 0.22)
        for g in glows where g.y <= 0.3 {
            let drift = CGFloat(sin(t * 1.7 + Double(g.x) * 3)) * w * 0.01
            let c = CGPoint(x: rect.midX + g.x * rect.width * 0.55 + drift, y: rect.minY + rect.height * 0.4)
            cg.saveGState()
            cg.setAlpha(min(1, g.level * 1.1))
            cg.beginTransparencyLayer(auxiliaryInfo: nil)
            img.draw(in: rect)
            cg.setBlendMode(.multiply)
            cg.setFillColor(g.color.cgColor)
            cg.fill(rect)
            cg.setBlendMode(.destinationIn)
            if let grad = CGGradient(colorsSpace: space, colors: [UIColor.white.cgColor, UIColor.white.withAlphaComponent(0).cgColor] as CFArray,
                                     locations: [0, 1]) {
                cg.drawRadialGradient(grad, startCenter: c, startRadius: 0, endCenter: c, endRadius: rect.width * 0.6, options: [])
            }
            cg.endTransparencyLayer()
            cg.restoreGState()
        }
    }

    nonisolated static func drawOffNote(_ cg: CGContext, size: CGSize, glows: [Glow]) {
        let w = size.width, h = size.height
        if glows.isEmpty {
            let p = NSMutableParagraphStyle()
            p.alignment = .center
            UIGraphicsPushContext(cg)
            defer { UIGraphicsPopContext() }
            ("All lights off" as NSString).draw(in: CGRect(x: 0, y: h * 0.06, width: w, height: 30),
                                                 withAttributes: [.font: UIFont.systemFont(ofSize: h * 0.05, weight: .semibold),
                                                                  .foregroundColor: UIColor(white: 0.5, alpha: 1), .paragraphStyle: p])
        }
    }
}
