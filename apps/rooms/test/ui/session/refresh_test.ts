// Inventory refreshes coalesce notifications and drop results after the view closes.
import { assertEquals } from "../../support/assert.ts";
import { refreshing } from "../../../web/ui/session/refresh.ts";

Deno.test("a burst during an inventory read replaces a stale answer or failure with one read", async () => {
	const reads: PromiseWithResolvers<string>[] = [];
	const shown: string[] = [];
	const inventory = refreshing(
		() => {
			const read = Promise.withResolvers<string>();
			reads.push(read);
			return read.promise;
		},
		(value) => shown.push(value),
		() => shown.push("failed"),
	);
	inventory.refresh();
	inventory.refresh();
	inventory.refresh();
	assertEquals(reads.length, 1);
	reads[0].resolve("stale");
	await Promise.resolve();
	assertEquals(reads.length, 2);
	inventory.refresh();
	reads[1].reject(new Error("stale"));
	await Promise.resolve();
	assertEquals(reads.length, 3);
	reads[2].resolve("current");
	await Promise.resolve();
	assertEquals(shown, ["current"]);
	inventory.refresh();
	reads[3].reject(new Error("current"));
	await Promise.resolve();
	assertEquals(shown, ["current", "failed"]);
	inventory.close();
});

Deno.test("closing the inventory drops late responses and queued refreshes", async () => {
	for (const failure of [false, true]) {
		let calls = 0;
		const read = Promise.withResolvers<string>();
		const shown: string[] = [];
		const inventory = refreshing(
			() => {
				calls++;
				return read.promise;
			},
			(value) => shown.push(value),
			() => shown.push("failed"),
		);
		inventory.refresh();
		inventory.refresh();
		inventory.close();
		inventory.refresh();
		if (failure) read.reject(new Error("late"));
		else read.resolve("late");
		await Promise.resolve();
		assertEquals(calls, 1);
		assertEquals(shown, []);
	}
});
