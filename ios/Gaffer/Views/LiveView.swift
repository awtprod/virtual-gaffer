import GafferKit
import SwiftUI
import UIKit

/// Step 4 setup: where the live picture comes from, the order the lights will be set in, and Start.
/// The guide itself runs full screen (LiveGuideScreen).
struct LiveView: View {
    @Environment(LiveGuideModel.self) private var live
    @Environment(ShootModel.self) private var shoot
    @Environment(LightStore.self) private var lights
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        @Bindable var live = live
        @Bindable var router = router
        VStack(spacing: 0) {
            TourScroll {
                VStack(alignment: .leading, spacing: 14) {
                    picture
                    if let rtmp = live.source as? RTMPLiveSource {
                        StreamSetupCard(source: rtmp).id("stream")
                    }
                    SectionTitle(text: "Picture from").id("source")
                    SourcePicker()
                    if live.sourceKind == .phone {
                        Text("Put the phone on a stand next to the lens, pointed at the subject, so it sees roughly what the camera sees.")
                            .font(.footnote).foregroundStyle(Theme.dimChalk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    SectionTitle(text: "Lights, in setup order").id("order")
                    OrderList()
                    if let p = live.startProblem { NoticeView(kind: .failure, text: p) }
                    if shoot.adoptedAt != nil {
                        NoticeView(kind: .success, text: "The plan now holds the values the live guide set.")
                    }
                }
                .padding(16)
            }
            ActionBar {
                Button("Start live guide") { live.startGuide() }
                    .buttonStyle(SpikeButtonStyle())
                    .disabled(shoot.plan == nil || live.source == nil)
                Button("Check a still instead") {
                    live.deactivateSource()
                    router.showStillCheck = true
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.dimChalk)
                .frame(maxWidth: .infinity, minHeight: 40)
            }
        }
        .task(id: live.sourceKind) { await live.activateSource() }
        .onDisappear {
            if !live.isGuiding && !router.showStillCheck { live.deactivateSource() }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: live.appBackgrounded()
            case .active: Task { await live.appForegrounded() }
            default: break
            }
        }
        .fullScreenCover(isPresented: $live.isGuiding) {
            LiveGuideScreen()
                .environment(live)
                .environment(lights)
                .environment(shoot)
                .environment(settings)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $router.showStillCheck, onDismiss: { Task { await live.activateSource() } }) {
            NavigationStack {
                RefineView()
                    .background(Theme.duvetyne)
                    .navigationTitle("Check a still")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) { Button("Done") { router.showStillCheck = false } }
                    }
            }
            .environment(shoot)
            .environment(lights)
            .environment(settings)
            .environment(router)
            .preferredColorScheme(.dark)
        }
    }

    private var picture: some View {
        ZStack {
            Color.black
            if let source = live.source {
                source.livePreview
            } else {
                ProgressView().tint(Theme.spike)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .bottomLeading) {
            if let problem = live.source?.problem {
                Text(problem)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.chalk)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(Theme.fail.opacity(0.85)))
                    .padding(8)
            }
        }
        .accessibilityLabel("Live picture from \(live.sourceKind.title)")
    }
}

struct SourcePicker: View {
    @Environment(LiveGuideModel.self) private var live

