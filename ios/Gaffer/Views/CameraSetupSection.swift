import GafferKit
import SwiftUI
import UIKit

/// "Set up the camera for me" over the camera's REST API, with every step's result and the camera's own
/// answer, so the first tethered test shows exactly which step failed.
struct CameraSetupSection: View {
    @Environment(LiveGuideModel.self) private var live
    @Environment(AppSettings.self) private var settings

    var body: some View {
        let setup = live.cameraSetup
        let platform = live.streamPlatform()
        VStack(alignment: .leading, spacing: 10) {
            Text("Camera").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.chalk)
            cameraLine(setup)
            if live.usesSimulatedCamera {
                Text("Demo mode: a simulated camera answers here.")
                    .font(.caption).foregroundStyle(Theme.dimChalk)
            }
            if setup.reachable == true {
                freshnessNotice(setup, platform)
                Button(setup.running ? "Setting up…" : "Set up the camera for me") { live.setUpCamera() }
                    .buttonStyle(SpikeButtonStyle())
                    .disabled(setup.running || platform == nil)
                    .accessibilityHint("Uploads this phone's stream settings to the camera, selects them and starts streaming")
                if platform == nil {
                    NoticeView(kind: .warning, text: "This phone has no hotspot, USB or Wi-Fi address yet, so there is nothing to point the camera at.")
                }
            } else if setup.reachable == false, let p = setup.reachProblem {
                NoticeView(kind: .warning, text: p)
            }
            if !setup.steps.isEmpty { StepList(steps: setup.steps).id("camera-steps") }
            if let o = setup.outcome { outcomeNotice(o) }
            VStack(spacing: 8) {
                Button(setup.checking ? "Looking…" : "Find camera") { live.checkCamera() }
                    .buttonStyle(OutlineButtonStyle())
                    .disabled(setup.checking || setup.running)
                if setup.reachable == true {
                    Button("Stop camera stream") { live.cameraSetup.stopStream() }
                        .buttonStyle(OutlineButtonStyle(tint: Theme.fail))
                        .disabled(setup.running)
                }
            }
        }
        .id("camera-setup")
    }

    @ViewBuilder private func cameraLine(_ setup: CameraStreamSetup) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if setup.checking {
                ProgressView().tint(Theme.spike)
                Text("Looking for the camera's REST API…").font(.callout).foregroundStyle(Theme.dimChalk)
            } else if setup.reachable == true, let host = setup.host {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.ok)
                VStack(alignment: .leading, spacing: 2) {
                    Text(setup.product ?? "Blackmagic camera").font(.callout.weight(.semibold)).foregroundStyle(Theme.chalk)
                    Text(host + (setup.status.map { " · stream \($0.text)" } ?? ""))
                        .font(.caption.monospacedDigit()).foregroundStyle(Theme.dimChalk)
                }
                .fixedSize(horizontal: false, vertical: true)
            } else if setup.reachable == false {
                Image(systemName: "xmark.circle").foregroundStyle(Theme.fail)
                Text("Camera not reachable over the network").font(.callout).foregroundStyle(Theme.chalk)
            } else {
                Image(systemName: "questionmark.circle").foregroundStyle(Theme.dimChalk)
                Text("Not looked for yet").font(.callout).foregroundStyle(Theme.dimChalk)
            }
        }
    }

    @ViewBuilder private func freshnessNotice(_ setup: CameraStreamSetup, _ platform: GafferStreamPlatform?) -> some View {
        switch setup.freshness {
        case let .stale(old):
            NoticeView(kind: .warning, text: "The camera's Gaffer settings send to \(old), but this phone is now \(platform?.url ?? "on another address"). Set it up again to push the new address.")
        case .current:
            if setup.steps.isEmpty {
                NoticeView(kind: .info, text: "The camera already has this phone's address (\(platform?.url ?? "")).")
            }
        case .notInstalled, .unknown:
            EmptyView()
        }
    }

    @ViewBuilder private func outcomeNotice(_ o: CameraStreamSetup.StepState) -> some View {
        switch o {
        case .ok: NoticeView(kind: .success, text: "The camera is streaming to this phone.")
        case .warning: NoticeView(kind: .warning, text: "Finished with a warning; see the step above.")
        case .failed: NoticeView(kind: .failure, text: "Stopped at the step marked with a cross. The camera's own answer is under it.")
        default: EmptyView()
        }
    }
}

private struct StepList: View {
    var steps: [CameraStreamSetup.Step]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { i, step in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    icon(step.state).frame(width: 20)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(i + 1). \(step.title)")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(step.state == .pending || step.state == .skipped ? Theme.dimChalk : Theme.chalk)
                            .fixedSize(horizontal: false, vertical: true)
                        if let d = step.detail {
                            Text(d).font(.footnote).foregroundStyle(step.state == .failed ? Theme.fail : Theme.dimChalk)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let raw = step.raw {
                            DisclosureGroup("Camera's answer") {
                                Text(raw)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(Theme.chalk)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .font(.caption.weight(.semibold))
                            .tint(Theme.dimChalk)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Step \(i + 1), \(step.title): \(word(step.state)). \(step.detail ?? "")")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.duvetyne))
    }

    @ViewBuilder private func icon(_ s: CameraStreamSetup.StepState) -> some View {
        switch s {
        case .pending: Image(systemName: "circle").foregroundStyle(Theme.dimChalk)
        case .running: ProgressView().controlSize(.small).tint(Theme.spike)
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.ok)
        case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.spike)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.fail)
        case .skipped: Image(systemName: "minus.circle").foregroundStyle(Theme.dimChalk)
        }
    }

