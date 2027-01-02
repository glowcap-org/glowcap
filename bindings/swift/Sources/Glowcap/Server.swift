import CGlowcap

/// An asynchronous listener. The Host serializes calls to the published behavior.
/// A thrown error breaks the remote answer without exposing the error text.
public struct Server: Sendable, CustomStringConvertible, CustomReflectable {
    public typealias Handler = @Sendable (String, [String]) throws -> String
    private let name: [UInt8]
    private let transport: Transport
    private let handle: Handler

    public var description: String { "Server(redacted)" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    public init(name: [UInt8], transport: Transport = .noiseTCP, handle: @escaping Handler) {
        self.name = name
        self.transport = transport
        self.handle = handle
    }

    /// By default, keep listening after a clean close and throw on failure.
    /// Return false from continueAfterSession to retire all sessions and stop.
    public func serve(at address: String? = nil,
                      ready: @Sendable (String) throws -> Void,
                      continueAfterSession: @Sendable (CallError?) throws -> Bool = { failure in
                          if let failure { throw failure }
                          return true
                      }) async throws {
        try await Worker().run { worker in
            try listen(on: worker, at: address, ready: ready, continueAfterSession: continueAfterSession)
        }
    }

    private func listen(on worker: isolated Worker, at address: String?, ready: (String) throws -> Void,
                        continueAfterSession: (CallError?) throws -> Bool) throws {
        try Task.checkCancellation()
        guard !name.isEmpty else { throw CallError.invalidArgument }
        let bind = Array(try transport.bindAddress(address).utf8)
        let behavior = Behavior(handle)
        try Driver.run(transport, behavior: behavior) { driver in
            try behavior.publish(on: driver.host, name: name)
            var listener: UInt64 = 0
            let symbol = Array(transport.symbol.utf8)
            try check(glowcap_driver_listen(driver.loop, symbol, symbol.count, bind, bind.count, nil, &listener))
            try worker.interruptible(driver.loop) {
                try serveSessions(driver, listener: listener, behavior: behavior,
                                  ready: ready, continueAfterSession: continueAfterSession)
            }
        }
    }

    private func serveSessions(_ driver: borrowing Driver, listener: UInt64, behavior: Behavior,
                               ready: (String) throws -> Void,
                               continueAfterSession: (CallError?) throws -> Bool) throws {
        let _: Void = try driver.drive(behavior: behavior) { event in
            let failure = event.failure
            if event.kind == GLOWCAP_DRIVER_EVENT_SESSION_CLOSED {
                let release = ReleaseOutcome(glowcap_driver_session_release(driver.loop, event.session))
                if let error = release.error {
                    if let failure { throw CleanupFailure(primary: failure, cleanup: error) }
                    throw error
                }
                return try continueAfterSession(failure) ? nil : ()
            }
            if let failure { throw failure }
            switch Int32(bitPattern: event.kind) {
            case GLOWCAP_DRIVER_EVENT_LISTENER_READY:
                try check(glowcap_driver_listener_select(driver.loop, listener))
                try ready(driver.peerURI(listener))
            case GLOWCAP_DRIVER_EVENT_ACCEPTED:
                try check(glowcap_driver_session_serve(driver.loop, event.session))
                if let error = behavior.releaseError { throw error }
            default:
                throw CallError.invalidDriverFailure
            }
            return nil
        }
    }
}

// The driver scope retains this context through terminal release, even if
// teardown is refused. Only the driving thread accesses the callback state.
final class Behavior {
    private let handle: Server.Handler
    private var host: OpaquePointer?
    private(set) var releaseError: CallError?
    private var storage = UnsafeMutableBufferPointer<UInt8>(start: nil, count: 0)

    init(_ handle: @escaping Server.Handler) { self.handle = handle }
    deinit { storage.deallocate() }

    func publish(on host: OpaquePointer, name: [UInt8]) throws {
        self.host = host
        let invoke: GlowcapHostBehavior = { context, _, verb, length, values, count, reply in
            let owner = Unmanaged<Behavior>.fromOpaque(context!).takeUnretainedValue()
            return owner.invoke(verb, length, UnsafeBufferPointer(start: values, count: count), reply!)
        }
        try check(glowcap_host_publish(host, name, name.count, invoke, Unmanaged.passUnretained(self).toOpaque(), nil))
    }

    // Unsupported inputs can still carry application retains, including
    // inside containers. A release failure ends the scope after the callback.
    private func discard(_ values: UnsafeBufferPointer<GlowcapArgument>) {
        for value in values {
            if value.kind == GLOWCAP_ARG_REFERENCE {
                var reference = value.reference
                let result = ReleaseOutcome(glowcap_host_ref_release(host, &reference, 1))
                if releaseError == nil { releaseError = result.error }
            }
            if value.items_len != 0 {
                discard(UnsafeBufferPointer(start: value.items, count: value.items_len))
            }
        }
    }

    private func invoke(_ verb: UnsafePointer<UInt8>?, _ length: Int, _ values: UnsafeBufferPointer<GlowcapArgument>,
                        _ reply: UnsafeMutablePointer<GlowcapArgument>) -> Int32 {
        guard releaseError == nil, let verb, length > 0, values.count <= Driver.maxArguments,
              let method = String(validating: UnsafeBufferPointer(start: verb, count: length), as: UTF8.self)
        else {
            discard(values)
            return GLOWCAP_ERR_INVALID_ARGUMENT
        }
        var arguments = [String]()
        arguments.reserveCapacity(values.count)
        for value in values {
            guard value.kind == GLOWCAP_ARG_STRING,
                  let text = String(validating: UnsafeBufferPointer(start: value.bytes, count: value.bytes_len), as: UTF8.self)
            else {
                discard(values)
                return GLOWCAP_ERR_UNSUPPORTED_VALUE
            }
            arguments.append(text)
        }
        do {
            let bytes = try handle(method, arguments).utf8
            guard bytes.count <= Int(GLOWCAP_DEFAULT_FRAME_CAP) else { return GLOWCAP_ERR_FRAME_TOO_LARGE }
            // The vat copies the reply after return, before the next callback.
            if bytes.count > storage.count {
                storage.deallocate()
                storage = .allocate(capacity: bytes.count)
            }
            if !bytes.isEmpty { _ = storage.initialize(from: bytes) }
            reply.pointee = GlowcapArgument()
            reply.pointee.kind = UInt32(GLOWCAP_ARG_STRING)
            reply.pointee.bytes = UnsafePointer(storage.baseAddress)
            reply.pointee.bytes_len = bytes.count
            return GLOWCAP_OK
        } catch {
            return GLOWCAP_ERR_BROKEN
        }
    }
}
