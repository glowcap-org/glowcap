import CGlowcap

/// Exactly one provider per scope. The cleartext profiles lack peer authentication.
public struct Transport: Sendable, CustomStringConvertible, CustomReflectable {
    let symbol: String
    private let provider: Provider

    private init(_ symbol: String, _ provider: Provider) {
        self.symbol = symbol
        self.provider = provider
    }

    public var description: String { symbol }
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    public static let noiseTCP = Transport("noise-tcp", .tcp(GLOWCAP_TCP_PROFILE_NOISE_TCP))
    public static let clearTCP = Transport("clear-tcp", .tcp(GLOWCAP_TCP_PROFILE_CLEAR_TCP))
    public static let testingTCP = Transport("tcp", .tcp(GLOWCAP_TCP_PROFILE_TCP))

    #if Iroh
    public enum Reachability: Sendable { case direct, discovery }

    public static func iroh(_ reachability: Reachability) -> Transport {
        Transport("iroh", .iroh(reachability))
    }
    #endif

    #if Onion
    /// SOCKS alone allows dialing. Publishing also requires the control endpoint and its cookie.
    public static func onion(socks: String) -> Transport {
        Transport("onion", .onion(socks, "", []))
    }

    public static func onion(socks: String, control: String, cookie: [UInt8]) throws(CallError) -> Transport {
        guard !control.isEmpty, cookie.count == 32 else { throw CallError.invalidArgument }
        return Transport("onion", .onion(socks, control, cookie))
    }
    #endif

    private enum Provider: Sendable {
        case tcp(UInt32)
        #if Iroh
        case iroh(Reachability)
        #endif
        #if Onion
        case onion(String, String, [UInt8])
        #endif
    }

    var sessionOnly: Bool {
        if case .tcp(let profile) = provider { return profile != GLOWCAP_TCP_PROFILE_NOISE_TCP }
        return false
    }

    func bindAddress(_ address: String?) throws(CallError) -> String {
        if case .tcp = provider {
            guard address != "" else { throw CallError.invalidArgument }
            return address ?? "127.0.0.1:0"
        }
        #if Onion
        if case .onion(_, let control, _) = provider, control.isEmpty { throw CallError.invalidArgument }
        #endif
        guard address == nil else { throw CallError.invalidArgument }
        return ""
    }

    func matches(_ view: GlowcapLocatorView) -> Bool {
        symbol.utf8.elementsEqual(UnsafeBufferPointer(start: view.transport, count: view.transport_len))
    }

    // The driver retains its own lease. Drop our reference immediately after registration.
    private static let releases = Releases<Lease>()

    private struct Lease: TerminalRelease, @unchecked Sendable {
        let handle: OpaquePointer
        let release: (OpaquePointer) -> Int32
        func attempt() -> ReleaseOutcome { .init(release(handle)) }
        func retire() {}
    }

    func install(context: OpaquePointer, seed: UnsafePointer<UInt8>,
                 register: (inout GlowcapTransportProvider) throws -> Void) throws {
        #if Iroh || Onion
        try Self.releases.retry()
        var raw: OpaquePointer?
        func attach(_ make: (OpaquePointer?, UnsafeMutablePointer<GlowcapTransportProvider>?) -> Int32,
                    release: @escaping (OpaquePointer) -> Int32) throws {
            let lease = Lease(handle: raw!, release: release)
            let outcome = Result {
                var descriptor = GlowcapTransportProvider()
                try check(make(lease.handle, &descriptor))
                try register(&descriptor)
            }
            try finish(outcome, releasing: Self.releases.submit(lease))
        }
        #endif
        switch provider {
        case .tcp(let profile):
            var tcp: OpaquePointer?
            var config = GlowcapTcpConfig()
            config.profiles = profile
            try check(glowcap_tcp_netlayer_new_in(context, &config, &tcp))
            defer { glowcap_tcp_netlayer_release(tcp) }
            var descriptor = GlowcapTransportProvider()
            try check(glowcap_tcp_transport_provider(tcp, &descriptor))
            try register(&descriptor)
        #if Iroh
        case .iroh(let reachability):
            var config = GlowcapIrohConfig()
            config.reachability = reachability == .direct ? GLOWCAP_IROH_REACH_DIRECT : GLOWCAP_IROH_REACH_DISCOVERY
            try check(glowcap_iroh_netlayer_new_in(context, seed, 32, &config, &raw, nil, 0, nil))
            try attach(glowcap_iroh_transport_provider) { glowcap_iroh_netlayer_release($0, nil, 0, nil) }
        #endif
        #if Onion
        case .onion(let socks, let control, let cookie):
            var socks = socks
            var control = control
            try socks.withUTF8 { proxy in
                try control.withUTF8 { endpoint in
                    try cookie.withUnsafeBufferPointer { secret in
                        var config = GlowcapOnionConfig()
                        config.socks = proxy.baseAddress
                        config.socks_len = proxy.count
                        config.control_endpoint = endpoint.baseAddress
                        config.control_endpoint_len = endpoint.count
                        config.auth_kind = secret.isEmpty ? GLOWCAP_ONION_AUTH_NONE : GLOWCAP_ONION_AUTH_COOKIE
                        config.auth_secret = secret.baseAddress
                        config.auth_secret_len = secret.count
                        try check(glowcap_onion_netlayer_new_in(context, &config, &raw))
                    }
                }
            }
            try attach(glowcap_onion_transport_provider) { glowcap_onion_netlayer_release($0, nil, 0, nil) }
        #endif
        }
    }
}

// Format the driver's borrowed locator through the same grammar that parses it.
extension Driver {
    func peerURI(_ listener: UInt64) throws -> String {
        var view = GlowcapLocatorView()
        try check(glowcap_driver_listener_locator(loop, listener, &view))
        let hints = UnsafeBufferPointer(start: view.hints, count: view.hint_count)
        guard hints.allSatisfy({ $0.kind == GLOWCAP_HINT_STRING }) else { throw CallError.unsupportedReply }
        var keys = hints.map { $0.name }
        var values = hints.map { $0.bytes }
        let keySizes = hints.map { $0.name_len }
        let sizes = hints.map { $0.bytes_len }
        var length = 0
        func format(_ buffer: UnsafeMutablePointer<UInt8>?, _ size: Int) -> Int32 {
            glowcap_uri_format_peer(view.transport, view.transport_len, view.designator, view.designator_len,
                                    &keys, keySizes, &values, sizes, hints.count, buffer, size, &length)
        }
        let status = format(nil, 0)
        if status != GLOWCAP_ERR_BUFFER_TOO_SMALL { try check(status) }
        var bytes = [UInt8](repeating: 0, count: length)
        try check(format(&bytes, length))
        guard let uri = String(validating: bytes, as: UTF8.self) else { throw CallError.invalidArgument }
        return uri
    }
}
