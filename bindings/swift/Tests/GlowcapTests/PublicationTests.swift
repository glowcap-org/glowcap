import CGlowcap
@testable import Glowcap
import Testing
import Synchronization

@Test func privateAuthority() async {
    let target = Publication(peer: "secret", name: [1, 2])
    #expect(String(reflecting: target) == "Publication(redacted)")
    #expect(Mirror(reflecting: target).children.isEmpty)
    await #expect(throws: CallError.invalidArgument) { try await Publication(peer: "peer", name: []).withSession { _ in () } }
    await #expect(throws: CallError.self) { try await target.withSession { _ in () } }
}

@Test func copiesBorrowedReply() throws {
    var text = Array("café 🌙".utf8)
    let result = try text.withUnsafeBufferPointer { buffer in
        var field = GlowcapArgument()
        field.kind = UInt32(GLOWCAP_ARG_STRING)
        field.bytes = buffer.baseAddress
        field.bytes_len = buffer.count
        return try withUnsafePointer(to: field) { item in
            var reply = GlowcapArgument()
            reply.kind = UInt32(GLOWCAP_ARG_LIST)
            reply.items = item
            reply.items_len = 1
            return try Reply(copying: reply)
        }
    }
    text.removeAll()
    #expect(result == .list([.string("café 🌙")]))
}

@Test func refusesReferencesInData() {
    var field = GlowcapArgument()
    field.kind = UInt32(GLOWCAP_ARG_REFERENCE)
    #expect(throws: CallError.unsupportedReply) { try Reply(copying: field) }
}

@Test func driverCanReopenAfterAnError() throws {
    for _ in 0..<3 {
        #expect(throws: CallError.closed) {
            try Driver.run { _ -> Void in throw CallError.closed }
        }
    }
    try Driver.run { _ in () }
}

@Test func rejectsMalformedUTF8() {
    let invalid: [UInt8] = [0xC3, 0x28]
    invalid.withUnsafeBufferPointer { bytes in
        var field = GlowcapArgument()
        field.kind = UInt32(GLOWCAP_ARG_STRING)
        field.bytes = bytes.baseAddress
        field.bytes_len = bytes.count
        #expect(throws: CallError.unsupportedReply) { try Reply(copying: field) }
    }
}

@Test func refusalKeepsOwnerUntilConsumed() throws {
    final class Probe: TerminalRelease {
        let attempts = Mutex(0)
        let retired = Mutex(0)

        func attempt() -> ReleaseOutcome {
            attempts.withLock {
                $0 += 1
                return .init($0 < 3 ? GLOWCAP_ERR_INVALID_ARGUMENT : -GLOWCAP_ERR_IO)
            }
        }

        func retire() { retired.withLock { $0 += 1 } }
    }

    let releases = Releases<Probe>()
    let release = Probe()
    #expect(releases.submit(release).error == .native(GLOWCAP_ERR_INVALID_ARGUMENT))
    #expect(throws: CallError.native(GLOWCAP_ERR_INVALID_ARGUMENT)) { try releases.retry() }
    #expect(release.attempts.withLock { $0 } == 2)
    #expect(release.retired.withLock { $0 } == 0)
    #expect(throws: CallError.native(GLOWCAP_ERR_IO)) { try releases.retry() }
    try releases.retry()
    #expect(release.attempts.withLock { $0 } == 3)
    #expect(release.retired.withLock { $0 } == 1)
}

@Test func cleanupPreservesPrimaryError() throws {
    let outcome: Result<Void, any Error> = .failure(CallError.timedOut)
    do {
        try finish(outcome, releasing: .init(-GLOWCAP_ERR_IO))
        Issue.record("lost both errors")
    } catch let error as CleanupFailure {
        #expect(error.primary as? CallError == .timedOut)
        #expect(error.cleanup == .native(GLOWCAP_ERR_IO))
    }
}
