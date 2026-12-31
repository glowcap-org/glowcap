import { answerGiftId, parkActions } from "../action.ts";
import { GlowcapError } from "../errors.ts";
import { L } from "../internal/layout.ts";
import {
	HOST_ACTION_CLOSE,
	HOST_ACTION_DIAL,
	HOST_ACTION_FLUSH,
	HOST_ACTION_SETTLE,
	INTERNAL,
	INVALID_ARGUMENT,
	NULL_POINTER,
	OK,
} from "@glowcap/abi";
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

Deno.test("a gift id the Host refuses as misuse settles its ticket as failed", () => {
	for (const [code, settles] of [[INVALID_ARGUMENT, 1], [NULL_POINTER, 1], [INTERNAL, 0]]) {
		const refusal = new GlowcapError(code, "refused");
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
		assert(observed === refusal, `the refusal ${code} went unreported`);
		assert(failed === settles, `the refusal ${code} reported the ticket failed ${failed} times`);
	}
});

Deno.test("a record that cannot be read costs only its own action", () => {
	const write = (out: Uint8Array, kind: number, ticket: bigint) => {
		out.fill(0);
		const record = new DataView(out.buffer);
		record.setUint32(L.HOST_ACTION_KIND_OFF, kind, true);
		record.setBigUint64(L.HOST_ACTION_TICKET_OFF, ticket, true);
		return record;
	};
	const settled: Array<[bigint, unknown]> = [];
	const recorded: unknown[] = [];
	const exhausted = new Error("out of memory");
	const lookup = new Error("session lookup failed");
	const queue = [HOST_ACTION_DIAL, HOST_ACTION_SETTLE, HOST_ACTION_FLUSH, HOST_ACTION_CLOSE, HOST_ACTION_DIAL];
	let pops = 0;
	const parked = parkActions({
		getSession: () => {
			throw lookup;
		},
		settleVow: (vow, outcome) => settled.push([vow, "err" in outcome ? outcome.err : null]),
		recordCallerlessBindingFailure: (_operation, error) => recorded.push(error),
		nextAction: (out) => {
			const kind = queue[pops++];
			if (kind === undefined) throw exhausted;
			const record = write(out, kind, BigInt(pops));
			// A settlement whose value names no argument kind.
			if (kind === HOST_ACTION_SETTLE) record.setUint32(L.HOST_ACTION_VALUE_OFF + L.ARG_KIND_OFF, 0xffff, true);
			return OK;
		},
	});
	const [before, after] = parked.actions;
	assert(parked.actions.length === 2, "only the two dials should survive");
	assert(before?.kind === HOST_ACTION_DIAL && before.ticket === 1n, "the earlier dial was lost");
	assert(after?.kind === HOST_ACTION_DIAL && after.ticket === 5n, "the later dial was lost");
	assert(recorded.length === 3 && recorded[0] instanceof GlowcapError, "the refusal was not recorded once");
	assert(recorded[1] === lookup && recorded[2] === lookup, "each failed lookup should cost one action");
	assert(settled.length === 1 && settled[0][0] === 2n, "the unreadable settlement left its promise pending");
	assert(settled[0][1] === recorded[0], "the promise did not receive the refusal");
	assert(parked.failure?.error === exhausted, "the failed pop was not reported");
});
