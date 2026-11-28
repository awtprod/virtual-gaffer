import CoreBluetooth
import Foundation

public enum BLEError: Error, Equatable, Sendable, LocalizedError {
    case bluetoothUnavailable(String)
    case unknownPeripheral
    case connectTimeout
    case connectFailed(String)
    case serviceMissing
    case notConnected
    case writeFailed(String)
    case statusTimeout

    public var errorDescription: String? {
        switch self {
        case let .bluetoothUnavailable(why): return why
        case .unknownPeripheral: return "This phone hasn't seen that light yet. Switch the light on and tap Scan."
        case .connectTimeout: return "The light didn't answer within 10 s. Check it's on, not connected to another phone or the Neewer app, and closer than ~10 m."
        case let .connectFailed(why): return "Couldn't connect: \(why). Switch the light off and on, then try again."
        case .serviceMissing: return "Connected, but this device doesn't have the Neewer control service. It may not be a Neewer light (or it's a Neewer Home light, which isn't supported)."
        case .notConnected: return "The light isn't connected. Tap Connect on the Lights tab."
        case let .writeFailed(why): return "The light rejected the command: \(why)"
        case .statusTimeout: return "The light didn't report its status."
        }
    }
}

public enum BLEConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case failed(String)

    public var label: String {
        switch self {
        case .disconnected: return "Not connected"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case let .reconnecting(n): return "Reconnecting (try \(n))…"
        case let .failed(why): return why
        }
    }
}

private extension CBManagerState {
    var unavailableReason: String? {
        switch self {
        case .poweredOn: return nil
        case .poweredOff: return "Bluetooth is off. Turn it on in Control Centre."
        case .unauthorized: return "Gaffer isn't allowed to use Bluetooth. Allow it in Settings → Privacy & Security → Bluetooth."
        case .unsupported: return "This device has no Bluetooth LE (the Simulator doesn't). Demo mode uses simulated lights."
        case .resetting: return "Bluetooth is restarting. Try again in a moment."
        case .unknown: return "Bluetooth is still starting up. Try again in a moment."
        @unknown default: return "Bluetooth is unavailable."
        }
    }
}

/// Scans for, connects to and writes to Neewer lights. All callbacks arrive on the main queue.
@MainActor
public final class NeewerBLECentral: NSObject {
    nonisolated public static let scanTimeout: Duration = .seconds(15)
    nonisolated public static let connectTimeout: Duration = .seconds(10)
    nonisolated public static let maxReconnectAttempts = 5

    public var onStateChange: ((CBManagerState) -> Void)?
    public var onDiscover: ((UUID, AdvertisementSnapshot) -> Void)?
    public var onScanningChange: ((Bool) -> Void)?
    public var onConnectionChange: ((UUID, BLEConnectionState) -> Void)?
    public var onNotify: ((UUID, [UInt8]) -> Void)?

    public private(set) var isScanning = false
    public var state: CBManagerState { central.state }

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var connections: [UUID: BLELightConnection] = [:]
    private var scanStopTask: Task<Void, Never>?
    /// Lights the user wants kept connected (auto-reconnect).
    private var wanted: Set<UUID> = []
    private var reconnectTasks: [UUID: Task<Void, Never>] = [:]

    public override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    public var unavailableReason: String? { central.state.unavailableReason }

    // MARK: Scan

