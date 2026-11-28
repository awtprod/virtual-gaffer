import GafferKit
import SwiftUI

struct LightsView: View {
    @Environment(LightStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router

    var body: some View {
        @Bindable var router = router
        NavigationStack(path: $router.lightsPath) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let issue = store.bluetoothIssue, !settings.demoMode {
                            NoticeView(kind: .warning, text: issue)
                        }
                        if settings.demoMode {
                            NoticeView(kind: .info, text: "Demo mode: these lights are simulated. Turn demo mode off in Settings to use real lights.")
                        }
                        if store.activeLights.isEmpty {
                            Text("No lights yet. Switch your Neewer lights on, close the Neewer app (a light takes one connection at a time), then scan.")
                                .font(.body)
                                .foregroundStyle(Theme.dimChalk)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(store.activeLights) { light in
                            NavigationLink(value: light.id) {
                                LightRow(light: light, state: store.state(light.id), setting: store.current[light.id])
                            }
                            .buttonStyle(.plain)
                        }
                        if !store.discovered.isEmpty {
                            SectionTitle(text: "Found nearby")
                            ForEach(store.discovered) { d in
                                DiscoveredRow(found: d) { store.add(d) }
                            }
                        } else if store.isScanning {
                            HStack(spacing: 10) {
                                ProgressView().tint(Theme.spike)
                                Text("Looking for lights… (stops after 15 s)").foregroundStyle(Theme.dimChalk)
                            }
                            .padding(.top, 8)
                        }
                    }
                    .padding(16)
                }
                ActionBar {
                    if settings.demoMode {
                        Button("Add a simulated light") { store.addSimulated() }
                            .buttonStyle(SpikeButtonStyle())
                    } else if store.isScanning {
                        Button("Stop scanning") { store.stopScan() }
                            .buttonStyle(OutlineButtonStyle())
                    } else {
                        Button("Scan for lights") { store.startScan() }
                            .buttonStyle(SpikeButtonStyle())
                    }
                }
            }
            .background(Theme.duvetyne)
            .navigationTitle("Lights")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { id in LightDetailView(lightId: id) }
            .navigationDestination(for: LightsRoute.self) { route in
                switch route {
                case let .diagnostics(id): DiagnosticsView(lightId: id)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { DemoBadge() }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink("Diagnostics", value: LightsRoute.diagnostics(nil))
                }
            }
            .onDisappear { store.stopScan() }
        }
    }
}

struct LightRow: View {
    var light: ManagedLight
    var state: BLEConnectionState
    var setting: LightSetting?

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(Color.emitted(by: setting))
                .frame(width: 26, height: 26)
                .overlay(Circle().strokeBorder(Theme.plotLine, lineWidth: 1))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                TapeLabel(text: light.label)
                Text(light.profile.model + (light.profile.confidence == .guess ? " (guessed)" : ""))
                    .font(.subheadline)
                    .foregroundStyle(Theme.dimChalk)
                if let blocker = light.blocker {
                    Text(blocker).font(.footnote).foregroundStyle(Theme.spike)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            StatePill(state: state)
            Image(systemName: "chevron.right").foregroundStyle(Theme.dimChalk)
        }
        .padding(12)
        .frame(minHeight: 64)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.plot))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct StatePill: View {
    var state: BLEConnectionState

    var body: some View {
        let (text, color): (String, Color) = {
            switch state {
            case .connected: return ("On link", Theme.ok)
            case .connecting: return ("Connecting", Theme.spike)
            case .reconnecting: return ("Reconnecting", Theme.spike)
            case .disconnected: return ("Off link", Theme.dimChalk)
            case .failed: return ("Failed", Theme.fail)
            }
        }()
        Text(text)
            .font(.caption.weight(.bold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .overlay(Capsule().strokeBorder(color, lineWidth: 1.5))
            .fixedSize()
            .accessibilityLabel(state.label)
    }
}

struct DiscoveredRow: View {
    var found: DiscoveredLight
    var add: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(found.snapshot.name ?? "Unnamed").font(.headline).foregroundStyle(Theme.chalk)
                Text("\(found.profile.model)\(found.profile.confidence == .guess ? " (guessed)" : "")  ·  signal \(found.snapshot.rssi) dBm")
                    .font(.subheadline).foregroundStyle(Theme.dimChalk)
            }
            Spacer()
            Button("Add", action: add)
                .buttonStyle(SpikeButtonStyle())
                .frame(width: 84)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.plotLine, lineWidth: 1.5))
    }
}
