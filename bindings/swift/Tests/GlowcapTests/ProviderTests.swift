import Glowcap
import Testing

private func roundTrip(listener: Transport, caller: Transport) async throws {
    let name = Array("counter".utf8)
    let (uris, signal) = AsyncThrowingStream<String, Error>.makeStream()
    let worker = Task {
        do {
            try await hostCounter(name: name, transport: listener) { uri in signal.yield(uri) }
            signal.finish()
        } catch {
            signal.finish(throwing: error)
            throw error
        }
    }
    defer { worker.cancel() }
    var iterator = uris.makeAsyncIterator()
    let advertised = try await iterator.next()
    let uri = try #require(advertised)
    await #expect(throws: CallError.invalidArgument) {
        try await Publication(peer: uri, name: name).withSession { _ in () }
    }
    let (first, second) = try await count(peer: uri, name: name, transport: caller)
    #expect(first == .string("1: café"))
    #expect(second == .string("2: 🌙"))
    try await worker.value
}

#if Iroh
@Test func directIroh() async throws {
    try await roundTrip(listener: .iroh(.direct), caller: .iroh(.direct))
}
#endif

#if Onion
@Test func onionRequiresControlForHosting() async {
    #expect(throws: CallError.invalidArgument) {
        try Transport.onion(socks: "127.0.0.1:9050", control: "127.0.0.1:9051", cookie: [])
    }
    let server = Server(name: [1], transport: .onion(socks: "127.0.0.1:9050")) { _, _ in "" }
    await #expect(throws: CallError.invalidArgument) {
        try await server.serve(ready: { _ in Issue.record("Published without control access") }, continueAfterSession: { _ in false })
    }
}
#endif

#if Onion && (os(macOS) || os(Linux))
import Foundation

@Test(.enabled(if: ProcessInfo.processInfo.environment["GLOWCAP_SWIFT_PEER"] != nil))
func onionViaLoopbackDaemon() async throws {
    let daemon = Process()
    defer { daemon.stopFixture() }
    let endpoints = try daemon.startFixture("onion").split(separator: " ").map(String.init)
    try #require(endpoints.count == 2)
    let server = try Transport.onion(socks: endpoints[0], control: endpoints[1], cookie: Array(repeating: 17, count: 32))
    #expect(String(reflecting: server) == "onion")
    #expect(Mirror(reflecting: server).children.isEmpty)
    try await roundTrip(listener: server, caller: .onion(socks: endpoints[0]))
    daemon.waitUntilExit()
    #expect(daemon.terminationStatus == 0)
}
#endif
