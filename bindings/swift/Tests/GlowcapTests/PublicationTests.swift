import CGlowcap
@testable import Glowcap
import Testing

@Test func privateAuthority() {
    let target = Publication(peer: "secret", name: [1, 2])
    #expect(String(reflecting: target) == "Publication(redacted)")
    #expect(Mirror(reflecting: target).children.isEmpty)
    #expect(throws: CallError.invalidArgument) { try Publication(peer: "peer", name: []).withSession { _ in () } }
    #expect(throws: CallError.self) { try target.withSession { _ in () } }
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