    var body: some View {
        VStack(spacing: 8) {
            ForEach(live.availableKinds) { kind in
                let on = kind == live.sourceKind
                Button {
                    Task { await live.choose(kind) }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: kind.symbol)
                            .font(.title3)
                            .frame(width: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(kind.title).font(.headline)
                            if on {
                                Text(kind.subtitle).font(.caption).foregroundStyle(Color.black.opacity(0.7))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                        if on { Image(systemName: "checkmark").font(.headline) }
                    }
                    .foregroundStyle(on ? Color.black : Theme.chalk)
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: Theme.minTap, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(on ? Theme.spike : Theme.plot))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
}

/// Getting the camera's stream to this phone: a live status line, "Set up the camera for me" over the
/// camera's REST API, the manual route (file + on-camera steps), and this phone's addresses — so the first
/// tethered test diagnoses itself.
struct StreamSetupCard: View {
    var source: RTMPLiveSource
    @Environment(LiveGuideModel.self) private var live
    @State private var addresses: [HostAddress] = []
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: source.status.isReceiving ? "dot.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                        .foregroundStyle(source.status.isReceiving ? Theme.ok : Theme.dimChalk)
                    Text(source.statusLine(now: ctx.date))
                        .font(.callout.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Theme.chalk)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let p = source.status.problem { NoticeView(kind: .warning, text: p) }

            CameraSetupSection()
            Divider().overlay(Theme.plotLine)
            ManualCameraSetup(expandedByDefault: live.cameraSetup.reachable == false)
            Divider().overlay(Theme.plotLine)

            Text("This phone's addresses").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.chalk)
            if addresses.isEmpty {
                NoticeView(kind: .warning, text: "No hotspot, USB or Wi-Fi network yet. Turn on Personal Hotspot and connect the camera by USB-C; its address appears here (usually 172.20.10.1).")
            }
            ForEach(addresses, id: \.address) { a in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(a.address).font(.callout.monospacedDigit()).foregroundStyle(Theme.chalk).textSelection(.enabled)
                        if a.address == live.phoneAddress()?.address {
                            Text("The camera sends here").font(.caption.weight(.semibold)).foregroundStyle(Theme.ok)
                        }
                    }
                    Spacer()
                    let hint = NetworkInterface(name: a.interface, addresses: []).hint
                    Text(hint.isEmpty ? a.interface : hint)
                        .font(.caption).foregroundStyle(Theme.dimChalk).multilineTextAlignment(.trailing)
                }
            }
            field("Stream key", source.streamKey)
            Button("Refresh addresses") { refresh() }
                .buttonStyle(OutlineButtonStyle())
            if !source.status.log.isEmpty {
                DisclosureGroup("Connection log") {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(source.status.log.suffix(12).enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced()).foregroundStyle(Theme.dimChalk)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.subheadline.weight(.semibold))
                .tint(Theme.chalk)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.plot))
        .onAppear {
            live.ensureCameraSetupMode()
            refresh()
            if live.cameraSetup.reachable == nil, !live.cameraSetup.isBusy { live.checkCamera() }
        }
        // Never leave polling running after leaving the screen.
        .onDisappear { live.cameraSetup.cancel() }
    }

    private func refresh() {
        addresses = live.hostAddresses().filter { $0.isIPv4 && StreamAddressPicker.rank($0.interface) < 9 }
        // The phone's address may have changed since the camera got its settings: look again.
        if live.cameraSetup.reachable == true, !live.cameraSetup.isBusy { live.checkCamera() }
    }

    private func field(_ title: String, _ value: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption).foregroundStyle(Theme.dimChalk)
                Text(value)
                    .font(.system(.title3, design: .monospaced).weight(.semibold))
                    .foregroundStyle(Theme.chalk)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            Button(copied == value ? "Copied" : "Copy") {
                UIPasteboard.general.string = value
                copied = value
            }
            .font(.subheadline.weight(.semibold))
            .frame(minWidth: 64, minHeight: 44)
            .accessibilityLabel("Copy \(title)")
        }
    }
}

struct OrderList: View {
    @Environment(LiveGuideModel.self) private var live
    @Environment(ShootModel.self) private var shoot

    var body: some View {
        if shoot.plan == nil {
            NoticeView(kind: .info, text: "Make a plan first (step 3). The guide sets the lights in the plan's order.")
        } else if live.order.isEmpty {
            NoticeView(kind: .info, text: "The plan doesn't use any lights. Add lights and plan again.")
        } else {
            VStack(spacing: 6) {
                ForEach(Array(live.order.enumerated()), id: \.element.placement.lightId) { i, row in
                    HStack(spacing: 10) {
                        Text("\(i + 1)").font(Theme.tape(.title3)).foregroundStyle(Theme.dimChalk).frame(width: 24)
                        Rectangle().fill(Color.emitted(by: row.placement.setting)).frame(width: 6, height: 34)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.name).font(.headline).foregroundStyle(Theme.chalk)
                            Text(row.placement.role.label).font(.caption).foregroundStyle(Theme.dimChalk)
                        }
                        Spacer()
                        Text(row.connected ? "Connected" : "Not connected, skipped")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(row.connected ? Theme.ok : Theme.fail)
                            .multilineTextAlignment(.trailing)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }
}
