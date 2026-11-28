import CoreBluetooth
import Foundation
import GafferKit
import Observation

/// A light the user has added. Persisted.
struct ManagedLight: Codable, Identifiable, Equatable {
    /// App-local stable UUID (the contract's `Light.id`).
    var id: String
    /// CoreBluetooth identifier (per phone; not the MAC). nil for simulated lights.
    var peripheralId: UUID?
    var advertisedName: String
    var label: String
    var profile: NeewerProfile
    /// Typed by the user (Infinity lights need it).
    var mac: String?
    var lastAdvertisement: AdvertisementSnapshot?
    var simulated: Bool

    var macAddress: MACAddress? { mac.flatMap(MACAddress.init(string:)) }

    var contractLight: Light {
        Light(id: id, name: label.trimmingCharacters(in: .whitespaces).isEmpty ? profile.model : label,
              model: profile.model, kind: profile.kind, rgb: profile.rgb, gm: profile.gm,
              cctMinK: profile.cctMinK, cctMaxK: profile.cctMaxK)
    }

    /// Why commands to this light can't be built right now, if so.
    var blocker: String? {
        if profile.needsMAC && macAddress == nil {
            return "Needs its MAC address (Infinity protocol). Enter it on this light's page."
        }
        return nil
    }
}

struct DiscoveredLight: Identifiable, Equatable {
    var id: UUID
    var snapshot: AdvertisementSnapshot
    var profile: NeewerProfile
}

struct LogLine: Identifiable, Equatable {
    let id = UUID()
    var lightId: String
    var lightLabel: String
    var entry: WriteLogEntry
}

enum SendState: Equatable {
    case sending
    case sent
    case failed(String)
}

@MainActor
@Observable
final class LightStore {
    private(set) var lights: [ManagedLight] = []
    private(set) var discovered: [DiscoveredLight] = []
    private(set) var connection: [String: BLEConnectionState] = [:]
    /// Last setting sent to each light (what it is doing now, as far as we know).
    private(set) var current: [String: LightSetting] = [:]
    private(set) var log: [LogLine] = []
    private(set) var isScanning = false
    private(set) var bluetoothIssue: String?

    var demoMode: Bool {
        didSet {
            guard demoMode != oldValue else { return }
            switchMode()
        }
    }

    @ObservationIgnored private var central: NeewerBLECentral?
    @ObservationIgnored private var queues: [String: LightWriteQueue] = [:]
    @ObservationIgnored private let defaultsKey = "gaffer.lights.v1"

    init(demoMode: Bool) {
        self.demoMode = demoMode
        load()
        switchMode()
    }

    /// Lights for the current mode (simulated in demo mode, real otherwise).
    var activeLights: [ManagedLight] { lights.filter { $0.simulated == demoMode } }

    func light(_ id: String) -> ManagedLight? { lights.first { $0.id == id } }

    func state(_ id: String) -> BLEConnectionState { connection[id] ?? .disconnected }

    // MARK: Mode

    private func switchMode() {
        queues.values.forEach { q in Task { await q.cancelAll() } }
        queues.removeAll()
        connection.removeAll()
        discovered.removeAll()
        if demoMode {
            stopScan()
            if !lights.contains(where: \.simulated) { seedDemoLights() }
            for l in activeLights {
                queues[l.id] = makeQueue(for: l, transport: SimulatedLightTransport())
                connection[l.id] = .connected
            }
            bluetoothIssue = nil
        } else {
            ensureCentral()
        }
    }

    private func seedDemoLights() {
        for d in DemoData.lights {
            var p = NeewerCatalog.profile(forAdvertisedName: d.advertisedName)
            if p.needsMAC { p.cct = .classic3 } // demo lights have no MAC; keep them usable
            lights.append(ManagedLight(id: UUID().uuidString, peripheralId: nil, advertisedName: d.advertisedName, label: d.label,
                                       profile: p, mac: nil, lastAdvertisement: nil, simulated: true))
        }
        save()
    }

