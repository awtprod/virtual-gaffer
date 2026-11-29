import GafferKit
import PhotosUI
import SwiftUI

struct RefineView: View {
    @Environment(ShootModel.self) private var shoot
    @Environment(LightStore.self) private var lights
    @Environment(AppSettings.self) private var settings
    @State private var source: FrameSource?
    /// `source`/`at`: who took the picture and when; nil for a library photo (not known).
    @State private var frame: (data: Data, image: UIImage, source: MediaSource?, at: Date?)?
    @State private var feedback = ""
    @State private var captureError: String?
    @State private var cameraNote: String?
    @State private var capturing = false
    @State private var pick: PhotosPickerItem?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            TourScroll {
                VStack(alignment: .leading, spacing: 14) {
                    framePanel
                    if let captureError { NoticeView(kind: .failure, text: captureError) }
                    if frame != nil {
                        TextField("What's wrong? (optional) — too flat, warmer, less on the wall…", text: $feedback, axis: .vertical)
                            .lineLimit(2...4)
                            .focused($focused)
                            .padding(14)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.plot))
                    }
                    if case let .failed(why) = shoot.refinePhase { NoticeView(kind: .failure, text: why) }
                    if let cameraNote { NoticeView(kind: .info, text: cameraNote) }
                    ForEach(shoot.rounds) { round in
                        RoundCard(round: round, latest: round.id == shoot.rounds.first?.id) {
                            Task { await shoot.applyRound(round.id) }
                        }
                        .id(round.id == shoot.rounds.first?.id ? "rounds" : round.id.uuidString)
                    }
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            ActionBar { actions }
        }
        .task {
            let s: FrameSource = settings.demoMode ? DemoFrameSource() : PhoneCameraFrameSource()
            source = s
            await s.start()
        }
        .onDisappear {
            // The refine request itself belongs to the shoot and keeps running; the camera stops.
            source?.stop()
        }
        .onChange(of: pick) { _, item in
            guard let item else { return }
            pick = nil
            Task { await usePicked(item) }
        }
    }

    @ViewBuilder private var framePanel: some View {
        ZStack {
            Theme.plot
            if let frame {
                Image(uiImage: frame.image).resizable().scaledToFit()
            } else if let preview = source?.preview {
                preview
            } else if let problem = source?.problem {
                Text(problem).font(.callout).foregroundStyle(Theme.dimChalk).multilineTextAlignment(.center).padding()
            } else {
                ProgressView().tint(Theme.spike)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .topLeading) {
            Text(frame == nil ? "Point at the set or the camera's monitor" : "Frame to check")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.chalk)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Capsule().fill(.black.opacity(0.6)))
                .padding(8)
        }
        HStack(spacing: 10) {
            if frame != nil {
                Button("Retake") { frame = nil; captureError = nil }
                    .buttonStyle(OutlineButtonStyle())
            }
            PhotosPicker(selection: $pick, matching: .images) {
                Label("Pick a photo", systemImage: "photo")
            }
            .buttonStyle(OutlineButtonStyle())
        }
    }

    @ViewBuilder private var actions: some View {
        if case let .working(text) = shoot.refinePhase {
            WorkingView(text: text) { shoot.cancelRefine() }
        } else if frame == nil {
            Button(capturing ? "Capturing…" : (shoot.rounds.isEmpty ? "Capture frame" : "Capture another frame")) {
                Task { await capture() }
            }
            .buttonStyle(SpikeButtonStyle())
            .disabled(capturing || source?.problem != nil)
        } else {
            Button("Check this frame") {
                focused = false
                Task { await submit() }
            }
            .buttonStyle(SpikeButtonStyle())
        }
    }

    private func capture() async {
        guard let source else { return }
        capturing = true
        defer { capturing = false }
        captureError = nil
        do {
            let data = try await source.captureJPEG()
            let at = Date()
            guard let image = UIImage(data: data) else { throw FrameSourceError.captureFailed("unreadable image") }
            frame = (data, image, .phone, at)
        } catch is CancellationError {
            captureError = "Capture was interrupted. Try again."
        } catch {
            captureError = error.localizedDescription
        }
    }

    private func usePicked(_ item: PhotosPickerItem) async {
        captureError = nil
        do {
            guard let data = try await item.loadTransferable(type: Data.self), let img = UIImage(data: data) else {
                throw ScoutError.unreadable
            }
            let scaled = img.scaledToFit(maxEdge: 2400)
            guard let jpeg = scaled.jpegData(compressionQuality: 0.85) else { throw ScoutError.unreadable }
            frame = (jpeg, scaled, nil, nil)
        } catch {
            captureError = "Couldn't use that photo: \(error.localizedDescription)"
        }
    }

    private func submit() async {
        guard let frame else { return }
        let cameraReadAt = Date()
        let camera = await readCamera()
        shoot.refine(frame: frame.data, preview: frame.image, source: frame.source, capturedAt: frame.at, feedback: feedback,
                     camera: camera, cameraReadAt: cameraReadAt)
        self.frame = nil
        feedback = ""
    }

    /// Best effort: the Blackmagic's current settings, if a camera address is set. They are read now, not from
    /// the frame, and the request says so (with both times).
    private func readCamera() async -> CameraSettings? {
        cameraNote = nil
        let host = settings.cameraHost.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !settings.demoMode else { return nil }
        do {
            let s = try await BlackmagicCamera(host: host).readSettings()
            return s.isEmpty ? nil : s
        } catch {
            cameraNote = "Camera settings weren't read (\(error.localizedDescription)). Refining without them."
            return nil
        }
    }
}

