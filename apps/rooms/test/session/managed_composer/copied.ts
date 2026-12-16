// Words the page puts back for a send whose copy the room's lines already hold
// leave the message box at once, as they would when the copy arrived.
import { assertEquals } from "../../assert.ts";
import { fixture, store } from "./fixture.ts";

Deno.test("words given back for a send whose copy the room already shows leave the box at once", () => {
	const f = fixture();
	try {
		const line = store.chatItem(f.page.projection, "ada", "already there", true);
		store.deliver(f.page.projection, f.first.key, {
			...line,
			lineId: 4,
			...store.withCopy(f.page.projection, f.first.key, undefined, "before the reload"),
		});
		f.session.effects.end("before the reload", {
			verdict: "receipt-lost",
			words: { conversation: f.first.persistId, text: "already there" },
		});
		assertEquals(
			[f.restores, store.activeDraft(f.page.projection).text, f.drafts.at(-1)],
			[[[f.first.persistId, "before the reload"]], "", [f.first.persistId, ""]],
			"the words go back marked, and the copy the room shows takes them out",
		);
	} finally {
		f.close();
	}
});
