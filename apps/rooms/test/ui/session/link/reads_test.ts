// A reader can wait for the session to free a read slot, and retirement
// releases that wait without starting work.
import { assert, assertEquals } from "../../../support/assert.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import { LOCAL_LIMITS } from "../../../../web/ui/session/changes/local_limits.ts";
import { SessionReads } from "../../../../web/ui/session/link/reads.ts";

Deno.test("a waiting read starts when the local read budget has room", async () => {
	const reads = new SessionReads();
	const slots = Array.from({ length: LOCAL_LIMITS.reads }, () => Promise.withResolvers<void>());
	const occupied = slots.map((slot) => reads.run(slot, () => slot.promise));
	let started = 0;
	const read = () => {
		started++;
		return Promise.resolve("seat");
	};
	const waiting = reads.runWhenReady("author", read);
	const otherView = reads.runWhenReady("author", read);
	try {
		const refusal = await reads.run("other", read).catch((error: unknown) => error);
		assert(LocalRefusal.is(refusal, "busy"), "ordinary reads still refuse at capacity");
		assertEquals(started, 0);
		slots[0].resolve();
		assertEquals(await Promise.all([waiting, otherView]), ["seat", "seat"]);
		assertEquals(started, 1);
		assertEquals(reads.active, LOCAL_LIMITS.reads - 1);
	} finally {
		for (const slot of slots) slot.resolve();
		await Promise.all(occupied);
		await reads.close();
	}
});

Deno.test("a waiting read ends when its owner stops", async () => {
	const reads = new SessionReads();
	const occupied = Promise.withResolvers<void>();
	const workers = Array.from({ length: LOCAL_LIMITS.reads }, () => reads.run({}, () => occupied.promise));
	const waiting = reads.runWhenReady("author", () => Promise.reject(new Error("read started after stop")));
	try {
		reads.stop();
		const refusal = await waiting.catch((error: unknown) => error);
		assert(LocalRefusal.is(refusal, "session-closed"), "retirement releases every waiting reader");
	} finally {
		occupied.resolve();
		await Promise.all(workers);
		await reads.close();
	}
});
