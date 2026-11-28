import GafferKit
import SwiftUI

struct LightDetailView: View {
    let lightId: String
    @Environment(LightStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var power = true
    @State private var mode: LightMode = .cct
    @State private var brightness: Double = 50
    @State private var kelvin: Double = 5600
    @State private var gm: Double = 0
    @State private var hue: Double = 0
    @State private var saturation: Double = 100
    @State private var message: (NoticeView.Kind, String)?
    @State private var busy = false
    @State private var macText = ""
    @State private var confirmRemove = false
    @State private var loaded = false

    var body: some View {
        if let light = store.light(lightId) {
            content(light)
        } else {
            Text("This light was removed.").foregroundStyle(Theme.dimChalk)
        }
    }

    private func content(_ light: ManagedLight) -> some View {
        let state = store.state(lightId)
        return TourScroll {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    TapeLabel(text: light.label)
                    Spacer()
                    StatePill(state: state)
                }
                if case let .failed(why) = state { NoticeView(kind: .failure, text: why) }
                if let blocker = light.blocker { NoticeView(kind: .warning, text: blocker) }
                if let message { NoticeView(kind: message.0, text: message.1) }

                HStack(spacing: 10) {
                    if !light.simulated {
                        if state == .connected {
                            Button("Disconnect") { store.disconnect(lightId) }
                                .buttonStyle(OutlineButtonStyle())
                        } else {
                            Button(state == .connecting ? "Connecting…" : "Connect") {
                                Task { await store.connect(lightId) }
                            }
                            .buttonStyle(OutlineButtonStyle())
                            .disabled(state == .connecting)
                        }
                    }
                    Button {
                        Task { await run("Flashed \(light.label) three times.") { try await store.identify(lightId) } }
                    } label: {
                        Label("Identify", systemImage: "light.beacon.max")
                    }
                    .buttonStyle(SpikeButtonStyle())
                    .disabled(busy)
                }

                SectionTitle(text: "Control").id("control")
                controls(light)

                SectionTitle(text: "Setup").id("setup")
                setup(light)

                SectionTitle(text: "MAC address").id("mac")
                macSection(light)

                NavigationLink(value: LightsRoute.diagnostics(lightId)) {
                    Label("Diagnostics: advertisement and bytes sent", systemImage: "waveform.path.ecg")
                }
                .buttonStyle(OutlineButtonStyle())

                Button("Remove this light", role: .destructive) { confirmRemove = true }
                    .buttonStyle(OutlineButtonStyle(tint: Theme.fail))
                    .padding(.top, 8)
            }
            .padding(16)
        }
        .background(Theme.duvetyne)
        .navigationTitle(light.label)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .confirmationDialog("Remove \(light.label)? You can add it again with Scan.", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                store.remove(lightId)
                dismiss()
            }
        }
        .onAppear { if !loaded { load(light); loaded = true } }
    }

    // MARK: Control

    @ViewBuilder private func controls(_ light: ManagedLight) -> some View {
        let p = light.profile
        Toggle(isOn: $power) {
            Text("Power").font(.headline)
        }
        .toggleStyle(.switch)
        .tint(Theme.spike)
        .frame(minHeight: Theme.minTap)
        .onChange(of: power) { _, _ in push(light) }

        if p.rgb {
            Picker("Mode", selection: $mode) {
                Text("White (CCT)").tag(LightMode.cct)
                Text("Colour (HSI)").tag(LightMode.hsi)
            }
            .pickerStyle(.segmented)
            .frame(minHeight: 44)
            .onChange(of: mode) { _, _ in push(light) }
        }

        BigSlider(title: "Brightness", value: $brightness, range: 0...100, step: 1, unit: "%") { push(light) }
        if mode == .cct || !p.rgb {
            BigSlider(title: "Colour temperature", value: $kelvin, range: Double(p.cctMinK)...Double(max(p.cctMaxK, p.cctMinK + 100)),
                      step: 100, unit: "K",
                      track: LinearGradient(colors: [.kelvin(p.cctMinK), .kelvin(p.cctMaxK)], startPoint: .leading, endPoint: .trailing)) {
                push(light)
            }
            if p.gm {
                BigSlider(title: "Green / magenta", value: $gm, range: -50...50, step: 1, unit: "",
                          track: LinearGradient(colors: [.green, .white, Color(red: 1, green: 0, blue: 1)], startPoint: .leading, endPoint: .trailing)) {
                    push(light)
                }
            }
        } else {
            BigSlider(title: "Hue", value: $hue, range: 0...360, step: 1, unit: "°",
                      track: LinearGradient(colors: stride(from: 0.0, through: 1.0, by: 1 / 6).map { Color(hue: $0, saturation: 1, brightness: 1) },
                                            startPoint: .leading, endPoint: .trailing)) {
                push(light)
            }
            BigSlider(title: "Saturation", value: $saturation, range: 0...100, step: 1, unit: "%") { push(light) }
        }
    }

    private var setting: LightSetting {
        LightSetting(lightId: lightId, power: power, mode: mode, brightness: Int(brightness),
                     cctK: mode == .cct ? Int(kelvin) : nil, gm: mode == .cct ? Int(gm) : nil,
                     hue: mode == .hsi ? Int(hue) : nil, saturation: mode == .hsi ? Int(saturation) : nil)
    }

    private func push(_ light: ManagedLight) {
        guard loaded else { return }
        do {
            try store.submit(setting, to: lightId)
            if case .failure = message?.0 { message = nil }
        } catch {
            message = (.failure, error.localizedDescription)
        }
    }

    private func load(_ light: ManagedLight) {
        macText = light.mac ?? ""
        let p = light.profile
        if let s = store.current[lightId] {
            power = s.power
            mode = p.rgb ? s.mode : .cct
            brightness = Double(s.brightness)
            kelvin = Double(s.cctK ?? 5600)
            gm = Double(s.gm ?? 0)
            hue = Double(s.hue ?? 0)
            saturation = Double(s.saturation ?? 100)
        }
        kelvin = min(Double(p.cctMaxK), max(Double(p.cctMinK), kelvin))
    }

    private func run(_ success: String, _ op: @escaping () async throws -> Void) async {
        busy = true
        defer { busy = false }
        do {
            try await op()
            message = (.success, success)
        } catch {
            message = (.failure, error.localizedDescription)
        }
    }

    // MARK: Setup

    @ViewBuilder private func setup(_ light: ManagedLight) -> some View {
        let p = light.profile
        LabeledField(title: "Name") {
            TextField("Big panel", text: Binding(get: { light.label }, set: { v in store.update(lightId) { $0.label = v } }))
                .font(.title3)
        }
        Text("Advertised as \(light.advertisedName)")
            .font(.footnote)
            .foregroundStyle(Theme.dimChalk)

        Menu {
            ForEach(NeewerCatalog.pickerModels, id: \.self) { m in
                Button(m) {
                    store.update(lightId) {
                        var np = NeewerCatalog.profile(forModel: m)
                        np.confidence = .userSet
                        $0.profile = np
                    }
                }
            }
        } label: {
            HStack {
                Text("Model").foregroundStyle(Theme.dimChalk)
                Spacer()
                Text(p.model + (p.confidence == .guess ? " (guessed)" : "")).font(.headline).foregroundStyle(Theme.chalk)
                Image(systemName: "chevron.up.chevron.down").foregroundStyle(Theme.dimChalk)
            }
            .frame(minHeight: Theme.minTap)
            .padding(.horizontal, 12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.plot))
        }

        NoticeView(kind: .info, text: "Protocol settings come from open-source Neewer tables (NeewerLite, NeewerLite-Python), which disagree for some models. If the light ignores a command, try another variant here." + (p.note.map { "\n\n\($0)" } ?? ""))

        enumPicker("White (CCT) command", selection: p.cct, options: CCTVariant.allCases, label: \.label) { v in edit { $0.cct = v } }
        enumPicker("Power command", selection: p.power, options: FrameVariant.allCases, label: \.label) { v in edit { $0.power = v } }
        if p.rgb {
            enumPicker("Colour (HSI) command", selection: p.hsi, options: FrameVariant.allCases, label: \.label) { v in edit { $0.hsi = v } }
        }
        Toggle("Has RGB colour", isOn: Binding(get: { p.rgb }, set: { v in edit { $0.rgb = v } }))
            .frame(minHeight: Theme.minTap).tint(Theme.spike)
        Toggle("Has green/magenta", isOn: Binding(get: { p.gm }, set: { v in edit { $0.gm = v } }))
            .frame(minHeight: Theme.minTap).tint(Theme.spike)
        if p.gm && p.cct == .classic5 {
            enumPicker("GM byte", selection: p.gmEncoding, options: GMEncoding.allCases, label: \.label) { v in edit { $0.gmEncoding = v } }
        }
        Stepper(value: Binding(get: { p.cctMinK }, set: { v in edit { $0.cctMinK = min(v, $0.cctMaxK - 100) } }), in: 1700...10000, step: 100) {
            HStack { Text("Warmest"); Spacer(); Text("\(p.cctMinK) K").monospacedDigit().foregroundStyle(Theme.chalk) }
        }
        .frame(minHeight: Theme.minTap)
        Stepper(value: Binding(get: { p.cctMaxK }, set: { v in edit { $0.cctMaxK = max(v, $0.cctMinK + 100) } }), in: 2000...12000, step: 100) {
            HStack { Text("Coolest"); Spacer(); Text("\(p.cctMaxK) K").monospacedDigit().foregroundStyle(Theme.chalk) }
        }
        .frame(minHeight: Theme.minTap)
    }

    private func edit(_ change: @escaping (inout NeewerProfile) -> Void) {
        store.update(lightId) {
            change(&$0.profile)
            $0.profile.confidence = .userSet
        }
        if let p = store.light(lightId)?.profile {
            if !p.rgb { mode = .cct }
            kelvin = min(Double(p.cctMaxK), max(Double(p.cctMinK), kelvin))
        }
    }

    private func enumPicker<T: Hashable>(_ title: String, selection: T, options: [T], label: KeyPath<T, String>,
                                         set: @escaping (T) -> Void) -> some View {
        Menu {
            ForEach(options, id: \.self) { o in
                Button(o[keyPath: label]) { set(o) }
            }
        } label: {
            HStack {
                Text(title).foregroundStyle(Theme.dimChalk).multilineTextAlignment(.leading)
                Spacer()
                Text(selection[keyPath: label]).font(.headline).foregroundStyle(Theme.chalk).multilineTextAlignment(.trailing)
                Image(systemName: "chevron.up.chevron.down").foregroundStyle(Theme.dimChalk)
            }
            .frame(minHeight: Theme.minTap)
            .padding(.horizontal, 12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.plot))
        }
    }

    // MARK: MAC

    @ViewBuilder private func macSection(_ light: ManagedLight) -> some View {
        Text(light.profile.needsMAC
             ? "This light's protocol puts its Bluetooth MAC in every command, and iPhones can't read it. It's printed on the light's label, or shown in the Neewer app's device info."
             : "Only needed for Infinity-protocol lights. Leave empty otherwise.")
            .font(.footnote)
            .foregroundStyle(Theme.dimChalk)
            .fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 10) {
            TextField("AA:BB:CC:DD:EE:FF", text: $macText)
                .font(.title3.monospacedDigit())
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.plot))
            Button("Save") { saveMAC() }
                .buttonStyle(SpikeButtonStyle())
                .frame(width: 84)
        }
        let guesses = light.lastAdvertisement?.macGuesses ?? []
        if !guesses.isEmpty {
            Text("Guesses from this light's advertisement — unconfirmed; try one and see if the light responds:")
                .font(.footnote).foregroundStyle(Theme.spike)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(guesses, id: \.self) { g in
                Button("Use guess \(g.description)") { macText = g.description; saveMAC() }
                    .buttonStyle(OutlineButtonStyle())
            }
        }
    }

    private func saveMAC() {
        let t = macText.trimmingCharacters(in: .whitespaces)
        if t.isEmpty {
            store.update(lightId) { $0.mac = nil }
            message = (.info, "MAC cleared.")
            return
        }
        guard let mac = MACAddress(string: t) else {
            message = (.failure, "That isn't a MAC address. It should be six pairs of hex digits, like AA:BB:CC:DD:EE:FF.")
            return
        }
        macText = mac.description
        store.update(lightId) { $0.mac = mac.description }
        message = (.success, "MAC saved: \(mac.description).")
    }
}

struct LabeledField<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline).foregroundStyle(Theme.dimChalk)
            content
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.plot))
        }
    }
}

/// Tall slider row: title and value above, thick track with an optional colour gradient.
struct BigSlider: View {
    var title: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double
    var unit: String
    var track: LinearGradient? = nil
    var onChange: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.headline).foregroundStyle(Theme.chalk)
                Spacer()
                Text("\(Int(value))\(unit.isEmpty ? "" : " \(unit)")")
                    .font(.title3.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Theme.chalk)
            }
            Slider(value: $value, in: range, step: step)
                .tint(track == nil ? Theme.spike : .clear)
                .background(alignment: .center) {
                    if let track {
                        Capsule().fill(track).frame(height: 6)
                    }
                }
                .frame(minHeight: 44)
                .onChange(of: value) { _, _ in onChange() }
                .accessibilityLabel(title)
                .accessibilityValue("\(Int(value)) \(unit)")
        }
    }
}
