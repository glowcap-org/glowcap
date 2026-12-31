// The recovery card says what became of a change only when its own act ended
// it, and names the change, because the change's row is gone.
import { assert, assertEquals } from "../../../../support/assert.ts";
import { actVerdicts, type EndedSaid } from "../../../../../web/ui/session/changes/open_changes.ts";
import type { EndingListener } from "../../../../../web/ui/session/changes/effects.ts";
import { type ReceiptVerdict, verdictRefusal } from "../../../../../web/ui/session/changes/effects_link.ts";
import { LocalRefusal } from "../../../../../lib/text/failure.ts";

Deno.test("the recovery card names a change its act ended, and says nothing of one that ended on its own", async () => {
	let listening: EndingListener = () => {};
	const hear = (id: string, verdict: ReceiptVerdict) => listening(id, verdict, verdictRefusal(verdict));
	const said: [string, EndedSaid][] = [];
	const heard = actVerdicts({
		onEnded: (listener) => {
			listening = listener;
			return () => {};
		},
	}, (id, ended) => said.push([id, ended]));
	// Finishing a change whose receipt left: the act's own refusal is the verdict.
	await heard.run("gone", "Sending “hi” in garden", () => {
		hear("gone", "receipt-lost");
		return Promise.reject(verdictRefusal("receipt-lost"));
	});
	await heard.run("expired", "Changing a message in garden", () => {
		hear("expired", "result-expired");
		return Promise.resolve();
	});
	// An act that failed, whose change settles later in the background.
	const failed = await heard.run(
		"busy",
		"Taking back a message",
		() => Promise.reject(new LocalRefusal("change-busy")),
	)
		.then(() => null, (error: unknown) => error);
	hear("busy", "receipt-lost");
	assert(LocalRefusal.is(failed, "change-busy"), "an act's other refusal stays on its row");
	assertEquals(said, [
		["gone", {
			words: "Sending “hi” in garden: Rooms couldn’t confirm this, so it may not have gone through. " +
				"Look for it, and do it again if it is missing.",
			committed: false,
		}],
		["expired", {
			words:
				"Changing a message in garden: This change went through, but what it returned is no longer available.",
			committed: true,
		}],
	]);
});
