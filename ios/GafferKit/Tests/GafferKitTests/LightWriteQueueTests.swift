import XCTest
@testable import GafferKit

/// Manual clock: `sleep` suspends until `advance` moves time past the deadline.
final class TestClock: WriteClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Duration = .zero
    private var sleepers: [(id: UUID, deadline: Duration, cont: CheckedContinuation<Void, Error>)] = []

    func now() -> Duration {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    var sleeperCount: Int {
        lock.lock(); defer { lock.unlock() }
        return sleepers.count
    }

    func sleep(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    c.resume(throwing: CancellationError())
                    return
                }
                sleepers.append((id, current + duration, c))
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let mine = sleepers.filter { $0.id == id }
            sleepers.removeAll { $0.id == id }
            lock.unlock()
            mine.forEach { $0.cont.resume(throwing: CancellationError()) }
        }
    }

    func advance(by d: Duration) {
        lock.lock()
        current += d
        let due = sleepers.filter { $0.deadline <= current }
        sleepers.removeAll { $0.deadline <= current }
        lock.unlock()
        due.forEach { $0.cont.resume() }
    }
}

final class RecordingTransport: LightTransport, @unchecked Sendable {
    let clock: TestClock
    private let lock = NSLock()
    private var _writes: [(at: Duration, bytes: [UInt8])] = []
    var hang = false
    var failWith: Error?

    init(clock: TestClock) { self.clock = clock }

    var writes: [(at: Duration, bytes: [UInt8])] {
        lock.lock(); defer { lock.unlock() }
        return _writes
    }

    func write(_ bytes: [UInt8]) async throws {
        let (hang, failWith) = lock.withLock { () -> (Bool, Error?) in
            _writes.append((clock.now(), bytes))
            return (self.hang, self.failWith)
        }
        if let failWith { throw failWith }
        if hang {
            // Wait until cancelled (the queue's timeout cancels us).
            while !Task.isCancelled { await Task.yield() }
            throw CancellationError()
        }
    }
}

final class LightWriteQueueTests: XCTestCase {
    func cmd(_ kind: CommandKind, _ b: UInt8) -> NeewerCommand { NeewerCommand(kind: kind, bytes: [0x78, b]) }

    /// Spin until `cond` holds (bounded, real time) — lets the queue's task run.
    func eventually(_ what: String, timeout: TimeInterval = 2, _ cond: () async -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if await cond() { return }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("timed out waiting for: \(what)")
    }

    func testFirstWriteIsImmediateAndSliderDragCoalescesToNewest() async {
        let clock = TestClock()
        let t = RecordingTransport(clock: clock)
        let q = LightWriteQueue(transport: t, clock: clock)

        await q.submit([cmd(.cct, 1)])
        await eventually("first write") { t.writes.count == 1 }
        XCTAssertEqual(t.writes[0].at, .zero)

        // A slider drag: 20 values in quick succession.
        for v in 2...21 { await q.submit([cmd(.cct, UInt8(v))]) }
        let pending = await q.pendingCount
        XCTAssertEqual(pending, 1, "all drag values collapse into one pending frame")
        await eventually("queue sleeping for spacing") { clock.sleeperCount == 1 }
        XCTAssertEqual(t.writes.count, 1, "nothing written before 50 ms")

        clock.advance(by: .milliseconds(49))
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(t.writes.count, 1, "still nothing at 49 ms")

        clock.advance(by: .milliseconds(1))
        await eventually("second write") { t.writes.count == 2 }
        XCTAssertEqual(t.writes[1].bytes, [0x78, 21], "newest value wins")
        XCTAssertEqual(t.writes[1].at, .milliseconds(50))
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(t.writes.count, 2, "intermediate values never sent")
    }

    func testDifferentKindsKeepOrderAndSpacing() async {
        let clock = TestClock()
        let t = RecordingTransport(clock: clock)
        let q = LightWriteQueue(transport: t, clock: clock)
        await q.submit([cmd(.power, 1), cmd(.cct, 2), cmd(.hsi, 3)])
        await eventually("power written") { t.writes.count == 1 }
        for i in 1...2 {
            await eventually("sleeping before write \(i + 1)") { clock.sleeperCount == 1 }
            clock.advance(by: .milliseconds(50))
            await eventually("write \(i + 1)") { t.writes.count == i + 1 }
        }
        XCTAssertEqual(t.writes.map { $0.bytes[1] }, [1, 2, 3])
        XCTAssertEqual(t.writes.map(\.at), [.zero, .milliseconds(50), .milliseconds(100)])
    }

    func testSendWaitsAndSupersededWaiterGetsNewerResult() async throws {
        let clock = TestClock()
        let t = RecordingTransport(clock: clock)
        let q = LightWriteQueue(transport: t, clock: clock)
        await q.submit([cmd(.power, 0)])
        await eventually("first") { t.writes.count == 1 }

        let first = Task { try await q.send([cmd(.cct, 1)]) }
        await eventually("first queued") { await q.pendingCount == 1 }
        let second = Task { try await q.send([cmd(.cct, 2)]) }
        await eventually("queue sleeping") { clock.sleeperCount == 1 }
        clock.advance(by: .milliseconds(50))
        try await first.value
        try await second.value
        XCTAssertEqual(t.writes.map { $0.bytes[1] }, [0, 2])
    }

    func testWriteTimeoutSurfacesAsError() async {
        let clock = TestClock()
        let t = RecordingTransport(clock: clock)
        t.hang = true
        let q = LightWriteQueue(transport: t, clock: clock, writeTimeout: .seconds(3))
        let task = Task { try await q.send([cmd(.power, 1)]) }
        await eventually("write started and timeout armed") { t.writes.count == 1 && clock.sleeperCount == 1 }
        clock.advance(by: .seconds(3))
        do {
            try await task.value
            XCTFail("expected timeout")
        } catch {
            XCTAssertEqual(error as? LightWriteError, .timeout)
        }
    }

    func testTransportErrorReachesSenderAndLog() async {
        struct Boom: Error {}
        let clock = TestClock()
        let t = RecordingTransport(clock: clock)
        t.failWith = BLEError.notConnected
        let logged = LockedBox<[WriteLogEntry]>([])
        let q = LightWriteQueue(transport: t, clock: clock, log: { e in logged.mutate { $0.append(e) } })
        do {
            try await q.send([cmd(.power, 1)])
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? BLEError, .notConnected)
        }
        await eventually("logged") { logged.value.count == 1 }
        XCTAssertNotNil(logged.value.first?.error)
        XCTAssertEqual(logged.value.first?.hex, "78 01")
    }

    func testCancelAllFailsPendingWaiters() async {
        let clock = TestClock()
        let t = RecordingTransport(clock: clock)
        let q = LightWriteQueue(transport: t, clock: clock)
        await q.submit([cmd(.power, 0)])
        await eventually("first") { t.writes.count == 1 }
        let task = Task { try await q.send([cmd(.cct, 1)]) }
        await eventually("pending") { await q.pendingCount == 1 }
        await q.cancelAll(BLEError.notConnected)
        do {
            try await task.value
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? BLEError, .notConnected)
        }
        XCTAssertEqual(t.writes.count, 1)
    }
}

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ v: T) { _value = v }
    var value: T { lock.lock(); defer { lock.unlock() }; return _value }
    func mutate(_ f: (inout T) -> Void) { lock.lock(); f(&_value); lock.unlock() }
}
