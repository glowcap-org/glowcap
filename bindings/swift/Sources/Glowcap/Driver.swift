import CGlowcap

public enum CallError: Error, Equatable {
    case native(Int32)
    case invalidArgument
    case unsupportedReply
    case closed
    case timedOut
}

func check(_ result: Int32) throws {
    guard result == GLOWCAP_OK else { throw CallError.native(result) }
}

private func failureSlot() -> GlowcapDriverFailure {
    var failure = GlowcapDriverFailure()
    failure.abi_version = UInt32(GLOWCAP_DRIVER_FAILURE_ABI_VERSION)
    failure.struct_size = MemoryLayout<GlowcapDriverFailure>.stride
    return failure
}

// A synchronous scope keeps all driver verbs, including teardown, on one thread.
struct Driver: ~Copyable {
    let host: OpaquePointer
    let loop: OpaquePointer

    static func run<T>(_ body: (borrowing Driver) throws -> T) throws -> T {
        var context: OpaquePointer?
        try check(glowcap_context_new(&context))
        defer { glowcap_context_release(context) }
        var config = GlowcapTcpConfig()
        config.profiles = GLOWCAP_TCP_PROFILE_NOISE_TCP
        var tcp: OpaquePointer?
        try check(glowcap_tcp_netlayer_new_in(context, &config, &tcp))
        defer { glowcap_tcp_netlayer_release(tcp) }
        var provider = GlowcapTransportProvider()
        try check(glowcap_tcp_transport_provider(tcp, &provider))

        var host: OpaquePointer?
        let seed = (0..<64).map { _ in UInt8.random(in: .min ... .max) }
        try check(glowcap_host_new_in(context, seed, seed.count, Int(GLOWCAP_DEFAULT_FRAME_CAP), 1,
            UInt32(GLOWCAP_DEFAULT_CODEC), UInt32(GLOWCAP_DEFAULT_CAPTP_VERSION),
            UInt32(GLOWCAP_DEFAULT_FEATURES), UInt32(GLOWCAP_LOCAL_TURN_BUDGET_DEFAULT), 1, &host))
        var options = GlowcapDriverOptions()
        options.abi_version = UInt32(GLOWCAP_DRIVER_OPTIONS_ABI_VERSION)
        options.struct_size = MemoryLayout<GlowcapDriverOptions>.stride
        options.wire_buffer_bytes = Int(GLOWCAP_DRIVER_DEFAULT_WIRE_BUFFER_BYTES)
        options.max_pending_opens = 1
        options.handshake_ms = UInt32(GLOWCAP_DRIVER_DEFAULT_HANDSHAKE_MS)
        options.listener_setup_ms = UInt32(GLOWCAP_DRIVER_DEFAULT_LISTENER_SETUP_MS)
        options.settle_ms = UInt32(GLOWCAP_DRIVER_DEFAULT_SETTLE_MS)
        var loop: OpaquePointer?
        do {
            try check(glowcap_driver_take_host(host, &options, &loop))
        } catch {
            glowcap_host_release(host)
            throw error
        }
        var failure = failureSlot()
        let outcome = Result {
            try check(glowcap_driver_add_provider(loop, &provider, &failure))
            return try body(Driver(host: host!, loop: loop!))
        }
        let released = glowcap_driver_release(loop, &failure)
        let answer = try outcome.get()
        try check(glowcap_release_result_code(released))
        return answer
    }

    func settle<T>(_ vow: UInt64, read: (GlowcapArgument) throws -> T) throws -> T {
        let deadline = ContinuousClock.now + .milliseconds(Int(GLOWCAP_DRIVER_DEFAULT_SETTLE_MS))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let step = glowcap_driver_step(loop, 50)
            if step == GLOWCAP_ERR_WOULD_BLOCK { continue }
            try check(step)
            var event = GlowcapDriverEvent()
            while true {
                let status = glowcap_driver_next_event(loop, &event)
                if status == GLOWCAP_ERR_WOULD_BLOCK { break }
                try check(status)
                try check(event.primary_result)
                if event.kind == GLOWCAP_DRIVER_EVENT_SESSION_CLOSED { throw CallError.closed }
                guard event.kind == GLOWCAP_DRIVER_EVENT_COMPLETION,
                      event.action.ticket == vow else { continue }
                try check(event.action.result)
                guard event.action.kind == GLOWCAP_HOST_ACTION_SETTLE else { throw CallError.closed }
                // The next event invalidates borrowed payloads.
                return try read(event.action.value)
            }
        }
        throw CallError.timedOut
    }
}
