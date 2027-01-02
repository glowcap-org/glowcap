// The one TypeScript projection of driver failures. Event failures and
// deterministic provider/release barriers share the same typed facts; the
// binding copies borrowed names and attaches the first counted consequence,
// but owns no transport or lifecycle policy.

import {
	DRIVER_FAILURE_ABI_VERSION,
	driverFailureProblem,
	INTERNAL,
	OK,
	releaseResultCode,
	releaseResultConsumed,
	WOULD_BLOCK,
} from "@glowcap/abi";
import { asGlowcapError, GlowcapError, retainSecondaryFailure, vowFailure } from "../errors.ts";
import { readBreakCause } from "./break_cause.ts";
import { type CarrierFailure, decodeCarrierFailure } from "../carrier_failure.ts";
import { loopS } from "./ffi/driver.ts";
import { ffi, NULL, type Ptr } from "./ffi/runtime.ts";
import { L } from "./layout.ts";
import { readBytes, readErrorSlot } from "./seam.ts";

const utf8 = new TextDecoder("utf-8", { fatal: true });

export function checkDriver(rc: number): void {
	if (rc !== OK) throw driverError(rc);
}

/** A failed `glowcap_driver_*` call as a typed error: the message and the typed cause both come from the driver
 * archive's own per-thread slots, read before any later driver call clears them. */
export function driverError(rc: number): GlowcapError {
	const raw = new Uint8Array(L.BREAK_CAUSE_SIZE);
	loopS.glowcap_driver_last_error_cause(raw);
	return vowFailure(
		rc,
		readErrorSlot(loopS.glowcap_driver_last_error) ?? `driver call failed (code ${rc})`,
		readBreakCause(new DataView(raw.buffer)),
	);
}

export interface DriverFailure {
	readonly primaryResult: number;
	readonly primaryName: string;
	readonly secondaryResult: number;
	readonly secondaryCount: number;
	readonly secondaryName: string;
	readonly carrierFailure: CarrierFailure | null;
}

export interface DriverCallOutcome {
	readonly code: number;
	readonly failure: DriverFailure | null;
	readonly error: GlowcapError | null;
}

function text(ptr: Ptr, len: bigint, field: string): string {
	if (len === 0n) {
		return "";
	}
	if (ptr === NULL) throw new GlowcapError(INTERNAL, `driver returned null ${field} with nonzero length`);
	let name: string;
	try {
		name = utf8.decode(readBytes(ptr, len));
	} catch {
		throw new GlowcapError(INTERNAL, `driver returned non-UTF-8 ${field}`);
	}
	// A UTF-8 BOM by itself decodes to an empty name.
	if (name === "") throw new GlowcapError(INTERNAL, `driver returned empty ${field}`);
	return name;
}

export function driverFailureError(failure: DriverFailure, operation: string): GlowcapError {
	const detail = failure.primaryName.length > 0
		? `${operation} failed: ${failure.primaryName}`
		: `${operation} failed`;
	const error = new GlowcapError(failure.primaryResult, detail);
	error.carrierFailure = failure.carrierFailure;
	if (failure.secondaryCount > 0) {
		retainSecondaryFailure(
			error,
			new GlowcapError(failure.secondaryResult, failure.secondaryName),
			failure.secondaryCount,
		);
	}
	return error;
}

// Resolve both layouts once after the FFI adapter selects the pointer width.
function failureOffsets(source: "EVENT" | "FAILURE") {
	return {
		primaryResult: L[`DRIVER_${source}_PRIMARY_RESULT_OFF`],
		primaryNameLen: L[`DRIVER_${source}_PRIMARY_NAME_LEN_OFF`],
		secondaryResult: L[`DRIVER_${source}_SECONDARY_RESULT_OFF`],
		secondaryNameLen: L[`DRIVER_${source}_SECONDARY_NAME_LEN_OFF`],
		secondaryCount: L[`DRIVER_${source}_SECONDARY_COUNT_OFF`],
		carrierPhase: L[`DRIVER_${source}_CARRIER_PHASE_OFF`],
		carrierDetailFlags: L[`DRIVER_${source}_CARRIER_DETAIL_FLAGS_OFF`],
		carrierVerificationFlags: L[`DRIVER_${source}_CARRIER_VERIFICATION_FLAGS_OFF`],
		carrierPeerAlert: L[`DRIVER_${source}_CARRIER_PEER_ALERT_OFF`],
		carrierEngineCode: L[`DRIVER_${source}_CARRIER_ENGINE_CODE_OFF`],
		primaryName: L[`DRIVER_${source}_PRIMARY_NAME_OFF`],
		secondaryName: L[`DRIVER_${source}_SECONDARY_NAME_OFF`],
	};
}

