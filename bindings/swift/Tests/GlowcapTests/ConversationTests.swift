#if os(macOS) || os(Linux)
import Foundation
import Glowcap
import Testing

// The build step supplies the peer. Standalone SwiftPM runs cover the unit tests.
@Test(.enabled(if: ProcessInfo.processInfo.environment["GLOWCAP_SWIFT_PEER"] != nil), arguments: [Transport.noiseTCP, .clearTCP, .testingTCP])
func orderedCalls(transport: Transport) async throws {
    let peer = Process()
    defer { peer.stopFixture() }
    let uri = try peer.startFixture(transport.description)
    if transport.description != Transport.noiseTCP.description {
        await #expect(throws: CallError.invalidArgument) {
            try await Publication(peer: uri, name: [1]).withSession { _ in () }
        }
    }
    let (first, second) = try await count(peer: uri, name: Array("counter".utf8), transport: transport)
    #expect(first == .string("1: café"))
    #expect(second == .string("2: 🌙"))
    peer.waitUntilExit()
    #expect(peer.terminationStatus == 0)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["GLOWCAP_SWIFT_PEER"] != nil), arguments: [Transport.noiseTCP, .clearTCP, .testingTCP])
func hostedCalls(transport: Transport) async throws {
    let peer = Process()
    defer { peer.stopFixture() }
    try await hostCounter(name: Array("counter".utf8), transport: transport) { uri in
        try peer.launchFixture([transport.description, uri])
    }
    peer.waitUntilExit()
    #expect(peer.terminationStatus == 0)
}

extension Process {
    func launchFixture(_ args: [String]) throws {
        let path = try #require(ProcessInfo.processInfo.environment["GLOWCAP_SWIFT_PEER"])
        executableURL = URL(fileURLWithPath: path)
        arguments = args
        try run()
    }

    func startFixture(_ name: String) throws -> String {
        let output = Pipe()
        standardOutput = output
        try launchFixture([name])
        var line = Data()
        while line.last != 10 {
            line.append(try #require(try output.fileHandleForReading.read(upToCount: 1)))
        }
        return try #require(String(validating: line.dropLast(), as: UTF8.self))
    }

    func stopFixture() {
        if isRunning {
            terminate()
            waitUntilExit()
        }
    }
}
#endif
