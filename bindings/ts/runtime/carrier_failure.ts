import {
	CARRIER_DETAIL_ENGINE_CODE,
	CARRIER_DETAIL_PEER_ALERT,
	CARRIER_PHASE_CONNECT,
	CARRIER_PHASE_NONE,
	CARRIER_PHASE_RECEIVE,
	CARRIER_PHASE_REGISTRATION,
	CARRIER_PHASE_RESOLVE,
	CARRIER_PHASE_SECURE_HANDSHAKE,
	CARRIER_PHASE_SHUTDOWN,
	CARRIER_PHASE_TRANSMIT,
	CARRIER_PHASE_WEBSOCKET_UPGRADE,
	INTERNAL,
	invalidCarrierDetail,
} from "@glowcap/abi";
import { GlowcapError } from "./errors.ts";

/** The stage of a carrier connection at which a transport failure occurred, from `resolve` through `shutdown`. */
export type CarrierPhase =
	| "resolve"
	| "connect"
	| "secureHandshake"
	| "webSocketUpgrade"
	| "registration"
	| "receive"
	| "transmit"
	| "shutdown";

/** Carrier-level detail attached to a `GlowcapError` that came from a transport. It names the `phase`, the neutral
 * certificate `verificationFlags`, the TLS alert byte the peer sent as `peerAlert`, and the carrier engine's private
 * failure code as `engineCode`, with `null` where none applies. */
export interface CarrierFailure {
	readonly phase: CarrierPhase;
	readonly verificationFlags: number;
	readonly peerAlert: number | null;
	readonly engineCode: number | null;
}

function carrierPhase(phase: number): CarrierPhase {
	switch (phase) {
		case CARRIER_PHASE_RESOLVE:
			return "resolve";
		case CARRIER_PHASE_CONNECT:
			return "connect";
		case CARRIER_PHASE_SECURE_HANDSHAKE:
			return "secureHandshake";
		case CARRIER_PHASE_WEBSOCKET_UPGRADE:
			return "webSocketUpgrade";
		case CARRIER_PHASE_REGISTRATION:
			return "registration";
		case CARRIER_PHASE_RECEIVE:
			return "receive";
		case CARRIER_PHASE_TRANSMIT:
			return "transmit";
		case CARRIER_PHASE_SHUTDOWN:
			return "shutdown";
		default:
			throw invalid(`unknown carrier phase ${phase}`);
	}
}

export function decodeCarrierFailure(
	phase: number,
	detailFlags: number,
	verificationFlags: number,
	peerAlert: number,
	engineCode: number,
): CarrierFailure | null {
	if (phase === CARRIER_PHASE_NONE) {
		if (detailFlags === 0 && verificationFlags === 0 && peerAlert === 0 && engineCode === 0) return null;
		throw invalid("carrier detail without a carrier phase");
	}
	const decoded = carrierPhase(phase);
	if (invalidCarrierDetail(detailFlags, peerAlert, engineCode)) throw invalid("inconsistent carrier failure detail");
	const hasAlert = (detailFlags & CARRIER_DETAIL_PEER_ALERT) !== 0;
	const hasEngine = (detailFlags & CARRIER_DETAIL_ENGINE_CODE) !== 0;
	return {
		phase: decoded,
		verificationFlags,
		peerAlert: hasAlert ? peerAlert : null,
		engineCode: hasEngine ? engineCode : null,
	};
}

function invalid(detail: string): GlowcapError {
	return new GlowcapError(INTERNAL, `driver returned ${detail}`);
}