struct RoundCard: View {
    @Environment(LightStore.self) private var lights
    var round: RefineRound
    var latest: Bool
    var apply: () -> Void

    var body: some View {
        let r = round.refinement
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(uiImage: round.frame)
                    .resizable().scaledToFill()
                    .frame(width: 88, height: 50)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.done ? "Matches the look" : "Needs changes")
                        .font(Theme.tape(.title3))
                        .foregroundStyle(r.done ? Theme.ok : Theme.spike)
                    if !round.feedback.isEmpty {
                        Text("You said: \(round.feedback)").font(.footnote).foregroundStyle(Theme.dimChalk)
                    }
                }
            }
            Text(r.assessment)
                .font(.body).foregroundStyle(Theme.chalk)
                .fixedSize(horizontal: false, vertical: true)
            if !r.physical.isEmpty {
                Text("Move").font(.headline).foregroundStyle(Theme.chalk)
                ForEach(r.physical, id: \.self) { move in
                    Label(move, systemImage: "arrow.up.and.down.and.arrow.left.and.right")
                        .font(.body).foregroundStyle(Theme.chalk)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !r.adjustments.isEmpty {
                Text("Change").font(.headline).foregroundStyle(Theme.chalk)
                ForEach(r.adjustments, id: \.lightId) { s in
                    HStack(spacing: 10) {
                        Rectangle().fill(Color.emitted(by: s)).frame(width: 8, height: 32)
                        VStack(alignment: .leading) {
                            Text(lights.light(s.lightId)?.label ?? "Unknown light").font(.subheadline.weight(.semibold))
                            Text(s.summary).font(.subheadline.monospacedDigit()).foregroundStyle(Theme.dimChalk)
                        }
                        Spacer()
                        resultIcon(round.applyResults[s.lightId])
                    }
                    if case let .failed(why) = round.applyResults[s.lightId] {
                        NoticeView(kind: .failure, text: why)
                    }
                }
            }
            if let cam = r.camera, !cam.isEmpty { CameraAdvice(camera: cam, note: nil) }
            if latest && !r.adjustments.isEmpty {
                let allSent = !round.applyResults.isEmpty && round.applyResults.values.allSatisfy { $0 == .sent }
                Button(allSent ? "Applied — capture again to check" : "Apply changes", action: apply)
                    .buttonStyle(SpikeButtonStyle())
                    .disabled(allSent || round.applyResults.values.contains(.sending))
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.plot))
        .opacity(latest ? 1 : 0.7)
    }

    @ViewBuilder private func resultIcon(_ s: SendState?) -> some View {
        switch s {
        case .none: EmptyView()
        case .sending: ProgressView().tint(Theme.spike)
        case .sent: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.ok)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.fail)
        }
    }
}
