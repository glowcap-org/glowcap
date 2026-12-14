// The conversation card's body load: a settle from an attempt that is no
// longer the latest leaves the state alone, a failure is the card's own
// refusal with the cause attached, and only an open card holds one.
import { assertEquals } from "./assert.ts";
import { bodyFailed, type BodyLoad, bodyStep, settleBody } from "../web/ui/cards/conv_body_load.ts";
import { LocalRefusal } from "../lib/text/failure.ts";

const unfetched: BodyLoad = { state: "unfetched" };
const loading: BodyLoad = { state: "loading" };

Deno.test("a settle from a superseded attempt does not replace the latest state", () => {
	const late = bodyFailed(new Error("the first attempt failed"), true);
	assertEquals(settleBody(loading, 1, 2, late).state, "loading");
	assertEquals(settleBody(loading, 2, 2, late).state, "failed");
});

Deno.test("a failure under an open card is the card's refusal with the cause", () => {
	const cause = new Error("the chunk did not arrive");
	const failed = bodyFailed(cause, true);
	if (failed.state !== "failed") throw new Error("expected a failed load");
	assertEquals(LocalRefusal.is(failed.cause, "conversation-details-unavailable"), true);
	assertEquals(failed.cause.cause, cause);
});

Deno.test("a failure while the card is closed leaves nothing fetched, and an unfetched load asks to fetch", () => {
	const ahead = bodyFailed(new Error("the fetch ahead failed"), false);
	assertEquals(ahead, unfetched);
	assertEquals(bodyStep(ahead, true), "fetch");
	// A failure the reader saw is forgotten as the card closes, so the next open fetches.
	const seen = bodyFailed(new Error("the open's own fetch failed"), true);
	assertEquals(bodyStep(seen, true), null);
	assertEquals(bodyStep(seen, false), "forget");
	assertEquals(bodyStep(loading, true), null);
	assertEquals(bodyStep(loading, false), null);
});
