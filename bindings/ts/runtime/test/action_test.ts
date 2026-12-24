import { answerGiftId, parkActions } from "../action.ts";
import { GlowcapError } from "../errors.ts";
import { L } from "../internal/layout.ts";
import { HOST_ACTION_DIAL, HOST_ACTION_SETTLE, OK, WOULD_BLOCK } from "@glowcap/abi";
import { assert } from "../../test/assert.ts";

Deno.test("gift-id completion reports only entropy failure", () => {
	const entropyFailure = new Error("entropy unavailable");
	let failed = 0;
	answerGiftId(
		() => {
			throw entropyFailure;
		},
		() => {
			throw new Error("entropy failure reached provide");
		},
		() => failed++,
	);
	assert(failed === 1, "entropy failure did not complete the ticket as failed");
});

Deno.test("gift-id completion preserves a provide refusal", () => {
	const refusal = new Error("ticket refused");
	let failed = 0;
	let observed: unknown = null;
	try {
		answerGiftId(
			() => new Uint8Array(32),
			() => {
				throw refusal;
			},
			() => failed++,
		);
	} catch (error) {
		observed = error;
	}
	assert(observed === refusal, "provide refusal identity changed");
	assert(failed === 0, "provide refusal was misreported as entropy failure");
});

Deno.test("a record that cannot be read keeps the actions popped before it", () => {
	const write = (out: Uint8Array, kind: number, ticket: bigint) => {
		out.fill(0);
		const record = new DataView(out.buffer);
		record.setUint32(L.HOST_ACTION_KIND_OFF, kind, true);
		record.setBigUint64(L.HOST_ACTION_TICKET_OFF, ticket, true);
		return record;
	};
	const settled: Array<[bigint, unknown]> = [];
	let pops = 0;
	const parked = parkActions({
		settleVow: (vow, outcome) => settled.push([vow, "err" in outcome ? outcome.err : null]),
		nextAction: (out) => {
			pops++;
			if (pops === 1) write(out, HOST_ACTION_DIAL, 7n);
			// A settlement whose value names no argument kind.
			else if (pops === 2) {
				write(out, HOST_ACTION_SETTLE, 9n).setUint32(L.HOST_ACTION_VALUE_OFF + L.ARG_KIND_OFF, 0xffff, true);
			} else return WOULD_BLOCK;
			return OK;
		},
	});
	assert(parked.actions.length === 1 && parked.actions[0].kind === HOST_ACTION_DIAL, "the popped dial was dropped");
	assert(parked.failure?.error instanceof GlowcapError, "the refusal was not reported");
	assert(pops === 2, "the drain kept popping after a refusal");
	assert(settled.length === 1 && settled[0][0] === 9n, "the unreadable settlement left its promise pending");
	assert(settled[0][1] === parked.failure?.error, "the promise did not receive the refusal");
});
