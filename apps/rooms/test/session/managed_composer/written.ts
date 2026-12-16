// Words given back hold exactly what was sent, and sent again unchanged they
// go out as written, even when they read as a command. Once the person edits
// them, the composer reads them as anything typed.
import { assertEquals } from "../../assert.ts";
import { fixture, store, tick } from "./fixture.ts";

/** The text `typed` says when sent fresh. */
async function sentFresh(typed: string): Promise<[string, string[]][]> {
	const f = fixture();
	try {
		f.actions.setDraft(typed);
		f.actions.send();
		await tick();
		return f.commands;
	} finally {
		f.close();
	}
}

for (const edited of [false, true]) {
	Deno.test(`words given back that read as a command send ${edited ? "as typed once edited" : "as written"}`, async () => {
		const f = fixture();
		try {
			f.session.effects.end("from another client", {
				verdict: "not-sent",
				words: { conversation: f.first.persistId, text: "/shrug x" },
			});
			assertEquals(store.activeDraft(f.page.projection).text, "/shrug x", "the box holds exactly what was sent");
			if (edited) f.actions.setDraft("/shrug y");
			f.actions.send();
			await tick();
			assertEquals(
				f.commands.map(([verb, args]) => [verb, args[1]]),
				edited ? (await sentFresh("/shrug y")).map(([verb, args]) => [verb, args[1]]) : [["say", "/shrug x"]],
			);
		} finally {
			f.close();
		}
	});
}
