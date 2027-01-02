import CGlowcap

/// Owned diagnostic from a driver operation or a session event.
public struct DriverFailure: Sendable, Equatable {
    public struct Cause: Sendable, Equatable {
        public let code: Int32
        public let name: String
    }

    public struct Carrier: Sendable, Equatable {
        public let phase: CarrierPhase
        public let verificationFlags: UInt32
        public let peerAlert: UInt8?
        public let engineCode: Int32?
    }

    public let primary: Cause
    public let secondary: Cause?
    public let secondaryCount: UInt32
    public let carrier: Carrier?
}

// The two C layouts share fields, not offsets. Read them through their imported types.
protocol DriverRecord {
    var primary_result: Int32 { get }
    var primary_name: UnsafePointer<UInt8>! { get }
    var primary_name_len: Int { get }
    var secondary_result: Int32 { get }
    var secondary_name: UnsafePointer<UInt8>! { get }
    var secondary_name_len: Int { get }
    var secondary_count: UInt32 { get }
    var carrier_phase: UInt32 { get }
    var carrier_detail_flags: UInt32 { get }
    var carrier_verification_flags: UInt32 { get }
    var carrier_peer_alert: UInt32 { get }
    var carrier_engine_code: Int32 { get }
}

extension GlowcapDriverFailure: DriverRecord {}
extension GlowcapDriverEvent: DriverRecord {
    // A completion's action has its own result. Only a close may carry
    // either a clean result or a driver failure.
    var failure: CallError? {
        switch Int32(bitPattern: kind) {
        case GLOWCAP_DRIVER_EVENT_OPEN_FAILED, GLOWCAP_DRIVER_EVENT_LISTENER_FAILED:
            guard primary_result != GLOWCAP_OK else { return .invalidDriverFailure }
            return driverError(primary_result, self)
        case GLOWCAP_DRIVER_EVENT_SESSION_CLOSED:
            return driverError(primary_result, self)
        case GLOWCAP_DRIVER_EVENT_OPENED, GLOWCAP_DRIVER_EVENT_ACCEPTED,
             GLOWCAP_DRIVER_EVENT_LISTENER_READY, GLOWCAP_DRIVER_EVENT_COMPLETION:
            return driverError(GLOWCAP_OK, self)
        default:
            return .invalidDriverFailure
        }
    }
}

private func cause(_ code: Int32, _ pointer: UnsafePointer<UInt8>?, _ length: Int) -> DriverFailure.Cause? {
    guard length > 0, let pointer,
          let name = String(validating: UnsafeBufferPointer(start: pointer, count: length), as: UTF8.self)
    else { return nil }
    return .init(code: code, name: name)
}

func driverError(_ code: Int32, _ record: borrowing some DriverRecord) -> CallError? {
    let flags = record.carrier_detail_flags
    let hasCarrier = record.carrier_phase != GLOWCAP_CARRIER_PHASE_NONE
    guard driverFailureProblem(
        code, record.primary_result, record.primary_name_len != 0, record.secondary_result,
        record.secondary_count, record.secondary_name_len != 0, hasCarrier
    ) == nil else { return .invalidDriverFailure }

    let carrier: DriverFailure.Carrier?
    if hasCarrier {
        let alert = UInt32(GLOWCAP_CARRIER_DETAIL_PEER_ALERT)
        let engine = UInt32(GLOWCAP_CARRIER_DETAIL_ENGINE_CODE)
        let engineCode = record.carrier_engine_code
        guard let phase = CarrierPhase(rawValue: record.carrier_phase),
              !invalidCarrierDetail(flags, record.carrier_peer_alert, engineCode)
        else { return .invalidDriverFailure }
        carrier = .init(phase: phase, verificationFlags: record.carrier_verification_flags,
                        peerAlert: flags & alert == 0 ? nil : UInt8(record.carrier_peer_alert),
                        engineCode: flags & engine == 0 ? nil : engineCode)
    } else {
        guard flags == 0, record.carrier_verification_flags == 0,
              record.carrier_peer_alert == 0, record.carrier_engine_code == 0
        else { return .invalidDriverFailure }
        carrier = nil
    }
    if code == GLOWCAP_OK { return nil }
    guard let primary = cause(code, record.primary_name, record.primary_name_len)
    else { return .invalidDriverFailure }
    let secondary = cause(record.secondary_result, record.secondary_name, record.secondary_name_len)
    guard record.secondary_count == 0 || secondary != nil else { return .invalidDriverFailure }
    return .driver(.init(primary: primary, secondary: secondary,
                         secondaryCount: record.secondary_count, carrier: carrier))
}
