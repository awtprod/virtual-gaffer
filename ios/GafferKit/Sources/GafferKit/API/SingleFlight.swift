import Foundation

/// One shared call at a time: callers that arrive while it runs wait for the same result
/// instead of starting their own (the app uses it so parallel first uploads create one session).
/// `reset()` forgets the call in flight; its result then comes back with `isCurrent == false`.
@MainActor
public final class SingleFlight<Value: Sendable> {
    private var inFlight: (token: UUID, task: Task<Value, Error>)?

    public init() {}

    public var isRunning: Bool { inFlight != nil }

    public func run(_ operation: @escaping @Sendable () async throws -> Value) async throws -> (value: Value, isCurrent: Bool) {
        let flight: (token: UUID, task: Task<Value, Error>)
        if let pending = inFlight {
            flight = pending
        } else {
            flight = (UUID(), Task { try await operation() })
            inFlight = flight
        }
        do {
            let value = try await flight.task.value
            let current = inFlight?.token == flight.token
            if current { inFlight = nil }
            return (value, current)
        } catch {
            // A failure is not remembered: the next caller tries again.
            if inFlight?.token == flight.token { inFlight = nil }
            throw error
        }
    }

    public func reset() {
        inFlight = nil
    }
}