const offsets = { EVENT: failureOffsets("EVENT"), FAILURE: failureOffsets("FAILURE") };

// The active layout supplies different offsets for the two C records.
export function decodeFailure(
	view: DataView,
	source: "EVENT" | "FAILURE",
	operation: string,
	expected?: number,
): DriverFailure | null {
	const offset = offsets[source];
	const primaryResult = view.getInt32(offset.primaryResult, true);
	const primaryLen = L.getUsize(view, offset.primaryNameLen);
	const secondaryResult = view.getInt32(offset.secondaryResult, true);
	const secondaryLen = L.getUsize(view, offset.secondaryNameLen);
	const secondaryCount = view.getUint32(offset.secondaryCount, true);
	const carrierFailure = decodeCarrierFailure(
		view.getUint32(offset.carrierPhase, true),
		view.getUint32(offset.carrierDetailFlags, true),
		view.getUint32(offset.carrierVerificationFlags, true),
		view.getUint32(offset.carrierPeerAlert, true),
		view.getInt32(offset.carrierEngineCode, true),
	);
	const problem = driverFailureProblem(
		expected ?? primaryResult,
		primaryResult,
		primaryLen !== 0n,
		secondaryResult,
		secondaryCount,
		secondaryLen !== 0n,
		carrierFailure !== null,
	);
	if (problem !== null) throw new GlowcapError(INTERNAL, `${operation} ${problem}`);
	if (primaryResult === OK) return null;
	return {
		primaryResult,
		primaryName: text(L.getPtr(view, offset.primaryName), primaryLen, "primary failure name"),
		secondaryResult,
		secondaryCount,
		secondaryName: text(
			L.getPtr(view, offset.secondaryName),
			secondaryLen,
			"secondary failure name",
		),
		carrierFailure,
	};
}

function decodeRecord(code: number, view: DataView, operation: string, listenerStop: boolean): DriverCallOutcome {
	const expected = listenerStop && code === WOULD_BLOCK ? OK : code;
	const failure = decodeFailure(view, "FAILURE", operation, expected);
	return { code, failure, error: failure && driverFailureError(failure, operation) };
}

/** Invoke one driver barrier with a fresh versioned caller-owned record. */
function driverCall(
	operation: string,
	call: (out: Uint8Array<ArrayBuffer>) => number,
	listenerStop = false,
): DriverCallOutcome {
	const bytes = new Uint8Array(L.DRIVER_FAILURE_SIZE);
	const view = new DataView(bytes.buffer);
	view.setUint32(L.DRIVER_FAILURE_ABI_VERSION_OFF, DRIVER_FAILURE_ABI_VERSION, true);
	L.setUsize(view, L.DRIVER_FAILURE_STRUCT_SIZE_OFF, L.DRIVER_FAILURE_SIZE);
	const code = call(bytes);
	try {
		return decodeRecord(code, view, operation, listenerStop);
	} catch (error) {
		return {
			code,
			failure: null,
			error: asGlowcapError(error, INTERNAL, `${operation} failure projection`),
		};
	}
}

/** Pointer-form convenience for FFI package registration. */
export function addDriverProvider(
	call: (provider: Ptr, out: Uint8Array<ArrayBuffer>) => number,
	provider: Uint8Array,
): void {
	const outcome = driverCall("driver add_provider", (out) => call(ffi.pointerOf(provider), out));
	if (outcome.error !== null) throw outcome.error;
}

/** Request one listener stop. False means FFI retirement is committed and
 * the loop must keep stepping before the same identity can be claimed. */
export function closeDriverListener(handle: Ptr, listener: bigint): boolean {
	const outcome = driverCall(
		"driver listener_close",
		(out) => loopS.glowcap_driver_listener_close(handle, listener, out),
		true,
	);
	if (outcome.error !== null) throw outcome.error;
	return outcome.code !== WOULD_BLOCK;
}

/** A release preserves both the ownership decision and the actual failure. */
export interface DriverReleaseOutcome extends DriverCallOutcome {
	readonly consumed: boolean;
}

export function driverRelease(operation: string, handle: Ptr): DriverReleaseOutcome {
	// A call that throws before returning a status leaves the lease with
	// the caller. Once native code answers, decoding cannot change ownership.
	let consumed = false;
	try {
		const outcome = driverCall(operation, (out) => {
			const result = loopS.glowcap_driver_release(handle, out);
			consumed = releaseResultConsumed(result);
			return releaseResultCode(result);
		});
		return { ...outcome, consumed };
	} catch (cause) {
		const error = asGlowcapError(cause, INTERNAL, operation);
		return { code: error.code, failure: null, error, consumed };
	}
}
