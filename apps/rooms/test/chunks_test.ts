// A part whose chunk failed to load is asked for again after its reader
// tries again, and one that arrived is fetched once.

import { assert, assertEquals } from "./assert.ts";
import { forgetFailedLoads, kept } from "../web/ui/chunks.ts";

Deno.test("a failed load stays the answer until it is forgotten, then is asked for again", async () => {
	let asked = 0;
	const part = kept(() => {
		asked += 1;
		return asked === 1 ? Promise.reject(new TypeError("offline")) : Promise.resolve("part");
	});
	const first = part();
	assertEquals(await first.catch((cause: unknown) => String(cause)), "TypeError: offline");
	assert(part() === first, "a redraw meets the same failure and starts no fetch");
	assertEquals(asked, 1);
	forgetFailedLoads();
	assertEquals(await part(), "part");
	forgetFailedLoads();
	assertEquals(await part(), "part", "a load that arrived is kept");
	assertEquals(asked, 2);
});
