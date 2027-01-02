import Glowcap

func count(peer: String, name: [UInt8], transport: Transport) async throws -> (Reply, Reply) {
    let counter = Publication(peer: peer, name: name, transport: transport)
    return try await counter.withSession { call in
        let first = try await call("next", ["café"])
        let second = try await call("next", ["🌙"])
        return (first, second)
    }
}
