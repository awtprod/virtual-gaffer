import Foundation

/// Something that can put bytes on one light: the BLE connection, or a simulation.
/// `write` must honour Task cancellation (the queue cancels it on timeout).
public protocol LightTransport: AnyObject, Sendable {
    func write(_ bytes: [UInt8]) async throws
}

/// Monotonic clock the queue uses for spacing and timeouts (a fake one in tests).
public protocol WriteClock: Sendable {
    func now() -> Duration
    func sleep(for duration: Duration) async throws
}

public struct SystemWriteClock: WriteClock {
    private let origin = ContinuousClock.now
    public init() {}
    public func now() -> Duration { ContinuousClock.now - origin }
    public func sleep(for duration: Duration) async throws { try await Task.sleep(for: duration) }
}

public enum LightWriteError: Error, Equatable, Sendable, LocalizedError {
    case timeout
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .timeout: return "The light didn't accept the command in time. Move closer or check it's switched on, then try again."
        case .cancelled: return "Sending was cancelled."
        }
    }
}

public struct WriteLogEntry: Sendable, Identifiable, Equatable {
    public let id = UUID()
    public var date: Date
    public var kind: CommandKind
    public var bytes: [UInt8]
    /// nil = written OK.
    public var error: String?

    public var hex: String { NeewerFrame.hex(bytes) }
}

/// Per-light write queue: at least `minInterval` between writes, and newest-wins coalescing per
/// command kind (a slider drag replaces the pending frame instead of piling up).
public actor LightWriteQueue {
    public static let defaultMinInterval: Duration = .milliseconds(50)
    public static let defaultWriteTimeout: Duration = .seconds(3)

    private final class Waiter {
        var continuation: CheckedContinuation<Void, Error>?
        var result: Result<Void, Error>?

        func resolve(_ r: Result<Void, Error>) {
            if let c = continuation {
                continuation = nil
                c.resume(with: r)
            } else if result == nil {
                result = r
            }
        }
    }

    private struct Pending {
        var kind: CommandKind
        var bytes: [UInt8]
        var waiters: [Waiter]
    }

    private let transport: LightTransport
    private let clock: WriteClock
    private let minInterval: Duration
    private let writeTimeout: Duration
    private let log: (@Sendable (WriteLogEntry) -> Void)?

    private var pending: [Pending] = []
    private var lastWriteAt: Duration?
    private var pumpTask: Task<Void, Never>?
    private var generation = 0

    public init(transport: LightTransport, clock: WriteClock = SystemWriteClock(),
                minInterval: Duration = LightWriteQueue.defaultMinInterval,
                writeTimeout: Duration = LightWriteQueue.defaultWriteTimeout,
                log: (@Sendable (WriteLogEntry) -> Void)? = nil) {
        self.transport = transport
        self.clock = clock
        self.minInterval = minInterval
        self.writeTimeout = writeTimeout
        self.log = log
    }

    /// Number of frames waiting (for tests/diagnostics).
    public var pendingCount: Int { pending.count }

    /// Fire-and-forget (sliders). Failures still reach the log.
    public func submit(_ commands: [NeewerCommand]) {
        for c in commands { enqueue(c, waiter: nil) }
    }

    /// Queue and wait until every frame is written. A frame replaced by a newer one of the same
    /// kind completes with the newer frame's result.
    public func send(_ commands: [NeewerCommand]) async throws {
        let waiters = commands.map { c -> Waiter in
            let w = Waiter()
            enqueue(c, waiter: w)
            return w
        }
        var firstError: Error?
        for w in waiters {
            do {
                try await wait(w)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    /// Drop everything pending (e.g. the light disconnected). Waiters get `error`.
    public func cancelAll(_ error: Error = LightWriteError.cancelled) {
        let dropped = pending
        pending.removeAll()
        for p in dropped { p.waiters.forEach { $0.resolve(.failure(error)) } }
        pumpTask?.cancel()
        pumpTask = nil
        generation += 1
    }

    private func wait(_ w: Waiter) async throws {
        if let r = w.result { return try r.get() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            if let r = w.result {
                c.resume(with: r)
            } else {
                w.continuation = c
            }
        }
    }

    private func enqueue(_ c: NeewerCommand, waiter: Waiter?) {
        if let i = pending.firstIndex(where: { $0.kind == c.kind }) {
            pending[i].bytes = c.bytes
            if let waiter { pending[i].waiters.append(waiter) }
        } else {
            pending.append(Pending(kind: c.kind, bytes: c.bytes, waiters: waiter.map { [$0] } ?? []))
        }
        if pumpTask == nil {
            let gen = generation
            pumpTask = Task { await self.pump(generation: gen) }
        }
    }

    private func pump(generation gen: Int) async {
        while gen == generation, !pending.isEmpty {
            if let last = lastWriteAt {
                let wait = last + minInterval - clock.now()
                if wait > .zero {
                    do {
                        try await clock.sleep(for: wait)
                    } catch {
                        // Cancelled by cancelAll(): it already failed the waiters.
                        return
                    }
                }
            }
            guard gen == generation, !pending.isEmpty else { return }
            let item = pending.removeFirst()
            lastWriteAt = clock.now()
            let result: Result<Void, Error>
            do {
                try await writeWithTimeout(item.bytes)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            item.waiters.forEach { $0.resolve(result) }
            if let log {
                var message: String?
                if case let .failure(e) = result { message = e.localizedDescription }
                log(WriteLogEntry(date: Date(), kind: item.kind, bytes: item.bytes, error: message))
            }
        }
        if gen == generation { pumpTask = nil }
    }

    private func writeWithTimeout(_ bytes: [UInt8]) async throws {
        let transport = self.transport
        let clock = self.clock
        let timeout = self.writeTimeout
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await transport.write(bytes) }
            group.addTask {
                try await clock.sleep(for: timeout)
                throw LightWriteError.timeout
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }
}

/// Simulator/demo transport: accepts every frame after a short delay and remembers them.
public final class SimulatedLightTransport: LightTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _written: [[UInt8]] = []
    public let latency: Duration

    public init(latency: Duration = .milliseconds(8)) {
        self.latency = latency
    }

    public var written: [[UInt8]] {
        lock.lock(); defer { lock.unlock() }
        return _written
    }

    public func write(_ bytes: [UInt8]) async throws {
        try await Task.sleep(for: latency)
        lock.withLock { _written.append(bytes) }
    }
}