    /// Scans with no service filter (Neewer lights don't reliably advertise their service) and reports
    /// only names that look like Neewer lights. Stops by itself after `timeout`.
    public func startScan(timeout: Duration = NeewerBLECentral.scanTimeout) throws {
        if let why = central.state.unavailableReason { throw BLEError.bluetoothUnavailable(why) }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        setScanning(true)
        scanStopTask?.cancel()
        scanStopTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return // a newer scan or stopScan() replaced this timer
            }
            self?.stopScan()
        }
    }

    public func stopScan() {
        scanStopTask?.cancel()
        scanStopTask = nil
        if central.state == .poweredOn { central.stopScan() }
        setScanning(false)
    }

    private func setScanning(_ on: Bool) {
        guard isScanning != on else { return }
        isScanning = on
        onScanningChange?(on)
    }

    // MARK: Connect

    public func connection(for id: UUID) -> BLELightConnection? {
        guard let c = connections[id], c.isReady else { return nil }
        return c
    }

    /// Connects (bounded by `connectTimeout`) and keeps the light connected until `disconnect`.
    @discardableResult
    public func connect(_ id: UUID) async throws -> BLELightConnection {
        wanted.insert(id)
        reconnectTasks[id]?.cancel()
        reconnectTasks[id] = nil
        do {
            let c = try await connectOnce(id)
            return c
        } catch {
            wanted.remove(id)
            onConnectionChange?(id, .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
            throw error
        }
    }

    public func disconnect(_ id: UUID) {
        wanted.remove(id)
        reconnectTasks[id]?.cancel()
        reconnectTasks[id] = nil
        if let c = connections.removeValue(forKey: id) {
            c.fail(BLEError.notConnected)
            central.cancelPeripheralConnection(c.peripheral)
        }
        onConnectionChange?(id, .disconnected)
    }

    private func connectOnce(_ id: UUID) async throws -> BLELightConnection {
        if let why = central.state.unavailableReason { throw BLEError.bluetoothUnavailable(why) }
        if let existing = connections[id], existing.isReady { return existing }
        guard let peripheral = peripherals[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first else {
            throw BLEError.unknownPeripheral
        }
        peripherals[id] = peripheral
        let conn = BLELightConnection(peripheral: peripheral, central: self)
        connections[id] = conn
        onConnectionChange?(id, .connecting)
        central.connect(peripheral, options: nil)
        do {
            try await conn.waitUntilReady(timeout: Self.connectTimeout)
        } catch {
            // Only tear down the link if this attempt still owns it: a newer attempt on the same
            // peripheral (connect() during an auto-reconnect) must not be cancelled by the old one.
            if connections[id] === conn {
                connections[id] = nil
                central.cancelPeripheralConnection(peripheral)
            }
            throw error
        }
        onConnectionChange?(id, .connected)
        return conn
    }

    private func scheduleReconnect(_ id: UUID) {
        guard wanted.contains(id), reconnectTasks[id] == nil else { return }
        reconnectTasks[id] = Task { [weak self] in
            for attempt in 1...Self.maxReconnectAttempts {
                guard let self, !Task.isCancelled else { return }
                self.onConnectionChange?(id, .reconnecting(attempt: attempt))
                do {
                    _ = try await self.connectOnce(id)
                    self.reconnectTasks[id] = nil
                    return
                } catch {
                    let backoff = Duration.seconds(min(16, 1 << attempt))
                    do {
                        try await Task.sleep(for: backoff)
                    } catch {
                        return // disconnect() cancelled reconnection
                    }
                }
            }
            guard let self else { return }
            self.reconnectTasks[id] = nil
            self.wanted.remove(id)
            self.onConnectionChange?(id, .failed("Lost the light and couldn't reconnect. Check it's on and in range, then tap Connect."))
        }
    }

    fileprivate func connectionLost(_ id: UUID, error: Error?) {
        guard let c = connections.removeValue(forKey: id) else { return }
        c.fail(error ?? BLEError.notConnected)
        if wanted.contains(id) {
            scheduleReconnect(id)
        } else {
            onConnectionChange?(id, .disconnected)
        }
    }

    fileprivate func notified(_ id: UUID, _ bytes: [UInt8]) {
        onNotify?(id, bytes)
    }
}

extension NeewerBLECentral: CBCentralManagerDelegate {
    nonisolated public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            if central.state != .poweredOn {
                setScanning(false)
                for id in Array(connections.keys) {
                    connectionLost(id, error: BLEError.bluetoothUnavailable(central.state.unavailableReason ?? "Bluetooth unavailable"))
                }
            }
            onStateChange?(central.state)
        }
    }

    nonisolated public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                           advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = localName ?? peripheral.name
        guard NeewerNames.isNeewerLight(name) else { return }
        var serviceData: [String: Data] = [:]
        if let sd = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] {
            for (k, v) in sd { serviceData[k.uuidString] = v }
        }
        let uuids = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map(\.uuidString) ?? []
        let snapshot = AdvertisementSnapshot(
            localName: localName,
            peripheralName: peripheral.name,
            manufacturerData: advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
            serviceData: serviceData,
            serviceUUIDs: uuids,
            txPower: (advertisementData[CBAdvertisementDataTxPowerLevelKey] as? NSNumber)?.intValue,
            isConnectable: (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue,
            rssi: RSSI.intValue,
            capturedAt: Date())
        let id = peripheral.identifier
        MainActor.assumeIsolated {
            peripherals[id] = peripheral
            onDiscover?(id, snapshot)
        }
    }

    nonisolated public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let id = peripheral.identifier
        MainActor.assumeIsolated {
            connections[id]?.didConnect()
        }
    }

    nonisolated public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        let why = error?.localizedDescription ?? "unknown error"
        MainActor.assumeIsolated {
            connections[id]?.fail(BLEError.connectFailed(why))
        }
    }

    nonisolated public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        let why = error.map { BLEError.connectFailed($0.localizedDescription) }
        MainActor.assumeIsolated {
            connectionLost(id, error: why)
        }
    }
}

/// One connected light. Conforms to `LightTransport`; put a `LightWriteQueue` in front of it.
@MainActor
public final class BLELightConnection: NSObject, LightTransport {
    public let peripheral: CBPeripheral
    private weak var central: NeewerBLECentral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?

    private var readyWaiter: CheckedContinuation<Void, Error>?
    private var readyResult: Result<Void, Error>?
    private var writeWaiter: CheckedContinuation<Void, Error>?
    private var canSendWaiter: CheckedContinuation<Void, Error>?
    private var statusWaiter: CheckedContinuation<NeewerFrame.PowerState, Error>?

