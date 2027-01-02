import CGlowcap

public enum CallError: Error, Equatable {
    case native(Int32)
    indirect case driver(DriverFailure)
    case invalidDriverFailure
    case entropy(Int32)
    case wait(Int32)
    case incompatibleArchive
    case invalidArgument
    case unsupportedReply
    case closed
    case timedOut
}

func check(_ result: Int32) throws(CallError) {
    guard result == GLOWCAP_OK else { throw CallError.native(result) }
}

private func failureSlot() -> GlowcapDriverFailure {
    var failure = GlowcapDriverFailure()
    failure.abi_version = UInt32(GLOWCAP_DRIVER_FAILURE_ABI_VERSION)
    failure.struct_size = MemoryLayout<GlowcapDriverFailure>.stride
    return failure
}

// Only terminal teardown may change threads, once all live calls have returned.
// The driver takes exclusive ownership of the Host on successful adoption.
private struct Scope: TerminalRelease, @unchecked Sendable {
    enum Owner {
        case setup
        case host(OpaquePointer)
        case driver(OpaquePointer)
    }

    var context: OpaquePointer?
    var owner = Owner.setup
    var behavior: Behavior?

    func attempt() -> ReleaseOutcome {
        switch owner {
        case .setup: return .init(GLOWCAP_OK)
        case .host(let host): return .init(glowcap_host_release(host))
        case .driver(let loop):
            var failure = failureSlot()
            let raw = glowcap_driver_release(loop, &failure)
            return .init(raw, failure: failure)
        }
    }

    func retire() {
        if let context { glowcap_context_release(context) }
    }
}

// One owner drives the loop between explicit thread handoffs.
struct Driver: ~Copyable {
    private let scope: Scope
    let host: OpaquePointer
    let loop: OpaquePointer
    private let readiness: Int32

    private static let releases = Releases<Scope>()

    static func run<T>(_ transport: Transport = .noiseTCP, behavior: Behavior? = nil, _ body: (borrowing Driver) throws -> T) throws -> T {
        let driver = try open(transport, behavior: behavior)
        let outcome = Result { try body(driver) }
        return try finish(outcome, releasing: driver.release())
    }

    consuming func release() -> ReleaseOutcome { Self.releases.submit(scope) }

    static func open(_ transport: Transport, behavior: Behavior? = nil) throws -> Driver {
        guard archivesCompatible else { throw CallError.incompatibleArchive }
        try releases.retry()
        var scope = Scope(behavior: behavior)
        do {
            return try make(&scope, transport)
        } catch {
            let release = releases.submit(scope)
            if let cleanup = release.error { throw CleanupFailure(primary: error, cleanup: cleanup) }
            throw error
        }
    }

