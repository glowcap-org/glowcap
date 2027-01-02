import { thrownText } from "../thrown.ts";
import {
	DRIVER_EVENT_ACCEPTED,
	DRIVER_EVENT_COMPLETION,
	DRIVER_EVENT_LISTENER_FAILED,
	DRIVER_EVENT_LISTENER_READY,
	DRIVER_EVENT_OPEN_FAILED,
	DRIVER_EVENT_OPENED,
	DRIVER_EVENT_SESSION_CLOSED,
	INTERNAL,
	OK,
} from "@glowcap/abi";
import { GlowcapError } from "../errors.ts";
import { decodeHostAction, type HostAction } from "./host_action.ts";
import { decodeFailure, type DriverFailure } from "./driver_failure.ts";
import type { Ptr } from "./ffi/runtime.ts";
import { L } from "./layout.ts";

const clean: DriverFailure = {
	primaryResult: OK,
	primaryName: "",
	secondaryResult: OK,
	secondaryCount: 0,
	secondaryName: "",
	carrierFailure: null,
};

export type LoopEvent =
	| { kind: "opened"; operationId: bigint; session: Ptr }
	| ({ kind: "openFailed"; operationId: bigint } & DriverFailure)
	| { kind: "listenerReady"; listener: bigint }
	| ({ kind: "listenerFailed"; listener: bigint } & DriverFailure)
	| { kind: "accepted"; listener: bigint; session: Ptr }
	| ({ kind: "sessionClosed"; session: Ptr } & DriverFailure)
	| { kind: "completion"; action: HostAction };

export function decodeDriverEvent(buf: Uint8Array<ArrayBuffer>): LoopEvent {
	if (buf.byteLength < L.DRIVER_EVENT_SIZE) throw new GlowcapError(INTERNAL, "truncated driver event");
	const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
	const kind = dv.getUint32(L.DRIVER_EVENT_KIND_OFF, true);
	const failed = kind === DRIVER_EVENT_OPEN_FAILED || kind === DRIVER_EVENT_LISTENER_FAILED;
	const expected = failed || kind === DRIVER_EVENT_SESSION_CLOSED ? undefined : OK;
	const failure = decodeFailure(dv, "EVENT", "driver event", expected) ?? clean;
	if (failed && failure === clean) {
		throw new GlowcapError(INTERNAL, "driver returned a failure event without a failure");
	}
	const operationId = dv.getBigUint64(L.DRIVER_EVENT_OPERATION_ID_OFF, true);
	const listenerId = dv.getBigUint64(L.DRIVER_EVENT_LISTENER_ID_OFF, true);
	const session = L.getPtr(dv, L.DRIVER_EVENT_SESSION_OFF);
	switch (kind) {
		case DRIVER_EVENT_OPENED:
			return { kind: "opened", operationId, session };
		case DRIVER_EVENT_OPEN_FAILED:
			return { kind: "openFailed", operationId, ...failure };
		case DRIVER_EVENT_LISTENER_READY:
			return { kind: "listenerReady", listener: listenerId };
		case DRIVER_EVENT_LISTENER_FAILED:
			return { kind: "listenerFailed", listener: listenerId, ...failure };
		case DRIVER_EVENT_ACCEPTED:
			return { kind: "accepted", listener: listenerId, session };
		case DRIVER_EVENT_SESSION_CLOSED:
			return { kind: "sessionClosed", session, ...failure };
		case DRIVER_EVENT_COMPLETION:
			try {
				return {
					kind: "completion",
					action: decodeHostAction(
						new DataView(buf.buffer, buf.byteOffset + L.DRIVER_EVENT_ACTION_OFF, L.HOST_ACTION_SIZE),
					),
				};
			} catch (error) {
				throw new GlowcapError(
					INTERNAL,
					`glowcap ABI returned an invalid completion action: ${thrownText(error)}`,
				);
			}
		default:
			throw new GlowcapError(INTERNAL, `glowcap ABI returned unknown loop event kind ${kind}`);
	}
}
