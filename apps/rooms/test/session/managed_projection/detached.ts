// An edit whose line leaves the log keeps the words the person changed: they
// fill the empty message the session keeps for the box, or follow it, and the
// session keeps the result, so the next session update and a reload show them
// too. An edit the person did not change gives back nothing.
import { assertEquals } from "../../assert.ts";
import * as store from "../../../web/ui/store.ts";
import { editLosesWords } from "../../../web/ui/build_reload.ts";
import { composerWordsPlaced } from "../../../lib/text/controls.ts";
import { fixture, room } from "./fixture.ts";

for (const saved of ["", "my message"]) {
	Deno.test(`an edit whose line was taken back keeps its words ${saved === "" ? "in the empty box" : "after the message"}`, () => {
		const row = { ...room(), draft: saved };
		const f = fixture(row);
		const stop = f.projection.bind();
		try {
			const projection = f.page.projection;
			const key = f.selected().key;
			const original = store.chatItem(projection, "ada", "caption", true);
			store.deliver(projection, key, { ...original, lineId: 7, held: true });
			store.startChange(projection, original.id, "caption");
			store.setDraft(projection, "new caption", key);
			store.updateItem(projection, key, original.id, { withdrawn: true });
			const words = saved === "" ? "new caption" : "my message\n\nnew caption";
			const draft = () => store.draftFor(projection, key);
			assertEquals(
				[draft().text, draft().changing, f.notice()],
				[words, undefined, [
					composerWordsPlaced([{ kind: "edit", words: true, files: false, lost: 0 }], saved !== ""),
				]],
			);
			// The session keeps them, so a reload asks nothing and loses nothing.
			assertEquals(f.staged(), words);
			assertEquals(editLosesWords(projection), false);
			// The next session update shows what the session keeps.
			f.apply();
			assertEquals(draft().text, words);
		} finally {
			stop();
			f.close();
		}
	});
}

Deno.test("an unchanged edit whose line was taken back gives back nothing and shows the saved message", () => {
	const f = fixture({ ...room(), draft: "my message" });
	const stop = f.projection.bind();
	try {
		const projection = f.page.projection;
		const key = f.selected().key;
		const original = store.chatItem(projection, "ada", "caption", true);
		store.deliver(projection, key, { ...original, lineId: 7, held: true });
		store.startChange(projection, original.id, "caption");
		store.updateItem(projection, key, original.id, { withdrawn: true });
		const draft = store.draftFor(projection, key);
		assertEquals([draft.text, draft.changing, f.notice()], ["my message", undefined, []]);
	} finally {
		stop();
		f.close();
	}
});

Deno.test("words put back for a send whose copy arrived before the session held their draft leave once it does", () => {
	const f = fixture(room());
	try {
		const projection = f.page.projection;
		store.withCopy(projection, "orchard", undefined, "send");
		f.restored("later", "send", "the words");
		f.apply();
		const later = { ...room(), id: "later", name: "orchard", draft: "the words" };
		f.current.intent.conversations.push(later);
		f.apply();
		const row = store.convByPersistId(projection, "later");
		assertEquals(row == null ? null : store.draftFor(projection, row.key).text, "");
	} finally {
		f.close();
	}
});
