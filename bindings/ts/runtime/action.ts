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
	HOST_ACTION_FAIL,
	HOST_ACTION_RESUME,
	HOST_ACTION_SETTLE,
	INTERNAL,
	INVALID_ARGUMENT,
	NULL_POINTER,
	WOULD_BLOCK,
} from "@glowcap/abi";
import { decodeHostAction, dispatchHostAction, type HostAction } from "./internal/host_action.ts";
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

/** The executor is deliberately dumb: every decision was already made in the
 * core; each arm is pure I/O or marshalling. The kind inventory lives in the
 * generated `dispatchHostAction`: a new kind fails generate/check. */
export async function runAction(host: Host, action: ParkedAction): Promise<void> {
	// A retired wrapper clears its address. A replacement at that address
	// cannot inherit the old wrapper's FLUSH or CLOSE.
	const target = "target" in action && action.target?.raw === action.session ? action.target : undefined;
	await dispatchHostAction(action, {
		dial: (a) => {
			// Started, not awaited. A dial can itself need this host's drains and
			// serve loops: a signaling dial (ADR-0035) round-trips OCapN messages
			// on an existing session before its channel exists, and the serve
			// loop that must read those replies awaits this very drain at its
			// feed's unwind: awaiting the dial here starves the exchange the
			// dial waits on. The ticket contract is already asynchronous:
			// `runDialTicket` reports `glowcap_host_dialed` / `dial_failed`
			// whenever it settles, and the follow-up kick drains what that
			// report queued. (Lazy import: action ↔ dial would cycle through
			// Host if required eagerly.)
			host.startDialTask(a.ticket, a.routeIndex, async (signal) => {
				if (signal.aborted) return;
				const { runDialTicket } = await import("./dial.ts");
				await runDialTicket(host, a.ticket, a.routeIndex, signal);
				// A CANCEL_DIAL waits for this task, so it leaves a retry to the Host.
				if (!host.released) await host.tryActions();
			});
		},
		cancelDial: (a) => {
			host.startDialCancellation(a.ticket, a.routeIndex);
		},
		flush: () => {
			// The session's writer owns the write, so this drain, and the serve
			// loop running it, keeps reading while the partner is slow to. A
			// write failure retires only that session, never this Host drain.
			target?.requestFlush();
		},
		close: (a) => {
			// The writer drains what the core queued ahead of this CLOSE, then
			// commits retirement and settles an explicit close. The asynchronous
			// Channel.close() barrier stays with Session.close() or the serve pump.
			target?.closeAfterFlush(a.result);
		},
		needGiftId: (a) => {
			answerGiftId(
				() => crypto.getRandomValues(new Uint8Array(32)),
				(id) => checkHost(hostS.glowcap_host_provide_gift_id(host.raw, a.ticket, id, 32n)),
				() => checkHost(hostS.glowcap_host_gift_id_failed(host.raw, a.ticket)),
			);
		},
		settle: (a) => {
			host.settleVow(a.ticket, { ok: a.value });
		},
		fail: (a) => {
			host.settleVow(a.ticket, { err: vowFailure(a.result, a.message, a.cause) });
		},
		resume: (_a) => {
			// parkActions normally consumes this as its `yielded` result; retain
			// the exhaustive generated handler for direct runAction callers.
		},
	});
}