    private static func make(_ scope: inout Scope, _ transport: Transport) throws -> Driver {
        try check(glowcap_context_new(&scope.context))
        var host: OpaquePointer?
        // Fresh identity and independent session root, both scoped to this Host.
        try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 64) { seed in
            defer { glowcap_swift_wipe(seed.baseAddress, seed.count) }
            let status = glowcap_swift_entropy(seed.baseAddress, seed.count)
            guard status == 0 else { throw CallError.entropy(status) }
            try check(glowcap_host_new_in(scope.context, seed.baseAddress, seed.count,
                Int(GLOWCAP_DEFAULT_FRAME_CAP), 1, UInt32(GLOWCAP_DEFAULT_CODEC),
                UInt32(GLOWCAP_DEFAULT_CAPTP_VERSION), UInt32(GLOWCAP_DEFAULT_FEATURES),
                UInt32(GLOWCAP_LOCAL_TURN_BUDGET_DEFAULT), 1, &host))
            scope.owner = .host(host!)
            var options = GlowcapDriverOptions()
            options.abi_version = UInt32(GLOWCAP_DRIVER_OPTIONS_ABI_VERSION)
            options.struct_size = MemoryLayout<GlowcapDriverOptions>.stride
            options.wire_buffer_bytes = Int(GLOWCAP_DRIVER_DEFAULT_WIRE_BUFFER_BYTES)
            options.max_pending_opens = 1
            options.handshake_ms = UInt32(GLOWCAP_DRIVER_DEFAULT_HANDSHAKE_MS)
            options.listener_setup_ms = UInt32(GLOWCAP_DRIVER_DEFAULT_LISTENER_SETUP_MS)
            options.settle_ms = UInt32(GLOWCAP_DRIVER_DEFAULT_SETTLE_MS)
            var loop: OpaquePointer?
            try check(glowcap_driver_take_host(host, &options, &loop))
            scope.owner = .driver(loop!)
            try transport.install(context: scope.context!, seed: seed.baseAddress!) { provider in
                var failure = failureSlot()
                let result = glowcap_driver_add_provider(loop, &provider, &failure)
                if let error = driverError(result, failure) { throw error }
            }
        }
        guard case .driver(let loop) = scope.owner else { throw CallError.closed }
        var fd: Int32 = -1
        try check(glowcap_driver_readiness_fd(loop, &fd))
        return Driver(scope: scope, host: host!, loop: loop, readiness: fd)
    }

    func connect(_ view: UnsafePointer<GlowcapLocatorView>) throws -> OpaquePointer {
        var operation: UInt64 = 0
        try check(glowcap_driver_dial(loop, view, nil, &operation))
        let deadline = ContinuousClock.now + .milliseconds(Int(GLOWCAP_DRIVER_DEFAULT_HANDSHAKE_MS))
        return try drive(until: deadline) { event in
            if let failure = driverError(event.primary_result, event) { throw failure }
            guard event.operation_id == operation, event.kind == GLOWCAP_DRIVER_EVENT_OPENED,
                  let peer = event.session else { throw CallError.invalidDriverFailure }
            try check(glowcap_driver_session_serve(loop, peer))
            return peer
        }
    }

    func withVow<T>(_ vow: UInt64, _ body: () throws -> T) throws -> T {
        let outcome = Result { try body() }
        return try finish(outcome, releasing: .init(glowcap_host_vow_release(host, vow)))
    }

    func settle<T>(_ vow: UInt64, read: (GlowcapArgument) throws -> T) throws -> T {
        let deadline = ContinuousClock.now + .milliseconds(Int(GLOWCAP_DRIVER_DEFAULT_SETTLE_MS))
        return try drive(until: deadline) { event in
            if let error = driverError(event.primary_result, event) { throw error }
            if event.kind == GLOWCAP_DRIVER_EVENT_SESSION_CLOSED { throw CallError.closed }
            guard event.kind == GLOWCAP_DRIVER_EVENT_COMPLETION,
                  event.action.ticket == vow else { return nil }
            try check(event.action.result)
            guard event.action.kind == GLOWCAP_HOST_ACTION_SETTLE else { throw CallError.closed }
            return try read(event.action.value)
        }
    }

    // A step may drain a wake posted before it started. Check cancellation
    // after the drain, then wait directly on the driver's readiness descriptor.
    private func park(until deadline: ContinuousClock.Instant?) throws {
        var wait: Int32 = -1
        try check(glowcap_driver_step_wait_ms(loop, &wait))
        if let deadline {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw CallError.timedOut }
            let limit = Int32((remaining / .milliseconds(1)).rounded(.up))
            wait = wait < 0 ? limit : min(wait, limit)
        }
        try Task.checkCancellation()
        let status = glowcap_swift_wait(readiness, wait)
        guard status == 0 else { throw CallError.wait(status) }
    }

    // Consume borrowed payloads before the next pop. Only the driver runs I/O.
    func drive<T>(until deadline: ContinuousClock.Instant? = nil, behavior: Behavior? = nil,
                  _ visit: (borrowing GlowcapDriverEvent) throws -> T?) throws -> T {
        while true {
            try Task.checkCancellation()
            if let deadline, ContinuousClock.now >= deadline { throw CallError.timedOut }
            // Let the native step service a short exchange in one trip.
            // Bound a racing cancellation to one millisecond, then park
            // on readiness with no periodic timer while idle.
            let step = glowcap_driver_step(loop, 1)
            if let error = behavior?.releaseError { throw error }
            if step == GLOWCAP_ERR_WOULD_BLOCK {
                try park(until: deadline)
                continue
            }
            try check(step)
            var event = GlowcapDriverEvent()
            while true {
                let status = glowcap_driver_next_event(loop, &event)
                if status == GLOWCAP_ERR_WOULD_BLOCK { break }
                try check(status)
                if let result = try visit(event) { return result }
            }
        }
    }
}
