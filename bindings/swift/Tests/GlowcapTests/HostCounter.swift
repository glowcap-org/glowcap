import Glowcap
import Synchronization

func hostCounter(name: [UInt8], transport: Transport, ready: @Sendable (String) throws -> Void) async throws {
    let count = Mutex(0)
    let counter = Server(name: name, transport: transport) { method, args in
        guard method == "next", args.count == 1 else { throw CallError.invalidArgument }
        return count.withLock { value in
            value += 1
            return "\(value): \(args[0])"
        }
    }
    try await counter.serve(ready: ready) { failure in
        if let failure { throw failure }
        return false
    }
}
