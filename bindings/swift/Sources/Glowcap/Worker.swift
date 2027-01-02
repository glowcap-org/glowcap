import CGlowcap
import Dispatch
import Synchronization

// A separate serial queue per driver keeps blocking native waits off Swift's
// cooperative pool. A queue can change threads between jobs, so each live
// client operation detaches the driver before returning to Swift.
private final class DriverExecutor: SerialExecutor {
    private let queue = DispatchQueue(label: "glowcap.driver")

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedSerialExecutor()) }
    }
}

actor Worker {
    private let executor = DriverExecutor()
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    // The only cross-thread driver verb is wake. Disarm under the same
    // lock so teardown cannot race a cancellation already inside the C call.
    private struct Wake: @unchecked Sendable {
        let loop: OpaquePointer
    }
    private nonisolated let parked = Mutex<Wake?>(nil)

    func run<T: Sendable>(_ operation: @Sendable (isolated Worker) throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try operation(self)
        } onCancel: {
            self.parked.withLock { wake in
                if let wake { _ = glowcap_driver_wake(wake.loop) }
            }
        }
    }

    func interruptible<T>(_ loop: OpaquePointer, _ body: () throws -> T) rethrows -> T {
        parked.withLock { $0 = Wake(loop: loop) }
        defer { parked.withLock { $0 = nil } }
        return try body()
    }

    private var driver: Driver?
    private var target: GlowcapReference?

    func connect(_ publication: Publication) throws {
        try publication.withLocator { view in
            let driver = try Driver.open(publication.transport)
            try perform(driver) { target = try publication.fetch(on: $0, at: view) }
        }
    }

    func call(_ method: String, _ arguments: [String]) throws -> Reply {
        guard let target else { throw CallError.closed }
        try Task.checkCancellation()
        try Driver.validate(method, arguments)
        guard let driver = driver.take() else { throw CallError.closed }
        return try perform(driver) { try $0.send(target, method, arguments) }
    }

    // Only a successful handoff can leave a live driver for another job.
    // On failure, release both handles on this thread before throwing.
    private func perform<T>(_ active: consuming Driver, _ body: (borrowing Driver) throws -> T) throws -> T {
        do {
            let value = try interruptible(active.loop) { try body(active) }
            try check(glowcap_driver_detach_thread(active.loop))
            driver = consume active
            return value
        } catch {
            driver = consume active
            return try close().finish(.failure(error))
        }
    }

    func close() -> Teardown {
        guard let driver = driver.take() else { return Teardown() }
        let reference = target.map { ref in
            var owned = ref
            return ReleaseOutcome(glowcap_host_ref_release(driver.host, &owned, 1))
        }
        target = nil
        return Teardown(reference: reference, driver: driver.release())
    }
}

struct Teardown {
    var reference: ReleaseOutcome?
    var driver: ReleaseOutcome?

    func finish<T>(_ outcome: Result<T, any Error>) throws -> T {
        var result = outcome
        if let reference { result = Result { try Glowcap.finish(outcome, releasing: reference) } }
        if let driver { return try Glowcap.finish(result, releasing: driver) }
        return try result.get()
    }
}
