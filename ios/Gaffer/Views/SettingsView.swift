import GafferKit
import SwiftUI

struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var testing = false
    @State private var result: (NoticeView.Kind, String)?
    @State private var testTask: Task<Void, Never>?

    var body: some View {
        @Bindable var settings = settings
        @Bindable var router = router
        NavigationStack(path: $router.settingsPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SectionTitle(text: "Server")
                    LabeledField(title: "Address (over Tailscale)") {
                        TextField(GafferAPI.defaultBaseURL, text: $settings.serverURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.callout)
                    }
                    HStack(spacing: 10) {
                        Button(testing ? "Testing…" : "Test connection") { test() }
                            .buttonStyle(SpikeButtonStyle())
                            .disabled(testing || settings.demoMode)
                        Button("Reset") { settings.serverURL = GafferAPI.defaultBaseURL }
                            .buttonStyle(OutlineButtonStyle())
                            .frame(width: 96)
                    }
                    if settings.demoMode {
                        Text("Demo mode is on, so the server isn't used.").font(.footnote).foregroundStyle(Theme.dimChalk)
                    }
                    if let result { NoticeView(kind: result.0, text: result.1) }

                    SectionTitle(text: "Demo mode")
                    Toggle(isOn: $settings.demoMode) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Simulated lights and sample plans").font(.headline)
                            Text("Every screen works without lights or the server. On automatically in the Simulator.")
                                .font(.footnote).foregroundStyle(Theme.dimChalk)
                        }
                    }
                    .tint(Theme.spike)
                    .frame(minHeight: Theme.minTap)

                    SectionTitle(text: "Blackmagic camera")
                    LabeledField(title: "Camera IP (optional; refine reads ISO, shutter, WB from it)") {
                        TextField("172.20.10.2", text: $settings.cameraHost)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.callout)
                    }
                    NavigationLink(value: SettingsRoute.cameraLink) {
                        Label("Camera link test", systemImage: "cable.connector")
                    }
                    .buttonStyle(OutlineButtonStyle())

                    SectionTitle(text: "Camera stream (live guide)")
                    LabeledField(title: "Stream key the camera must use") {
                        TextField("gaffer", text: $settings.streamKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.callout)
                    }
                    LabeledField(title: "Port (1935 is the RTMP default)") {
                        TextField("1935", value: $settings.rtmpPort, format: .number.grouping(.never))
                            .keyboardType(.numberPad)
                            .font(.callout)
                    }

                    SectionTitle(text: "About")
                    Text("Neewer protocol tables adapted from NeewerLite (© 2021 Xu Lian, MIT) and NeewerLite-Python (© 2021-2022 Zach Glenwright, MIT).")
                        .font(.footnote).foregroundStyle(Theme.dimChalk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.duvetyne)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { DemoBadge() } }
            .navigationDestination(for: SettingsRoute.self) { _ in CameraLinkView() }
            .onDisappear { testTask?.cancel() }
        }
    }

    private func test() {
        testTask?.cancel()
        testing = true
        result = nil
        testTask = Task {
            defer { testing = false }
            do {
                let api = try GafferAPI(baseURLString: settings.serverURL)
                let h = try await api.health()
                result = h.ok
                    ? (.success, "Connected. Server version \(h.version ?? "unknown").")
                    : (.warning, "The server answered but says it isn't healthy (ok: false). Check the server logs.")
            } catch GafferAPIError.cancelled {
                result = nil
            } catch let e as GafferAPIError {
                result = (.failure, e.userMessage)
            } catch {
                result = (.failure, "\(error.localizedDescription) Is Tailscale connected on this phone?")
            }
        }
    }
}