    init(peripheral: CBPeripheral, central: NeewerBLECentral) {
        self.peripheral = peripheral
        self.central = central
        super.init()
        peripheral.delegate = self
    }

    public var isReady: Bool { writeChar != nil && peripheral.state == .connected }

    /// "without response" when the characteristic allows it, else "with response".
    public var writeType: CBCharacteristicWriteType? {
        guard let c = writeChar else { return nil }
        return c.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
    }

    func waitUntilReady(timeout: Duration) async throws {
        if let r = readyResult { return try r.get() }
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return // connected (or failed) before the timeout
            }
            self?.finishReady(.failure(BLEError.connectTimeout))
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                if let r = readyResult { c.resume(with: r) } else { readyWaiter = c }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finishReady(.failure(CancellationError())) }
        }
    }

    private func finishReady(_ r: Result<Void, Error>) {
        if readyResult == nil { readyResult = r }
        if let w = readyWaiter {
            readyWaiter = nil
            w.resume(with: r)
        }
    }

    func didConnect() {
        peripheral.discoverServices([CBUUID(string: NeewerGATT.service)])
    }

    /// Fails every pending wait (disconnect, timeout, cancel).
    func fail(_ error: Error) {
        finishReady(.failure(error))
        if let w = writeWaiter { writeWaiter = nil; w.resume(throwing: error) }
        if let w = canSendWaiter { canSendWaiter = nil; w.resume(throwing: error) }
        if let w = statusWaiter { statusWaiter = nil; w.resume(throwing: error) }
        writeChar = nil
    }

    // MARK: LightTransport

    public func write(_ bytes: [UInt8]) async throws {
        guard let ch = writeChar, peripheral.state == .connected else { throw BLEError.notConnected }
        let data = Data(bytes)
        if ch.properties.contains(.writeWithoutResponse) {
            if !peripheral.canSendWriteWithoutResponse {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                        canSendWaiter = c
                    }
                } onCancel: {
                    Task { @MainActor [weak self] in
                        if let w = self?.canSendWaiter { self?.canSendWaiter = nil; w.resume(throwing: CancellationError()) }
                    }
                }
            }
            peripheral.writeValue(data, for: ch, type: .withoutResponse)
        } else {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    writeWaiter = c
                    peripheral.writeValue(data, for: ch, type: .withResponse)
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    if let w = self?.writeWaiter { self?.writeWaiter = nil; w.resume(throwing: CancellationError()) }
                }
            }
        }
    }

    /// Ask the light whether it is on (needs the notify characteristic). Bounded to 2 s.
    public func requestStatus() async throws -> NeewerFrame.PowerState {
        guard notifyChar != nil else { throw BLEError.notConnected }
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return // answered in time
            }
            if let w = self?.statusWaiter { self?.statusWaiter = nil; w.resume(throwing: BLEError.statusTimeout) }
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<NeewerFrame.PowerState, Error>) in
            statusWaiter = c
            Task { @MainActor in
                do {
                    try await self.write(NeewerFrame.statusRequest)
                } catch {
                    if let w = self.statusWaiter { self.statusWaiter = nil; w.resume(throwing: error) }
                }
            }
        }
    }
}

extension BLELightConnection: CBPeripheralDelegate {
    nonisolated public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            if let error { return fail(BLEError.connectFailed(error.localizedDescription)) }
            guard let service = peripheral.services?.first(where: { $0.uuid == CBUUID(string: NeewerGATT.service) }) else {
                return fail(BLEError.serviceMissing)
            }
            peripheral.discoverCharacteristics([CBUUID(string: NeewerGATT.writeCharacteristic),
                                                CBUUID(string: NeewerGATT.notifyCharacteristic)], for: service)
        }
    }

    nonisolated public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated {
            if let error { return fail(BLEError.connectFailed(error.localizedDescription)) }
            for ch in service.characteristics ?? [] {
                if ch.uuid == CBUUID(string: NeewerGATT.writeCharacteristic) { writeChar = ch }
                if ch.uuid == CBUUID(string: NeewerGATT.notifyCharacteristic) {
                    notifyChar = ch
                    if ch.properties.contains(.notify) { peripheral.setNotifyValue(true, for: ch) }
                }
            }
            if writeChar == nil { return fail(BLEError.serviceMissing) }
            finishReady(.success(()))
        }
    }

    nonisolated public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        let why = error?.localizedDescription
        MainActor.assumeIsolated {
            guard let w = writeWaiter else { return }
            writeWaiter = nil
            if let why { w.resume(throwing: BLEError.writeFailed(why)) } else { w.resume() }
        }
    }

    nonisolated public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            if let w = canSendWaiter { canSendWaiter = nil; w.resume() }
        }
    }

    nonisolated public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let value = characteristic.value else { return }
        let bytes = [UInt8](value)
        let id = peripheral.identifier
        MainActor.assumeIsolated {
            if let state = NeewerFrame.parseStatus(bytes), let w = statusWaiter {
                statusWaiter = nil
                w.resume(returning: state)
            }
            central?.notified(id, bytes)
        }
    }
}
