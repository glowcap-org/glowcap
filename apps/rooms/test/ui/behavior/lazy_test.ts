// A part whose chunk failed to load is asked for again after its reader
// tries again, and one that arrived is fetched once.

import { assert, assertEquals } from "../../support/assert.ts";
import { createElement, Suspense } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import {
	arriving,
	forgetFailedLoads,
	forgetLostLoad,
	kept,
	lostLoad,
	prefetch,
} from "../../../web/ui/behavior/lazy.ts";

Deno.test("a failed load stays the answer until it is forgotten, then is asked for again", async () => {
	let asked = 0;
	const part = kept(() => {
		asked += 1;
		return asked === 1 ? Promise.reject(new TypeError("offline")) : Promise.resolve("part");
	});
	const first = part();
	const cause: unknown = await first.catch((cause: unknown) => cause);
	assertEquals(String(cause), "TypeError: offline");
	assert(lostLoad(cause), "the failure is known as a download that did not arrive");
	assert(!lostLoad(new TypeError("offline")), "a failure no load raised is a part that broke");
	assert(part() === first, "a redraw meets the same failure and starts no fetch");
	assertEquals(asked, 1);
	forgetFailedLoads();
	assertEquals(part.landed(), undefined);
	assertEquals(await part(), "part");
	assertEquals(part.landed(), "part");
	forgetFailedLoads();
	assertEquals(await part(), "part", "a load that arrived is kept");
	assertEquals(asked, 2);
});

Deno.test("a card that goes away forgets its own failed load and no other", async () => {
	const failing = () => {
		let asked = 0;
		const part = kept(() => {
			asked += 1;
			return Promise.reject(new TypeError("offline"));
		});
		return { part, asked: () => asked };
	};
	const [closed, standing] = [failing(), failing()];
	const cause = await closed.part().catch((cause: TypeError) => cause);
	await standing.part().catch(() => {});
	forgetLostLoad(cause);
	await closed.part().catch(() => {});
	await standing.part().catch(() => {});
	assertEquals([closed.asked(), standing.asked()], [2, 1]);
});

Deno.test("a prefetch and the part it is for share one load, and a failed prefetch leaves the part to ask again", async () => {
	let asked = 0;
	const part = kept(() => {
		asked += 1;
		return asked === 1 ? Promise.reject(new TypeError("offline")) : Promise.resolve("part");
	});
	prefetch(part);
	const early = part();
	await early.catch(() => {});
	await Promise.resolve();
	assertEquals(await part(), "part");
	prefetch(part);
	assertEquals(await part(), "part");
	assertEquals(asked, 2);
});

Deno.test("a late dismissal cannot restart a retry already in flight", async () => {
	const retry = Promise.withResolvers<string>();
	let calls = 0;
	const part = kept(() => ++calls === 1 ? Promise.reject(new Error("first")) : retry.promise);
	const error = await part().catch((cause: Error) => cause);
	if (!(error instanceof Error)) throw new Error("the first download succeeded");
	forgetFailedLoads();
	const second = part();
	forgetLostLoad(error);
	assert(part() === second, "dismissing the first error restarted its replacement");
	retry.resolve("ready");
	assertEquals([await second, calls], ["ready", 2]);
});

Deno.test("only the part that landed wakes its waiting views", async () => {
	const here = kept(() => Promise.resolve("here"));
	const other = kept(() => Promise.resolve("other"));
	const seen: string[] = [];
	here.subscribe(() => seen.push("here"));
	other.subscribe(() => seen.push("other"));
	const leave = here.subscribe(() => seen.push("closed"));
	leave();
	await here();
	assertEquals(seen, ["here"]);
	await other();
	assertEquals(seen, ["here", "other"]);
});

Deno.test("a prefetched part renders on the first pass without changing the promise", async () => {
	const part = kept(() => Promise.resolve({ Body: () => "ready" }));
	const pending = Object.freeze(part());
	await pending;
	const Body = arriving(part, (module) => module.Body);
	const output = renderToStaticMarkup(createElement(Suspense, { fallback: "waiting" }, createElement(Body)));
	assertEquals(output, "ready");
});
