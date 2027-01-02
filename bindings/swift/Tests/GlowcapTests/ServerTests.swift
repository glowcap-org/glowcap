import Dispatch
import Glowcap
import Synchronization
import Testing

@Test func serverRedactsAuthorityAndUnwindsSetup() async throws {
    let server = Server(name: Array("private".utf8)) { _, _ in "" }
    #expect(String(reflecting: server) == "Server(redacted)")
    #expect(Mirror(reflecting: server).children.isEmpty)
    for _ in 0..<2 {
        await #expect(throws: CallError.closed) {
            try await server.serve(ready: { _ in throw CallError.closed }, continueAfterSession: { _ in false })
        }
    }
}

@Test @MainActor func listenerKeepsItsObjectAcrossSessions() async throws {
    let calls = Mutex(0)
    let name = Array("echo".utf8)
    let server = Server(name: name) { method, args in
        guard method == "echo", let text = args.first else { throw CallError.invalidArgument }
        calls.withLock { $0 += 1 }
        return text
    }
    let sessions = Mutex(0)
    let (uris, signal) = AsyncThrowingStream<String, Error>.makeStream()
    let worker = Task {
        do {
            try await server.serve { uri in
                signal.yield(uri)
            } continueAfterSession: { failure in
                if let failure { throw failure }
                return sessions.withLock { count in
                    count += 1
                    return count < 2
                }
            }
            signal.finish()
        } catch {
            signal.finish(throwing: error)
            throw error
        }
    }
    defer { worker.cancel() }
    var iterator = uris.makeAsyncIterator()
    let announced = try await iterator.next()
    let service = Publication(peer: try #require(announced), name: name)
    try await service.withSession { call in
        await #expect(throws: CallError.self) { try await call("unknown", []) }
        await #expect(throws: CallError.closed) { try await call("echo", ["late"]) }
    }
    try await service.withSession { call in
        await #expect(throws: CallError.invalidArgument) {
            try await call("echo", Array(repeating: "x", count: 65))
        }
        async let first = call("echo", ["first"])
        async let second = call("echo", ["second"])
        let pair = try await (first, second)
        #expect(pair.0 == .string("first"))
        #expect(pair.1 == .string("second"))
        for text in ["", String(repeating: "🌙", count: 2048), "short", "a\0b"] {
            let reply = try await call("echo", Array(repeating: text, count: text == "short" ? 64 : 1))
            #expect(reply == .string(text))
        }
    }
    try await worker.value
    #expect(sessions.withLock { $0 } == 2)
    #expect(calls.withLock { $0 } == 6)
}

@Test(arguments: [Duration.zero, .milliseconds(10)])
func cancellingIdleListenerReleasesDriver(after delay: Duration) async throws {
    let (started, signal) = AsyncStream<Void>.makeStream()
    let server = Server(name: [1]) { _, _ in "" }
    let worker = Task {
        defer { signal.finish() }
        try await server.serve(ready: { _ in signal.yield(()) })
    }
    for await _ in started { break }
    if delay > .zero { try await Task.sleep(for: delay) }
    worker.cancel()
    await #expect(throws: CancellationError.self) { try await worker.value }
}

@Test func cancellingCallDoesNotWaitForTheReply() async throws {
    let (uris, ready) = AsyncStream<String>.makeStream()
    let (arrivals, received) = AsyncStream<String>.makeStream()
    let reply = DispatchSemaphore(value: 0)
    let server = Server(name: [1]) { method, _ in
        if method == "ping" { return "pong" }
        received.yield(method)
        // Only the server's private executor waits. Bound the test if the
        // client misses cancellation and needs the reply to make progress.
        #expect(reply.wait(timeout: .now() + 3) == .success)
        return "late"
    }
    let listener = Task {
        defer { ready.finish() }
        try await server.serve(ready: { ready.yield($0) })
    }
    defer { listener.cancel() }
    let uri = try #require(await uris.first { _ in true })
    let publication = Publication(peer: uri, name: [1])
    let pong = try await publication.withSession { call in try await call("ping", []) }
    #expect(pong == .string("pong"))

    let client = Task {
        defer { received.finish() }
        return try await publication.withSession { call in
            try await call("wait", [])
        }
    }
    defer { client.cancel() }
    let arrival = await arrivals.first { _ in true }
    #expect(arrival == "wait")
    client.cancel()
    await #expect(throws: CancellationError.self) { try await client.value }
    listener.cancel()
    reply.signal()
    await #expect(throws: CancellationError.self) { try await listener.value }
}
