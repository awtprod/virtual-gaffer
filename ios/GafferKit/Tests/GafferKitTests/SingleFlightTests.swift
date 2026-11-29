import XCTest
@testable import GafferKit

/// The shared create-session call (review finding VG-03): parallel first uploads must not
/// each create their own session.
@MainActor
final class SingleFlightTests: XCTestCase {
    /// Counts calls; each call waits until `release()` so callers can pile up behind it.
    private actor SlowCreator {
        var calls = 0
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func create() async -> String {
            calls += 1
            let n = calls
            await withCheckedContinuation { waiters.append($0) }
            return "sess_\(n)"
        }
        func release() {
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
        func pending() -> Int { waiters.count }
    }

    private func waitForPending(_ c: SlowCreator, _ n: Int) async {
        for _ in 0..<500 where await c.pending() < n { try? await Task.sleep(for: .milliseconds(2)) }
    }

    func testParallelCallersShareOneCall() async throws {
        let flight = SingleFlight<String>()
        let creator = SlowCreator()
        let first = Task { try await flight.run { await creator.create() } }
        await waitForPending(creator, 1)
        let second = Task { try await flight.run { await creator.create() } }
        try await Task.sleep(for: .milliseconds(20)) // the second caller is waiting too
        await creator.release()
        let a = try await first.value
        let b = try await second.value
        XCTAssertEqual(a.value, "sess_1")
        XCTAssertEqual(b.value, "sess_1", "both uploads land in the same session")
        let calls = await creator.calls
        XCTAssertEqual(calls, 1, "one create request")
        XCTAssertTrue(a.isCurrent || b.isCurrent)
        XCTAssertFalse(flight.isRunning)
    }

    func testFailureIsNotRememberedAndCanBeRetried() async throws {
        struct Boom: Error {}
        let flight = SingleFlight<String>()
        do {
            _ = try await flight.run { throw Boom() }
            XCTFail("expected error")
        } catch is Boom {}
        XCTAssertFalse(flight.isRunning)
        let r = try await flight.run { "sess_2" }
        XCTAssertEqual(r.value, "sess_2")
        XCTAssertTrue(r.isCurrent)
    }

    func testResetMakesTheOldCallStale() async throws {
        let flight = SingleFlight<String>()
        let creator = SlowCreator()
        let old = Task { try await flight.run { await creator.create() } }
        await waitForPending(creator, 1)
        flight.reset() // new shoot or another server
        let fresh = Task { try await flight.run { await creator.create() } }
        await waitForPending(creator, 2)
        await creator.release()
        let o = try await old.value
        let f = try await fresh.value
        XCTAssertFalse(o.isCurrent, "a session from before the reset is not adopted")
        XCTAssertTrue(f.isCurrent)
        XCTAssertNotEqual(o.value, f.value)
    }
}
