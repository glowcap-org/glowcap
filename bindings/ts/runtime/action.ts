// Host-action park + execute: the embedder-contract switch the CapTP host
// drain runs. `Host` owns park/kick/vows and the Session registry; decode/types
// come from the generated `internal/host_action.ts`
// (`zig build gen-binding-host-action`); this module owns the canonical
// pop-until-WOULD_BLOCK drain (`glowcap_host_next_action`, the one-loop rule),
// then runs each parked arm (dial, flush, close, gift-id entropy, settle,
// fail) after the pops, so async I/O never runs while a borrowed action view
// is live and no FFI callback is minted per drain. The pop-based drain is
// also the only shape every FFI target has: the wasm32 browser adapter carries
// only the fixed behavior and hosted-retirement callback shapes, so a hooks-
// buffer drain could never run there.

import { hostS } from "./internal/ffi/host.ts";
import type { Ptr } from "./internal/ffi/runtime.ts";
import { L } from "./internal/layout.ts";
import {
	HOST_ACTION_CANCEL_DIAL,
	HOST_ACTION_CLOSE,
	HOST_ACTION_DIAL,
	HOST_ACTION_FAIL,
	HOST_ACTION_FLUSH,
	HOST_ACTION_NEED_GIFT_ID,
	HOST_ACTION_RESUME,
	HOST_ACTION_SETTLE,
	INTERNAL,
	INVALID_ARGUMENT,
	NULL_POINTER,
	WOULD_BLOCK,
} from "@glowcap/abi";
import { decodeHostAction, type HostAction } from "./internal/host_action.ts";
import { asGlowcapError, checkHost, GlowcapError, retainSecondaryFailure, vowFailure } from "./errors.ts";
import type { Host } from "./host.ts";
import type { Session } from "./session.ts";
import type { Argument } from "./value.ts";

export type { HostAction };

/** The Host supplies the record, its session, and where to report an unreadable record. */
export interface ActionHost {
	nextAction(out: Uint8Array): number;
	getSession(ptr: Ptr): Session | undefined;
	settleVow(vow: bigint, outcome: { ok: Argument } | { err: GlowcapError }): void;
	recordCallerlessBindingFailure(operation: string, error: unknown): void;
}

/** Answer one gift-id action, by the rule `glowcap_host_provide_gift_id`
 * states. A misused call leaves the ticket pending, so `failed` settles it. Any
 * other refusal has settled it already. Throws the refusal. Package-internal and
 * exported for the pure binding-boundary regression. */
export function answerGiftId(
	draw: () => Uint8Array,
	provide: (id: Uint8Array) => void,
	failed: () => void,
): void {
	let id: Uint8Array;
	try {
		id = draw();
	} catch {
		failed();
		return;
	}
	try {
		provide(id);
	} catch (refusal) {
		if (GlowcapError.is(refusal) && (refusal.code === INVALID_ARGUMENT || refusal.code === NULL_POINTER)) {
			try {
				failed();
			} catch (error) {
				retainSecondaryFailure(refusal, error);
			}
		}
		throw refusal;
	}
}

type SessionAction = Extract<HostAction, { session: Ptr }>;
type ParkedAction = Exclude<HostAction, SessionAction> | (SessionAction & { target: Session | undefined });

/** One drain's popped actions. `failure` is the refused pop that stopped the
 * drain. The actions before it are already out of the Host's queue, so the
 * caller still runs them and then reports the failure. */
export interface Parked {
	actions: ParkedAction[];
	yielded: boolean;
	failure?: { error: unknown };
}

/** Pop every pending embedder action (`nextAction` until
 * WOULD_BLOCK); return them decoded, in queue order. A popped action's byte
 * views are host-owned and valid only until the next pop frees them, so
 * `decodeHostAction` copies each out before the loop continues. Resolve session
 * addresses here, before an awaited action can let a reconnect reuse one. */
export function parkActions(host: ActionHost): Parked {
	const parked: ParkedAction[] = [];
	const out = new Uint8Array(L.HOST_ACTION_SIZE);
	const record = new DataView(out.buffer);
	while (true) {
		try {
			const rc = host.nextAction(out);
			if (rc === WOULD_BLOCK) return { actions: parked, yielded: false };
			checkHost(rc);
		} catch (error) {
			return { actions: parked, yielded: false, failure: { error } };
		}
		// Once popped, a record cannot be retried. Decoding it and
		// resolving its original session belong to that one action.
		try {
			const action = decodeHostAction(record);
			if (action.kind === HOST_ACTION_RESUME) return { actions: parked, yielded: true };
			parked.push(
				"session" in action ? Object.assign(action, { target: host.getSession(action.session) }) : action,
			);
		} catch (error) {
			// An unreadable settlement still owes its promise this refusal.
			const kind = record.getUint32(L.HOST_ACTION_KIND_OFF, true);
			if (kind === HOST_ACTION_SETTLE || kind === HOST_ACTION_FAIL) {
				host.settleVow(record.getBigUint64(L.HOST_ACTION_TICKET_OFF, true), {
					err: asGlowcapError(error, INTERNAL),
				});
			}
			host.recordCallerlessBindingFailure("host.action", error);
		}
	}
}

/** Start each effect synchronously. The drain owns the turn between actions.
 * A dial must not block the drain that can deliver its own answer. */
export function runAction(host: Host, action: ParkedAction): void {
	switch (action.kind) {
		case HOST_ACTION_DIAL:
			host.startDialTask(action.ticket, action.routeIndex, async (signal) => {
				if (signal.aborted) return;
				const { runDialTicket } = await import("./dial.ts");
				await runDialTicket(host, action.ticket, action.routeIndex, signal);
				// A CANCEL_DIAL waits for this task, so leave a retry to the Host.
				if (!host.released) await host.tryActions();
			});
			return;
		case HOST_ACTION_CANCEL_DIAL:
			host.startDialCancellation(action.ticket, action.routeIndex);
			return;
		case HOST_ACTION_FLUSH:
		case HOST_ACTION_CLOSE: {
			// A replacement at the same address cannot inherit an old action.
			const target = action.target;
			if (target == null || target.raw !== action.session) return;
			if (action.kind === HOST_ACTION_FLUSH) target.requestFlush();
			else target.closeAfterFlush(action.result);
			return;
		}
		case HOST_ACTION_NEED_GIFT_ID:
			answerGiftId(
				() => crypto.getRandomValues(new Uint8Array(32)),
				(id) => checkHost(hostS.glowcap_host_provide_gift_id(host.raw, action.ticket, id, 32n)),
				() => checkHost(hostS.glowcap_host_gift_id_failed(host.raw, action.ticket)),
			);
			return;
		case HOST_ACTION_SETTLE:
			host.settleVow(action.ticket, { ok: action.value });
			return;
		case HOST_ACTION_FAIL:
			host.settleVow(action.ticket, { err: vowFailure(action.result, action.message, action.cause) });
			return;
		case HOST_ACTION_RESUME:
			// parkActions normally consumes this as its yielded result.
			return;
		default:
			action satisfies never;
			throw new GlowcapError(INVALID_ARGUMENT, "unknown host action");
	}
}