    private func ensureCentral() {
        guard central == nil else { return }
        let c = NeewerBLECentral()
        c.onStateChange = { [weak self] state in
            guard let self else { return }
            self.bluetoothIssue = c.unavailableReason
            if state == .poweredOn { self.reconnectKnownLights() }
        }
        c.onScanningChange = { [weak self] on in self?.isScanning = on }
        c.onDiscover = { [weak self] id, snap in self?.discoveredAdvert(id, snap) }
        c.onConnectionChange = { [weak self] id, state in self?.connectionChanged(id, state) }
        central = c
    }

    // MARK: Scan

    func startScan() {
        guard !demoMode else { return }
        ensureCentral()
        guard let central else { return }
        do {
            discovered.removeAll()
            try central.startScan()
            bluetoothIssue = nil
        } catch {
            bluetoothIssue = error.localizedDescription
        }
    }

    func stopScan() {
        central?.stopScan()
        isScanning = false
    }

    private func discoveredAdvert(_ id: UUID, _ snap: AdvertisementSnapshot) {
        if let i = lights.firstIndex(where: { $0.peripheralId == id }) {
            lights[i].lastAdvertisement = snap
            save()
            return
        }
        let profile = NeewerCatalog.profile(forAdvertisedName: snap.name ?? "")
        if let i = discovered.firstIndex(where: { $0.id == id }) {
            discovered[i].snapshot = snap
        } else {
            discovered.append(DiscoveredLight(id: id, snapshot: snap, profile: profile))
        }
    }

    // MARK: Add / edit / remove

    @discardableResult
    func add(_ d: DiscoveredLight) -> ManagedLight {
        let name = d.snapshot.name ?? "Neewer light"
        let label = uniqueLabel(d.profile.model.isEmpty ? name : d.profile.model)
        let l = ManagedLight(id: UUID().uuidString, peripheralId: d.id, advertisedName: name, label: label,
                             profile: d.profile, mac: nil, lastAdvertisement: d.snapshot, simulated: false)
        lights.append(l)
        discovered.removeAll { $0.id == d.id }
        save()
        Task { await connect(l.id) }
        return l
    }

    func addSimulated() {
        let p = NeewerCatalog.profile(forModel: "RGB660 PRO")
        let l = ManagedLight(id: UUID().uuidString, peripheralId: nil, advertisedName: "SIM-RGB660 PRO", label: uniqueLabel("Panel"),
                             profile: p, mac: nil, lastAdvertisement: nil, simulated: true)
        lights.append(l)
        queues[l.id] = makeQueue(for: l, transport: SimulatedLightTransport())
        connection[l.id] = .connected
        save()
    }

