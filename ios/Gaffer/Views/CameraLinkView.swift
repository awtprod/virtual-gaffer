import Darwin
import GafferKit
import SwiftUI

/// Tests, on real hardware, whether the phone can reach a USB-tethered / hotspot Blackmagic camera's REST API.
struct CameraLinkView: View {
    @Environment(AppSettings.self) private var settings
    @State private var interfaces: [NetworkInterface] = []
    @State private var host = ""
    @State private var probing = false
    @State private var results: [BlackmagicProbeResult] = []
    @State private var scanHits: [BlackmagicProbeResult]?
    @State private var scanning = false
    @State private var error: String?
    @State private var work: Task<Void, Never>?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Checks whether this phone can reach the camera's REST API (http://camera/control/api/v1/…). Turn on the camera's network control in Blackmagic Camera Setup first. Nothing is changed on the camera.")
                    .font(.footnote).foregroundStyle(Theme.dimChalk)
                    .fixedSize(horizontal: false, vertical: true)

                SectionTitle(text: "This phone's networks")
                if interfaces.isEmpty {
                    Text("No active network interfaces.").foregroundStyle(Theme.dimChalk)
                }
                ForEach(interfaces) { i in
                    HStack(alignment: .firstTextBaseline) {
                        Text(i.name).font(.headline).foregroundStyle(Theme.chalk).frame(width: 70, alignment: .leading)
                        VStack(alignment: .leading) {
                            ForEach(i.addresses, id: \.self) { Text($0).font(.callout.monospacedDigit()).foregroundStyle(Theme.chalk).textSelection(.enabled) }
                            Text(i.hint).font(.caption).foregroundStyle(Theme.dimChalk)
                        }
                    }
                }
                Button("Refresh") { interfaces = NetworkInterface.all() }
                    .buttonStyle(OutlineButtonStyle())

                SectionTitle(text: "Probe an address")
                HStack(spacing: 10) {
                    TextField("172.20.10.2", text: $host)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.title3.monospacedDigit())
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.plot))
                    Button(probing ? "…" : "Probe") { probe(host) }
                        .buttonStyle(SpikeButtonStyle())
                        .frame(width: 96)
                        .disabled(probing || host.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Button(scanning ? "Scanning 172.20.10.2–14…" : "Scan the Personal Hotspot range (172.20.10.2–14)") { scan() }
                    .buttonStyle(OutlineButtonStyle())
                    .disabled(scanning)
                if let error { NoticeView(kind: .failure, text: error) }
                if let hits = scanHits {
                    if hits.isEmpty {
                        NoticeView(kind: .warning, text: "Nothing answered HTTP in 172.20.10.2–14. Is the camera tethered and is Personal Hotspot on? Check the networks above for a 172.20.10.x address.")
                    }
                    ForEach(hits, id: \.url) { h in
                        Button {
                            let ip = URL(string: h.url)?.host ?? ""
                            host = ip
                            probe(ip)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(URL(string: h.url)?.host ?? h.url).font(.headline)
                                Text("HTTP \(h.status.map(String.init) ?? "?") on /system — tap to probe everything").font(.footnote)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(OutlineButtonStyle())
                    }
                }

                if !results.isEmpty {
                    SectionTitle(text: "Raw answers")
                    if results.contains(where: \.ok) {
                        Button("Use \(host) as the camera") { settings.cameraHost = host }
                            .buttonStyle(SpikeButtonStyle())
                    }
                    ForEach(results, id: \.url) { r in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(r.endpoint.rawValue).font(.headline).foregroundStyle(Theme.chalk)
                                Spacer()
                                Text(r.status.map { "HTTP \($0)" } ?? "no answer")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(r.ok ? Theme.ok : Theme.fail)
                            }
                            Text(r.body)
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(Theme.chalk)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.plot))
                    }
                }
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.duvetyne)
        .navigationTitle("Camera link test")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            interfaces = NetworkInterface.all()
            if host.isEmpty { host = settings.cameraHost }
        }
        .onDisappear { work?.cancel() }
    }

    private func probe(_ h: String) {
        work?.cancel()
        error = nil
        results = []
        probing = true
        work = Task {
            defer { probing = false }
            do {
                let cam = try BlackmagicCamera(host: h)
                results = await cam.probeAll()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func scan() {
        work?.cancel()
        error = nil
        scanHits = nil
        scanning = true
        work = Task {
            defer { scanning = false }
            let hits = await BlackmagicCamera.scan(hosts: BlackmagicCamera.hotspotRange)
            if !Task.isCancelled { scanHits = hits }
        }
    }
}

struct NetworkInterface: Identifiable {
    var name: String
    var addresses: [String]
    var id: String { name }

    var hint: String {
        switch name {
        case let n where n.hasPrefix("en0"): return "Wi-Fi"
        case let n where n.hasPrefix("bridge"): return "Personal Hotspot bridge (USB/Wi-Fi tether clients)"
        case let n where n.hasPrefix("en"): return "Ethernet / USB network"
        case let n where n.hasPrefix("pdp_ip"): return "Cellular"
        case let n where n.hasPrefix("utun"): return "VPN tunnel (Tailscale is one of these)"
        case let n where n.hasPrefix("ap"): return "Wi-Fi hotspot"
        default: return ""
        }
    }

    /// Up, non-loopback interfaces with their IPv4/IPv6 addresses (getifaddrs).
    static func all() -> [NetworkInterface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var byName: [String: [String]] = [:]
        var order: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }
            let flags = Int32(ifa.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let addr = ifa.pointee.ifa_addr else { continue }
            let family = addr.pointee.sa_family
            guard family == UInt8(AF_INET) || family == UInt8(AF_INET6) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = socklen_t(family == UInt8(AF_INET) ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(addr, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let name = String(cString: ifa.pointee.ifa_name)
            let address = String(cString: host)
            if byName[name] == nil { order.append(name) }
            byName[name, default: []].append(address)
        }
        return order.map { NetworkInterface(name: $0, addresses: byName[$0] ?? []) }
    }
}
