import GafferKit
import SwiftUI

/// Raw advertisement data and every frame written, in hex. For working out real hardware.
struct DiagnosticsView: View {
    let lightId: String?
    @Environment(LightStore.self) private var store

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(lightsShown) { l in
                    advert(l)
                }
                if lightsShown.isEmpty && store.discovered.isEmpty {
                    Text("No lights yet. Scan on the Lights tab; every Neewer advertisement seen shows up here.")
                        .foregroundStyle(Theme.dimChalk)
                }
                if lightId == nil {
                    ForEach(store.discovered) { d in
                        AdvertBlock(title: "Not added: \(d.snapshot.name ?? "unnamed")", snapshot: d.snapshot)
                    }
                }

                HStack {
                    SectionTitle(text: "Bytes sent")
                    Spacer()
                    Button("Clear") { store.clearLog() }
                        .frame(minWidth: 60, minHeight: 44)
                        .disabled(store.log.isEmpty)
                }
                let lines = store.log.filter { lightId == nil || $0.lightId == lightId }
                if lines.isEmpty {
                    Text("Nothing sent yet.").foregroundStyle(Theme.dimChalk)
                }
                ForEach(lines.prefix(150)) { line in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(line.entry.date.formatted(date: .omitted, time: .standard))
                            Text(line.lightLabel).fontWeight(.semibold)
                            Text(line.entry.kind.rawValue)
                            Spacer()
                            Image(systemName: line.entry.error == nil ? "checkmark" : "xmark")
                                .foregroundStyle(line.entry.error == nil ? Theme.ok : Theme.fail)
                        }
                        .font(.caption)
                        .foregroundStyle(Theme.dimChalk)
                        Text(line.entry.hex)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(Theme.chalk)
                            .textSelection(.enabled)
                        if let e = line.entry.error {
                            Text(e).font(.caption).foregroundStyle(Theme.fail)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .padding(16)
        }
        .background(Theme.duvetyne)
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: report) { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Share diagnostics")
            }
        }
    }

    private var lightsShown: [ManagedLight] {
        store.activeLights.filter { lightId == nil || $0.id == lightId }
    }

    @ViewBuilder private func advert(_ l: ManagedLight) -> some View {
        if let snap = l.lastAdvertisement {
            AdvertBlock(title: l.label, snapshot: snap)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(l.label).font(Theme.tape(.headline)).foregroundStyle(Theme.chalk)
                Text(l.simulated ? "Simulated light — no advertisement." : "No advertisement captured yet. Scan with the light on.")
                    .font(.footnote).foregroundStyle(Theme.dimChalk)
            }
        }
    }

    private var report: String {
        var out = "Gaffer diagnostics \(Date().formatted())\n\n"
        for l in lightsShown {
            out += "\(l.label) — \(l.advertisedName) — model \(l.profile.model) cct=\(l.profile.cct.rawValue) power=\(l.profile.power.rawValue) hsi=\(l.profile.hsi.rawValue) mac=\(l.mac ?? "none")\n"
            if let s = l.lastAdvertisement { out += AdvertBlock.text(s) + "\n" }
        }
        out += "\nBytes sent:\n"
        for line in store.log.filter({ lightId == nil || $0.lightId == lightId }) {
            out += "\(line.entry.date.ISO8601Format()) \(line.lightLabel) \(line.entry.kind.rawValue) \(line.entry.hex)\(line.entry.error.map { " ERROR \($0)" } ?? "")\n"
        }
        return out
    }
}

struct AdvertBlock: View {
    var title: String
    var snapshot: AdvertisementSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Theme.tape(.headline)).foregroundStyle(Theme.chalk)
            Text(Self.text(snapshot))
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(Theme.chalk)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            let guesses = snapshot.macGuesses
            if !guesses.isEmpty {
                Text("Possible MAC (guess, unconfirmed): " + guesses.map(\.description).joined(separator: " or "))
                    .font(.footnote).foregroundStyle(Theme.spike)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.plot))
    }

    static func text(_ s: AdvertisementSnapshot) -> String {
        var lines = [
            "local name: \(s.localName ?? "—")",
            "peripheral name: \(s.peripheralName ?? "—")",
            "manufacturer data: \(s.manufacturerData.map { $0.hexSpaced } ?? "—")",
        ]
        if s.serviceData.isEmpty {
            lines.append("service data: —")
        } else {
            for (k, v) in s.serviceData.sorted(by: { $0.key < $1.key }) { lines.append("service data \(k): \(v.hexSpaced)") }
        }
        lines.append("service UUIDs: \(s.serviceUUIDs.isEmpty ? "—" : s.serviceUUIDs.joined(separator: ", "))")
        lines.append("RSSI: \(s.rssi) dBm   tx power: \(s.txPower.map(String.init) ?? "—")   connectable: \(s.isConnectable.map { $0 ? "yes" : "no" } ?? "—")")
        lines.append("seen: \(s.capturedAt.formatted(date: .omitted, time: .standard))")
        return lines.joined(separator: "\n")
    }
}