    private func uniqueLabel(_ base: String) -> String {
        let taken = Set(lights.map(\.label))
        if !taken.contains(base) { return base }
        var n = 2
        while taken.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    func update(_ id: String, _ change: (inout ManagedLight) -> Void) {
        guard let i = lights.firstIndex(where: { $0.id == id }) else { return }
        change(&lights[i])
        save()
    }

    func remove(_ id: String) {
        if let l = light(id), let pid = l.peripheralId { central?.disconnect(pid) }
        if let q = queues.removeValue(forKey: id) { Task { await q.cancelAll() } }
        lights.removeAll { $0.id == id }
        connection[id] = nil
        current[id] = nil
        save()
    }

    // MARK: Connect

    func connect(_ id: String) async {
        guard let l = light(id) else { return }
        if l.simulated {
            connection[id] = .connected
            return
        }
        guard let pid = l.peripheralId else { return }
        ensureCentral()
        guard let central else { return }
        do {
            try await central.connect(pid)
        } catch {
            connection[id] = .failed(error.localizedDescription)
        }
    }

    func disconnect(_ id: String) {
        guard let l = light(id), let pid = l.peripheralId else { return }
        central?.disconnect(pid)
    }

    private func reconnectKnownLights() {
        for l in activeLights where l.peripheralId != nil && state(l.id) == .disconnected {
            Task { await connect(l.id) }
        }
    }

    private func connectionChanged(_ pid: UUID, _ state: BLEConnectionState) {
        guard let l = lights.first(where: { $0.peripheralId == pid }) else { return }
        connection[l.id] = state
        switch state {
        case .connected:
            if let conn = central?.connection(for: pid) {
                if let old = queues[l.id] { Task { await old.cancelAll(BLEError.notConnected) } }
                queues[l.id] = makeQueue(for: l, transport: conn)
            }
        case .disconnected, .failed, .reconnecting:
            if let q = queues.removeValue(forKey: l.id) { Task { await q.cancelAll(BLEError.notConnected) } }
        case .connecting:
            break
        }
    }

    private func makeQueue(for l: ManagedLight, transport: LightTransport) -> LightWriteQueue {
        let id = l.id
        return LightWriteQueue(transport: transport, log: { [weak self] entry in
            Task { @MainActor in self?.appendLog(id, entry) }
        })
    }

    private func appendLog(_ id: String, _ entry: WriteLogEntry) {
        log.insert(LogLine(lightId: id, lightLabel: light(id)?.label ?? "?", entry: entry), at: 0)
        if log.count > 300 { log.removeLast(log.count - 300) }
    }

    func clearLog() { log.removeAll() }

    // MARK: Send

    /// Sends a complete setting and waits until the light accepted it. Connects first if needed.
    func apply(_ setting: LightSetting, to id: String) async throws {
        guard let l = light(id) else { throw StoreError.unknownLight }
        let commands = try NeewerEncoder.commands(for: setting, profile: l.profile, mac: l.macAddress)
        let q = try await queue(for: l)
        try await q.send(commands)
        current[id] = try NeewerEncoder.clamp(setting, to: l.profile)
    }

    /// Fire-and-forget for sliders: coalesced by the write queue.
    func submit(_ setting: LightSetting, to id: String) throws {
        guard let l = light(id) else { throw StoreError.unknownLight }
        let commands = try NeewerEncoder.commands(for: setting, profile: l.profile, mac: l.macAddress)
        guard let q = queues[id] else { throw BLEError.notConnected }
        current[id] = try NeewerEncoder.clamp(setting, to: l.profile)
        Task { await q.submit(commands) }
    }

    /// Flashes the light (off/on three times) then restores what it was doing.
    func identify(_ id: String) async throws {
        guard let l = light(id) else { throw StoreError.unknownLight }
        let q = try await queue(for: l)
        let off = try NeewerFrame.power(false, variant: l.profile.power, mac: l.macAddress)
        let on = try NeewerFrame.power(true, variant: l.profile.power, mac: l.macAddress)
        for _ in 0..<3 {
            try await q.send([NeewerCommand(kind: .power, bytes: off)])
            try await Task.sleep(for: .milliseconds(350))
            try await q.send([NeewerCommand(kind: .power, bytes: on)])
            try await Task.sleep(for: .milliseconds(350))
        }
        if let s = current[id] { try await apply(s, to: id) }
    }

    private func queue(for l: ManagedLight) async throws -> LightWriteQueue {
        if let q = queues[l.id] { return q }
        if l.simulated {
            let q = makeQueue(for: l, transport: SimulatedLightTransport())
            queues[l.id] = q
            return q
        }
        await connect(l.id)
        if let q = queues[l.id] { return q }
        if case let .failed(why) = state(l.id) { throw StoreError.connect(why) }
        throw BLEError.notConnected
    }

    /// Settings of every active light, as the contract's `lightStates`.
    func lightStates() -> [LightSetting] {
        activeLights.compactMap { current[$0.id] }
    }

    // MARK: Persistence

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return }
        do {
            lights = try JSONDecoder().decode([ManagedLight].self, from: data)
        } catch {
            bluetoothIssue = "Saved lights couldn't be read (\(error.localizedDescription)); add them again."
        }
    }

    private func save() {
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(lights), forKey: defaultsKey)
        } catch {
            bluetoothIssue = "Couldn't save lights: \(error.localizedDescription)"
        }
    }
}

enum StoreError: Error, LocalizedError {
    case unknownLight
    case connect(String)

    var errorDescription: String? {
        switch self {
        case .unknownLight: return "That light isn't in your list any more. Re-plan with your current lights."
        case let .connect(why): return why
        }
    }
}
