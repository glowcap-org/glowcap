import CGlowcap
import Foundation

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
            guard let string = String(bytes: bytes, encoding: .utf8) else {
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

/// A named Noise TCP publication. The name carries authority and should stay private.
public struct Publication: Sendable, CustomStringConvertible, CustomReflectable {
    private let peer: String
    private let name: [UInt8]
    public var description: String { "Publication(redacted)" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    public init(peer: String, name: [UInt8]) {
        self.peer = peer
        self.name = name
    }

    /// Run on a worker thread. The connection and its authority cannot escape this scope.
    public func withSession<T>(_ body: (borrowing Session) throws -> T) throws -> T {
        try Task.checkCancellation()
        guard !name.isEmpty else {
            throw CallError.invalidArgument
        }
        let uri = Array(peer.utf8)
        var locator: OpaquePointer?
        try check(glowcap_uri_parse_peer(uri, uri.count, &locator))
        defer { glowcap_locator_release(locator) }
        var view: UnsafePointer<GlowcapLocatorView>?
        try check(glowcap_locator_borrow_view(locator, &view))
        return try Driver.run { driver in
            var fetch: UInt64 = 0
            try check(glowcap_host_fetch_at(driver.host, view, name, name.count, &fetch))
            defer { glowcap_host_vow_release(driver.host, fetch) }
            var target = try driver.settle(fetch) { value in
                guard value.kind == GLOWCAP_ARG_REFERENCE else { throw CallError.unsupportedReply }
                return value.reference
            }
            defer { glowcap_host_ref_release(driver.host, &target, 1) }
            let session = Session(host: driver.host, loop: driver.loop, target: target)
            return try body(session)
        }
    }
}

/// Calls are ordered. Any failed send or uncertain settlement ends this session.
public struct Session: ~Copyable {
    private let driver: Driver
    private let target: GlowcapReference
    private final class Lease { var available = true }
    private let lease = Lease()

    fileprivate init(host: OpaquePointer, loop: OpaquePointer, target: GlowcapReference) {
        self.driver = Driver(host: host, loop: loop)
        self.target = target
    }

    public func call(_ method: String, arguments: [String] = []) throws -> Reply {
        guard lease.available else { throw CallError.closed }
        var remaining = Int(GLOWCAP_DEFAULT_FRAME_CAP)
        guard !method.isEmpty, method.utf8.count <= remaining, arguments.count <= 64 else {
            throw CallError.invalidArgument
        }
        remaining -= method.utf8.count
        for text in arguments {
            guard text.utf8.count <= remaining else { throw CallError.invalidArgument }
            remaining -= text.utf8.count
        }
        try Task.checkCancellation()
        lease.available = false
        var target = self.target
        var result: UInt64 = 0
        let verb = Array(method.utf8)
        let bytes = arguments.flatMap { $0.utf8 }
        try bytes.withUnsafeBufferPointer { buffer in
            var offset = 0
            let args = arguments.map { text in
                var arg = GlowcapArgument()
                arg.kind = UInt32(GLOWCAP_ARG_STRING)
                arg.bytes = buffer.baseAddress?.advanced(by: offset)
                arg.bytes_len = text.utf8.count
                offset += arg.bytes_len
                return arg
            }
            try check(glowcap_host_send(driver.host, &target, verb, verb.count, args, args.count, &result))
        }
        defer { glowcap_host_vow_release(driver.host, result) }
        let reply = try driver.settle(result) { try Reply(copying: $0) }
        lease.available = true
        return reply
    }
}
