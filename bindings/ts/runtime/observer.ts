// The same private observer storage crosses the native and Wasm Host ABI.
import {
	OBSERVER_CLOSED,
	OBSERVER_CURRENT,
	OBSERVER_SIZE,
	OBSERVER_STALE,
	OBSERVER_UNAVAILABLE,
	OBSERVER_WAITING,
} from "@glowcap/abi";
import { hostS } from "./internal/ffi/host.ts";
import { ab } from "./internal/seam.ts";

const states: ReadonlyMap<number, ObservationState> = new Map([
	[OBSERVER_WAITING, "waiting"],
	[OBSERVER_CURRENT, "current"],
	[OBSERVER_STALE, "stale"],
	[OBSERVER_UNAVAILABLE, "unavailable"],
	[OBSERVER_CLOSED, "closed"],
]);
export type ObservationState = "waiting" | "current" | "stale" | "unavailable" | "closed";

function u64(value: bigint): bigint {
	if (typeof value !== "bigint" || BigInt.asUintN(64, value) !== value) {
		throw new RangeError("expected an unsigned 64-bit integer");
	}
	return value;
}

function state(value: number): ObservationState {
	const name = states.get(value);
	if (name == null) throw new Error("unknown observer state");
	return name;
}

/** Start before reading. Finish with evidence from the same source, then
 * check state with a monotonic time in the same units as begin. */
export class Observer {
	readonly #bytes = new Uint8Array(OBSERVER_SIZE);
	begin(now: bigint): bigint | null {
		const ticket = hostS.glowcap_host_observer_begin(ab(this.#bytes), u64(now));
		return ticket === 0n ? null : ticket;
	}
	finish(ticket: bigint, evidence: { available: boolean; changed: boolean; resync: boolean }): ObservationState {
		const { available, changed, resync } = evidence;
		if (typeof available !== "boolean" || typeof changed !== "boolean" || typeof resync !== "boolean") {
			throw new TypeError("expected boolean observation evidence");
		}
		return state(hostS.glowcap_host_observer_finish(ab(this.#bytes), u64(ticket), +available, +changed, +resync));
	}
	invalidate(): void {
		hostS.glowcap_host_observer_invalidate(ab(this.#bytes));
	}
	close(): void {
		hostS.glowcap_host_observer_close(ab(this.#bytes));
	}
	state(now: bigint, maxAge: bigint): ObservationState {
		return state(hostS.glowcap_host_observer_state(ab(this.#bytes), u64(now), u64(maxAge)));
	}
}
