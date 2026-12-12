// A posted control waits for Rooms to observe its outcome.
import { liveAnswerUnconfirmed, liveSettingUnconfirmed, liveStopUnconfirmed } from "../../lib/text/live_opened.ts";
import { waitForActConfirmation } from "../../web/ui/live/act.ts";
import { assertEquals } from "../assert.ts";

Deno.test("a posted control reports when confirmation is missing", async () => {
	for (
		const [verb, message] of [
			["answer", liveAnswerUnconfirmed],
			["stop", liveStopUnconfirmed],
			["set", liveSettingUnconfirmed],
		] as const
	) {
		assertEquals(await waitForActConfirmation(new AbortController().signal, verb, 0), message);
	}

	const closing = new AbortController();
	const waiting = waitForActConfirmation(closing.signal, "answer");
	closing.abort();
	assertEquals(await waiting, undefined);
	assertEquals(await waitForActConfirmation(closing.signal, "stop"), undefined);
});
