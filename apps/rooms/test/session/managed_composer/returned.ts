// Words and files a send gives back take one rule in the message box: they
// fill it, or follow the message there after a blank line. Their mark names
// exactly what came back, so the room's copy of the send takes out just that,
// every tab's notice line says it, and a send that never went out keeps it.
import { assertEquals } from "../../assert.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { verdictRefusal } from "../../../web/ui/session/managed/effects_link.ts";
import { restoredMarksOf, RestoreMarks } from "../../../web/ui/session/managed/restore_marks.ts";
import { readReturned } from "../../../web/ui/composer/ReturnedNotice.tsx";
import { composerWordsAside, composerWordsPlaced } from "../../../lib/text/controls.ts";
import { memoryStorage, noOtherTab, WORKSPACE } from "../../support/restore_marks.ts";
import { fixture, store, tick } from "./fixture.ts";
import { copyArrives, givenBack, takesFiles } from "./give_back.ts";

for (const edited of [false, true]) {
	Deno.test(`words given back after a message ${edited ? "and changed since stay" : "leave"} when the copy arrives`, () => {
		const f = fixture();
		try {
			givenBack(f, "already typed");
			if (edited) f.actions.setDraft("already typed\n\nwords kept, changed");
			copyArrives(f, "before the reload");
			const box = edited ? "already typed\n\nwords kept, changed" : "already typed";
			assertEquals([store.activeDraft(f.page.projection).text, f.drafts.at(-1)], [box, ["first", box]]);
		} finally {
			f.close();
		}
	});
}

Deno.test("words given back after a message whose copy the room already shows leave at once", () => {
	const f = fixture();
	try {
		store.withCopy(f.page.projection, f.first.key, undefined, "before the reload");
		givenBack(f, "already typed");
		assertEquals(store.activeDraft(f.page.projection).text, "already typed");
	} finally {
		f.close();
	}
});

for (const caption of ["a caption", ""]) {
	Deno.test(`an upload ${caption === "" ? "with no caption" : "with a caption"} given back after typing brings its files`, async () => {
		const f = fixture();
		const file = new File(["bytes"], "kept.txt", { type: "text/plain" });
		try {
			takesFiles(f);
			if (caption !== "") f.actions.setDraft(caption);
			store.addDraftFiles(f.page.projection, [file]);
			let sent = "";
			f.executing((id) => {
				sent = id;
				f.actions.setDraft("later typing");
				Object.defineProperty(f.session, "pending", { configurable: true, value: [] });
				store.endChange(f.page.projection, id, {
					committed: false,
					refusal: refusalText(verdictRefusal("receipt-lost")),
				});
				return Promise.reject(verdictRefusal("receipt-lost"));
			});
			f.actions.send();
			for (let i = 0; i < 3; i++) await tick();
			const draft = () => store.activeDraft(f.page.projection);
			assertEquals(
				[draft().text, draft().files, f.notice()],
				[
					caption === "" ? "later typing" : `later typing\n\n${caption}`,
					[file],
					[composerWordsPlaced([{ kind: "uncertain", words: caption !== "", files: true, lost: 0 }], true)],
				],
			);
			copyArrives(f, sent);
			assertEquals([draft().text, draft().files], ["later typing", []], "the copy takes out what came back");
		} finally {
			f.close();
		}
	});
}

Deno.test("the notice of words given back shows in another tab, says one line on an edit, and goes with the mark", () => {
	const shared = memoryStorage();
	let heard: (key: string | null) => void = () => {};
	const other = new RestoreMarks(WORKSPACE, shared.storage, (listener) => {
		heard = listener;
		return () => {};
	});
	const f = fixture({}, undefined, new RestoreMarks(WORKSPACE, shared.storage, noOtherTab));
	try {
		const projection = f.page.projection;
		f.actions.setDraft("already typed");
		const original = store.chatItem(projection, "ada", "caption", true);
		store.deliver(projection, f.first.key, { ...original, lineId: 7, held: true });
		store.startChange(projection, original.id, "new caption");
		givenBack(f, "");
		const said = [composerWordsPlaced([{ kind: "unsent", words: true, files: false, lost: 0 }], true)];
		const saved = "already typed\n\nwords kept";
		f.actions.setDraft(saved);
		assertEquals(
			f.notice(),
			[composerWordsAside],
			"an open edit says one line, even when it reads as the saved message",
		);
		f.actions.setDraft("new caption");
		heard(`${restoredMarksOf(WORKSPACE)}first`);
		assertEquals(
			[readReturned(other, "first", other.marks("first"), { text: saved })?.said],
			said,
			"another tab showing the saved message says it",
		);
		f.actions.cancelChange();
		assertEquals([store.activeDraft(projection).text, f.notice()], [saved, said], "the edit ends on the words");
		f.actions.setDraft(`${saved}, changed`);
		heard(`${restoredMarksOf(WORKSPACE)}first`);
		assertEquals([f.notice(), other.marks("first")], [[], []], "the notice goes with the mark");
	} finally {
		f.close();
		other.stop();
	}
});

Deno.test("words given back that a resend could not send stay words", async () => {
	const f = fixture();
	try {
		givenBack(f, "", "/shrug x");
		const flush = f.session.drafts.flush;
		f.session.drafts.flush = () => Promise.reject(new LocalRefusal("session-closed"));
		f.actions.send();
		await tick();
		assertEquals(store.activeDraft(f.page.projection).text, "/shrug x", "the refused send puts them back");
		f.session.drafts.flush = flush;
		f.actions.send();
		await tick();
		assertEquals(f.commands.map(([verb, args]) => [verb, args[1]]), [["say", "/shrug x"]]);
	} finally {
		f.close();
	}
});
