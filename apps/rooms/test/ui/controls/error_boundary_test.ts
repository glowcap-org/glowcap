// A boundary's failure belongs to what it stood over when it failed, and is
// dropped as the boundary comes to stand over something else or goes away.

import "../../support/match_media.ts";
import { assertEquals } from "../../support/assert.ts";
import { kept } from "../../../web/ui/behavior/lazy.ts";
import { ErrorBoundary } from "../../../web/ui/controls/ErrorBoundary.tsx";

const failed = new Error("the log broke");
const held = { failed, part: "message log", over: "room-a" };
const moved = (part: string, over: string | null | undefined) =>
	ErrorBoundary.getDerivedStateFromProps({ part, over, children: null }, held);

Deno.test("a failure stays while its boundary stands over the same thing", () => {
	assertEquals(moved("message log", "room-a"), null);
});

Deno.test("a failure is dropped in the commit that moves its boundary", () => {
	assertEquals(moved("message log", "room-b"), { failed: null, part: "message log", over: "room-b" });
	assertEquals(moved("member list", "room-a"), { failed: null, part: "member list", over: "room-a" });
	assertEquals(moved("message log", null), { failed: null, part: "message log", over: null });
});

Deno.test("a failure caught after a move is kept as the new part's own", () => {
	const after = { ...held, ...moved("message log", "room-b"), ...ErrorBoundary.getDerivedStateFromError(failed) };
	assertEquals(
		ErrorBoundary.getDerivedStateFromProps({ part: "message log", over: "room-b", children: null }, after),
		null,
	);
	assertEquals(after.failed, failed);
});

Deno.test("a card that closes on a failed download lets the next one fetch again", async () => {
	let asked = 0;
	const part = kept(() => {
		asked += 1;
		return Promise.reject(new TypeError("offline"));
	});
	const lost = await part().catch((cause: TypeError) => cause);
	const card = new ErrorBoundary({ part: "details", children: null });
	card.state = { ...card.state, ...ErrorBoundary.getDerivedStateFromError(lost) };
	card.componentWillUnmount();
	await part().catch(() => {});
	assertEquals(asked, 2);
});
