import CGlowcap
@testable import Glowcap
import Testing

@Test func copiesEventFailureBeforeNextDriverCall() {
    var names = Array("PrimaryCleanup".utf8)
    let error = names.withUnsafeBufferPointer { bytes -> CallError? in
        var raw = GlowcapDriverEvent()
        raw.primary_result = GLOWCAP_ERR_IO
        raw.primary_name = bytes.baseAddress
        raw.primary_name_len = 7
        raw.secondary_result = GLOWCAP_ERR_INVALID_ARGUMENT
        raw.secondary_count = 3
        raw.secondary_name = bytes.baseAddress?.advanced(by: 7)
        raw.secondary_name_len = 7
        raw.carrier_phase = UInt32(GLOWCAP_CARRIER_PHASE_SECURE_HANDSHAKE)
        raw.carrier_detail_flags = UInt32(GLOWCAP_CARRIER_DETAIL_ENGINE_CODE | GLOWCAP_CARRIER_DETAIL_PEER_ALERT)
        raw.carrier_engine_code = -19
        raw.carrier_peer_alert = 42
        raw.carrier_verification_flags = 0x21
        return driverError(raw.primary_result, raw)
    }
    for index in names.indices { names[index] = 0 }
    guard case .driver(let failure) = error else {
        Issue.record("lost driver event failure")
        return
    }
    #expect(failure.primary.code == GLOWCAP_ERR_IO)
    #expect(failure.primary.name == "Primary")
    #expect(failure.secondary?.code == GLOWCAP_ERR_INVALID_ARGUMENT)
    #expect(failure.secondary?.name == "Cleanup")
    #expect(failure.secondaryCount == 3)
    #expect(failure.carrier?.phase == .secureHandshake)
    #expect(failure.carrier?.peerAlert == 42)
    #expect(failure.carrier?.verificationFlags == 0x21)
    #expect(failure.carrier?.engineCode == -19)
}

@Test func rejectsInconsistentRecordsAndInvalidNames() {
    var raw = GlowcapDriverFailure()
    #expect(driverError(GLOWCAP_OK, raw) == nil)
    raw.carrier_engine_code = 1
    #expect(driverError(GLOWCAP_OK, raw) == .invalidDriverFailure)
    raw.carrier_engine_code = 0
    raw.primary_result = GLOWCAP_ERR_IO
    raw.primary_name_len = 1
    #expect(driverError(GLOWCAP_ERR_IO, raw) == .invalidDriverFailure)
    [UInt8(0xff)].withUnsafeBufferPointer { bytes in
        raw.primary_name = bytes.baseAddress
        #expect(driverError(GLOWCAP_ERR_IO, raw) == .invalidDriverFailure)
        raw.primary_name_len = -1
        #expect(driverError(GLOWCAP_ERR_IO, raw) == .invalidDriverFailure)
    }
}

@Test func rawReleaseOwnsRetirementEvenWhenDiagnosticsFail() {
    var raw = GlowcapDriverFailure()
    raw.secondary_count = 1
    for result in [GLOWCAP_OK, GLOWCAP_ERR_IO, -GLOWCAP_ERR_IO] {
        let outcome = ReleaseOutcome(result, failure: raw)
        #expect(outcome.consumed == (result >= 0))
        #expect(outcome.error == .invalidDriverFailure)
    }
}

@Test func consumingReleaseCarriesItsFailure() {
    Array("Failed".utf8).withUnsafeBufferPointer { bytes in
        var raw = GlowcapDriverFailure()
        raw.primary_result = GLOWCAP_ERR_IO
        raw.primary_name = bytes.baseAddress
        raw.primary_name_len = bytes.count
        let outcome = ReleaseOutcome(-GLOWCAP_ERR_IO, failure: raw)
        #expect(outcome.consumed)
        guard case .driver(let failure) = outcome.error else {
            Issue.record("lost consuming failure")
            return
        }
        #expect(failure.primary.name == "Failed")
        #expect(failure.secondary == nil)
        raw.carrier_phase = UInt32(GLOWCAP_CARRIER_PHASE_CONNECT)
        raw.carrier_peer_alert = 256
        raw.carrier_detail_flags = UInt32(GLOWCAP_CARRIER_DETAIL_PEER_ALERT)
        #expect(driverError(GLOWCAP_ERR_IO, raw) == .invalidDriverFailure)
        raw.carrier_peer_alert = 0
        raw.carrier_detail_flags = .max
        #expect(driverError(GLOWCAP_ERR_IO, raw) == .invalidDriverFailure)
        raw.carrier_phase = .max
        raw.carrier_detail_flags = 0
        #expect(driverError(GLOWCAP_ERR_IO, raw) == .invalidDriverFailure)
    }
}
