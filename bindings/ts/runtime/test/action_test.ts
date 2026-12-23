import { answerGiftId, runAction } from "../action.ts";
import { Host } from "../host.ts";
import { HOST_ACTION_NEED_GIFT_ID } from "@glowcap/abi";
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

Deno.test("a refused gift id belongs to its Host", async () => {
	const host = new Host();
	await host.close();
	// The released Host refuses the gift id, as a handoff whose send failed does.
	await runAction(host, { kind: HOST_ACTION_NEED_GIFT_ID, ticket: 1n });
	const failures = host.takeFailures();
	assert(failures.length === 1, `one failure was retained: ${failures.length}`);
	assert(failures[0].operation === "handoff.gift", `operation: ${failures[0].operation}`);
	assert(failures[0].layer === "binding", `layer: ${failures[0].layer}`);
});
