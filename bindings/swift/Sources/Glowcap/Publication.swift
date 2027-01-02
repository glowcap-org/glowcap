import CGlowcap

public enum Reply: Sendable, Equatable {
    case integer(Int64)
    case string(String)
    case list([Reply])

    init(copying value: GlowcapArgument, depth: Int = 0) throws {
        guard depth < 32 else { throw CallError.unsupportedReply }
        switch Int32(bitPattern: value.kind) {
        case GLOWCAP_ARG_INTEGER:
            self = .integer(value.integer)
        case GLOWCAP_ARG_STRING:
            let bytes = UnsafeBufferPointer(start: value.bytes, count: value.bytes_len)
            guard let string = String(validating: bytes, as: UTF8.self) else {
                throw CallError.unsupportedReply
            }
            self = .string(string)
        case GLOWCAP_ARG_LIST:
            let children = UnsafeBufferPointer(start: value.items, count: value.items_len)
            self = .list(try children.map { try Reply(copying: $0, depth: depth + 1) })
        default:
            throw CallError.unsupportedReply
        }
    }
}

/// A named publication. The name carries authority and should stay private.
public struct Publication: Sendable, CustomStringConvertible, CustomReflectable {
    let transport: Transport
    private let peer: String
    private let name: [UInt8]
    public var description: String { "Publication(redacted)" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    public init(peer: String, name: [UInt8], transport: Transport = .noiseTCP) {
        self.transport = transport
        self.peer = peer
        self.name = name
    }

    /// One ordered call on the current session. Pass an empty array for no arguments.
    public typealias Call = @Sendable (_ method: String, _ arguments: [String]) async throws -> Reply

    /// The call closure cannot escape. Teardown completes before this scope returns.
    public func withSession<T>(
        isolation: isolated (any Actor)? = #isolation,
        _ body: (Call) async throws -> T
    ) async throws -> T {
        let worker = Worker()
        var outcome: Result<T, any Error>
        do {
            try await worker.run { try $0.connect(self) }
            outcome = .success(try await body { method, arguments in
                try await worker.run { try $0.call(method, arguments) }
            })
        } catch {
            outcome = .failure(error)
        }
        return try await worker.close().finish(outcome)
    }

    func withLocator(_ body: (UnsafePointer<GlowcapLocatorView>) throws -> Void) throws {
        try Task.checkCancellation()
        guard !name.isEmpty else {
            throw CallError.invalidArgument
        }
        guard archivesCompatible else { throw CallError.incompatibleArchive }
        var uri = peer
        var locator: OpaquePointer?
        try uri.withUTF8 { try check(glowcap_uri_parse_peer($0.baseAddress, $0.count, &locator)) }
        defer { glowcap_locator_release(locator) }
        var view: UnsafePointer<GlowcapLocatorView>?
        try check(glowcap_locator_borrow_view(locator, &view))
        guard let view, transport.matches(view.pointee) else { throw CallError.invalidArgument }
        try body(view)
    }

    func fetch(on driver: borrowing Driver, at view: UnsafePointer<GlowcapLocatorView>) throws -> GlowcapReference {
        var fetch: UInt64 = 0
        if !transport.sessionOnly {
            try check(glowcap_host_fetch_at(driver.host, view, name, name.count, &fetch))
        } else {
            // Cleartext identifies no trusted exporter. Fetch only on the
            // explicitly requested session, never through Host routing.
            let peer = try driver.connect(view)
            try check(glowcap_host_session_fetch(peer, name, name.count, &fetch))
        }
        return try driver.withVow(fetch) {
            try driver.settle(fetch) { value in
                guard value.kind == GLOWCAP_ARG_REFERENCE else { throw CallError.unsupportedReply }
                return value.reference
            }
        }
    }
}

extension Driver {
    static let maxArguments = 64

    static func validate(_ method: String, _ arguments: [String]) throws(CallError) {
        var remaining = Int(GLOWCAP_DEFAULT_FRAME_CAP)
        guard !method.isEmpty, method.utf8.count <= remaining, arguments.count <= maxArguments else {
            throw CallError.invalidArgument
        }
        remaining -= method.utf8.count
        for text in arguments {
            guard text.utf8.count <= remaining else { throw CallError.invalidArgument }
            remaining -= text.utf8.count
        }
    }

    func send(_ reference: GlowcapReference, _ method: String, _ arguments: [String]) throws -> Reply {
        var target = reference
        var result: UInt64 = 0
        var verb = method
        try verb.withUTF8 { verb in
            try withArguments(arguments.span) { args in
                try check(glowcap_host_send(host, &target, verb.baseAddress, verb.count,
                                            args.baseAddress, args.count, &result))
            }
        }
        return try withVow(result) {
            try settle(result) { try Reply(copying: $0) }
        }
    }
}

// Borrow each UTF-8 buffer until the synchronous C send copies it. Nesting
// is bounded by the argument limit and no concatenated payload is built.
private func withArguments(
    _ strings: borrowing Span<String>,
    _ send: (UnsafeBufferPointer<GlowcapArgument>) throws -> Void
) throws {
    try withUnsafeTemporaryAllocation(of: GlowcapArgument.self, capacity: strings.count) { args in
        func fill(_ index: Int) throws {
            guard index < strings.count else { return try send(UnsafeBufferPointer(args)) }
            var text = strings[index]
            try text.withUTF8 { bytes in
                var arg = GlowcapArgument()
                arg.kind = UInt32(GLOWCAP_ARG_STRING)
                arg.bytes = bytes.baseAddress
                arg.bytes_len = bytes.count
                args.initializeElement(at: index, to: arg)
                try fill(index + 1)
            }
        }
        try fill(0)
    }
}
