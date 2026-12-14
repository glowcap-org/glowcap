// The conversation card's body load: a settle from an attempt that is no
// longer the latest leaves the state alone, and a failure is the card's own
// refusal with the cause attached.
import "./support/match_media.ts";
import { assertEquals } from "./assert.ts";
import { bodyFailed, settleBody } from "../web/ui/cards/ConvCard.tsx";
import { LocalRefusal } from "../lib/text/failure.ts";

Deno.test("a settle from a superseded attempt does not replace the latest state", () => {
	const late = bodyFailed(new Error("the first attempt failed"));
	assertEquals(settleBody({ state: "loading" }, 1, 2, late).state, "loading");
	assertEquals(settleBody({ state: "loading" }, 2, 2, late).state, "failed");
});

Deno.test("a failure settles to the card's refusal with the cause", () => {
	const cause = new Error("the chunk did not arrive");
	const failed = bodyFailed(cause);
	if (failed.state !== "failed") throw new Error("expected a failed load");
	assertEquals(LocalRefusal.is(failed.cause, "conversation-details-unavailable"), true);
	assertEquals(failed.cause.cause, cause);
});