    private func word(_ s: CameraStreamSetup.StepState) -> String {
        switch s {
        case .pending: return "waiting"
        case .running: return "in progress"
        case .ok: return "done"
        case .warning: return "warning"
        case .failed: return "failed"
        case .skipped: return "not run"
        }
    }
}

/// When the camera's REST API can't be reached: the same settings as a file, and what to press on the camera.
struct ManualCameraSetup: View {
    @Environment(LiveGuideModel.self) private var live
    @Environment(AppSettings.self) private var settings
    var expandedByDefault: Bool
    @State private var expanded: Bool?
    @State private var shareFile: SharedFile?
    /// The file to delete once the sheet is gone (the item binding is already nil by then).
    @State private var toRemove: SharedFile?
    @State private var shareError: String?

    var body: some View {
        let platform = live.streamPlatform()
        DisclosureGroup(isExpanded: Binding(get: { expanded ?? expandedByDefault }, set: { expanded = $0 })) {
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    share(platform)
                } label: {
                    Label("Share stream settings file", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(OutlineButtonStyle(tint: Theme.spike))
                .disabled(platform == nil)
                if let shareError { NoticeView(kind: .failure, text: shareError) }
                if let platform {
                    Text("\(GafferStreamPlatform.fileName) sends to \(platform.url), key “\(platform.streamKey)”.")
                        .font(.footnote.monospacedDigit()).foregroundStyle(Theme.dimChalk)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    NoticeView(kind: .warning, text: "No hotspot, USB or Wi-Fi address yet. Turn on Personal Hotspot first; the file needs this phone's address.")
                }
                ForEach(Array(steps(platform).enumerated()), id: \.offset) { i, s in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(i + 1).").font(.callout.weight(.bold).monospacedDigit()).foregroundStyle(Theme.spike)
                            .frame(minWidth: 20, alignment: .trailing)
                        Text(s).font(.callout).foregroundStyle(Theme.chalk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .id("manual-step-\(i + 1)")
                }
            }
            .padding(.top, 8)
        } label: {
            Text("Set it up on the camera instead").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.chalk)
        }
        .tint(Theme.chalk)
        .id("camera-manual")
        .sheet(item: $shareFile, onDismiss: removeShared) { f in
            ShareSheet(file: f).ignoresSafeArea()
        }
        .onDisappear(perform: removeShared)
    }

    /// The on-camera steps (Cinema Camera 6K manual: Setup pages 7 and 8).
    private func steps(_ p: GafferStreamPlatform?) -> [String] {
        [
            "Save \(GafferStreamPlatform.fileName) to a USB-C flash disk (or a CFexpress card) and plug it into the camera.",
            "On the camera: Menu → Setup, page 8 → Import Stream Settings → pick \(GafferStreamPlatform.fileName).",
            "Setup page 7: Stream On. Platform “\(GafferStreamPlatform.serviceName)”, Server “\(GafferStreamPlatform.serverName)”, Key “\(p?.streamKey ?? settings.streamKey)”, Quality “\(GafferStreamPlatform.defaultQuality)”.",
            "Setup page 8: Low Latency On. Turn Display 3D LUT on if you monitor through a LUT, so the guide judges the picture you are grading toward.",
            "Connect the camera to this phone by USB-C with Personal Hotspot on. The line at the top of this card turns to Receiving.",
        ]
    }

    private func removeShared() {
        toRemove?.remove()
        toRemove = nil
    }

    private func share(_ platform: GafferStreamPlatform?) {
        guard let platform else { return }
        shareError = nil
        removeShared()
        do {
            let f = try SharedFile.write(platform.xml(), name: GafferStreamPlatform.fileName)
            toRemove = f
            shareFile = f
        } catch {
            shareError = "Couldn't make the file: \(error.localizedDescription)"
        }
    }
}

/// A temporary file for the share sheet, in its own folder, removed when the sheet closes.
struct SharedFile: Identifiable {
    let id = UUID()
    let url: URL

    static func write(_ text: String, name: String) throws -> SharedFile {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("share-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try Data(text.utf8).write(to: url, options: .atomic)
        return SharedFile(url: url)
    }

    func remove() {
        let dir = url.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        do {
            try FileManager.default.removeItem(at: dir)
        } catch {
            // Temporary directory: the system clears it eventually; nothing the user can do.
            print("Gaffer: couldn't remove \(dir.path): \(error.localizedDescription)")
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let file: SharedFile

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in file.remove() }
        return vc
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
