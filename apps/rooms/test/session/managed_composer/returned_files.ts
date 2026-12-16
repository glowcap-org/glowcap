// Files given back keep their notice exactly while they are in the box: a send
// that takes them, the person removing them, and the room's copy of their
// change each end it, and a send refused before it went out brings it back. A
// change let go in another window gives its files back to the window holding
// them. Words two changes gave back, joined as given, send as written.
import "../../support/match_media.ts";
import { createElement as h } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { ManagedSessionProvider } from "../../../web/ui/session/managed/context.tsx";
import { fakeHandle } from "../../support/managed_link.ts";
import type { ManagedRoomsSession } from "../../../web/ui/session/managed/session.ts";
import { assert, assertEquals } from "../../assert.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { verdictRefusal } from "../../../web/ui/session/managed/effects_link.ts";
import {
	composerWordsAside,
	composerWordsPlaced,
	filesFromElsewhere,
	returnedFilesClose,
} from "../../../lib/text/controls.ts";
import { closeFilesNote, readReturned, ReturnedNotice } from "../../../web/ui/composer/ReturnedNotice.tsx";
import { placeWords } from "../../../web/ui/session/managed/draft_projection.ts";
import { given } from "../../support/restore_marks.ts";
import { fixture, store, tick } from "./fixture.ts";
import { copyArrives, givenBack, takesFiles } from "./give_back.ts";
const { createRoomsBrowserController } = await import("../../../web/ui/controller/create_browser.ts");

type Fixture = ReturnType<typeof fixture>;

const filesNotice = composerWordsPlaced([{ kind: "uncertain", words: false, files: true, lost: 0 }], true);

/** Send `file` with no caption, which may not have gone out, and give it back
 * after "later typing". Answers the send's change. */
async function filesBack(f: Fixture, file: File): Promise<string> {
	takesFiles(f);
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
	const draft = store.activeDraft(f.page.projection);
	assertEquals([draft.text, draft.files, f.notice()], ["later typing", [file], [filesNotice]]);
	return sent;
}

Deno.test("files given back leave their notice with the send that takes them, and a refused send brings it back", async () => {
	const f = fixture();
	const file = new File(["bytes"], "kept.txt", { type: "text/plain" });
	try {
		await filesBack(f, file);
		f.session.drafts.flush = () => Promise.reject(new LocalRefusal("session-closed"));
		f.actions.send();
		for (let i = 0; i < 3; i++) await tick();
		const draft = () => store.activeDraft(f.page.projection);
		assertEquals([draft().files, f.notice()], [[file], [filesNotice]], "a refused send puts them back");
		f.session.drafts.flush = () => Promise.resolve();
		f.executing(() => new Promise(() => {}));
		f.actions.send();
		for (let i = 0; i < 3; i++) await tick();
		assertEquals([draft().text, draft().files, f.notice()], ["", [], []], "nothing asks for files just sent");
	} finally {
		f.close();
	}
});

Deno.test("files given back that the person removes take their notice with them", async () => {
	const f = fixture();
	const file = new File(["bytes"], "kept.txt", { type: "text/plain" });
	try {
		await filesBack(f, file);
		f.page.managedSession = f.session;
		const browser = createRoomsBrowserController(
			f.page,
			() => {},
			() => "/",
			() => Promise.reject(new Error("unexpected workspace open")),
		);
		browser.removeFile(0);
		assertEquals([store.activeDraft(f.page.projection).files, f.notice()], [[], []]);
	} finally {
		f.close();
	}
});

Deno.test("files given back leave their notice once the room's copy of their change arrives", async () => {
	const f = fixture();
	try {
		const sent = await filesBack(f, new File(["bytes"], "kept.txt", { type: "text/plain" }));
		copyArrives(f, sent);
		assertEquals([store.activeDraft(f.page.projection).files, f.notice()], [[], []]);
	} finally {
		f.close();
	}
});

/** End the change "sent elsewhere" with two files this window no longer
 * holds, given back into the first box. Answers the notice that asks for them. */
function lostFiles(f: Fixture): string {
	takesFiles(f);
	f.session.effects.end("sent elsewhere", {
		verdict: "receipt-lost",
		words: { conversation: f.first.persistId, text: "", files: 2 },
	});
	const lost = composerWordsPlaced([{ kind: "uncertain", words: false, files: false, lost: 2 }], false);
	assertEquals(f.notice(), [lost]);
	return lost;
}

Deno.test("files that did not come back stop asking for themselves on the box's next send", async () => {
	const f = fixture();
	try {
		lostFiles(f);
		f.executing(() => new Promise(() => {}));
		f.actions.setDraft("no files yet");
		f.actions.send();
		for (let i = 0; i < 3; i++) await tick();
		assertEquals(f.notice(), [], "the send answers them");
	} finally {
		f.close();
	}
});

Deno.test("the person closes the note about files that did not come back", () => {
	const f = fixture();
	try {
		lostFiles(f);
		const draft = store.activeDraft(f.page.projection);
		const session = fakeHandle<ManagedRoomsSession>({
			drafts: fakeHandle<ManagedRoomsSession["drafts"]>({ marks: f.marks }),
		});
		const markup = renderToStaticMarkup(
			h(ManagedSessionProvider, { value: session }, h(ReturnedNotice, { id: "first", draft })),
		);
		assert(markup.includes(`aria-label="${returnedFilesClose}"`), markup);
		const read = readReturned(f.marks, "first", f.marks.marks("first"), draft);
		assert(read != null, "the note says something");
		closeFilesNote(f.marks, "first", read);
		assertEquals(f.notice(), [], "closing it answers them");
	} finally {
		f.close();
	}
});

Deno.test("files that did not come back stop asking once they reach any box", () => {
	const f = fixture();
	const file = new File(["bytes"], "found.txt", { type: "text/plain" });
	try {
		lostFiles(f);
		const row = store.getConv(f.page.projection, f.first.key);
		assert(row?.type === "room", "the room is open");
		placeWords(
			f.page.projection,
			f.session,
			row,
			"a thread",
			{ text: "", files: [file] },
			"sent elsewhere",
			"uncertain",
		);
		assertEquals(f.notice(), [], "the box that asked for them");
		assertEquals(f.notice("a thread").length, 1, "the box they reached names them");
	} finally {
		f.close();
	}
});

Deno.test("files this window holds stay named once another window sends their words", async () => {
	const f = fixture();
	const file = new File(["bytes"], "kept.txt", { type: "text/plain" });
	try {
		const sent = await filesBack(f, file);
		// Another window sent the change's words, which ends its mark.
		f.marks.remove("first", sent);
		assertEquals(
			[store.activeDraft(f.page.projection).files, f.notice()],
			[[file], [filesFromElsewhere]],
			"the files stay, named",
		);
		f.executing(() => new Promise(() => {}));
		f.actions.send();
		for (let i = 0; i < 3; i++) await tick();
		assertEquals(f.notice(), [], "sending them ends the note");
	} finally {
		f.close();
	}
});

Deno.test("words that come back during an edit say so on the edit's box, and in full once it ends", () => {
	const f = fixture();
	try {
		const projection = f.page.projection;
		f.actions.setDraft("my message");
		const original = store.chatItem(projection, "ada", "caption", true);
		store.deliver(projection, f.first.key, { ...original, lineId: 7, held: true });
		store.startChange(projection, original.id, "new caption");
		givenBack(f, "");
		assertEquals(f.notice(), [composerWordsAside], "one line on the edit's box");
		f.actions.cancelChange();
		const words = composerWordsPlaced([{ kind: "unsent", words: true, files: false, lost: 0 }], true);
		assertEquals(
			[store.activeDraft(projection).text, f.notice()],
			["my message\n\nwords kept", [words]],
			"the whole line once it ends",
		);
	} finally {
		f.close();
	}
});

Deno.test("a send let go in another window gives its files back to the window holding them", async () => {
	const f = fixture();
	const file = new File(["bytes"], "held.txt", { type: "text/plain" });
	try {
		takesFiles(f);
		store.addDraftFiles(f.page.projection, [file]);
		let sent = "";
		f.executing((id) => {
			sent = id;
			Object.defineProperty(f.session, "pending", { configurable: true, value: [id] });
			return Promise.reject(new Error("admission acknowledgement lost"));
		});
		f.actions.send();
		for (let i = 0; i < 3; i++) await tick();
		f.actions.setDraft("later typing");
		Object.defineProperty(f.session, "pending", { configurable: true, value: [] });
		// The other window gave the change's words back into its own box.
		f.marks.add("first", given(sent, "words kept"));
		f.session.effects.end(sent, { verdict: "elsewhere" });
		const draft = store.activeDraft(f.page.projection);
		assertEquals([draft.text, draft.files], ["later typing", [file]], "the files come back here");
		const mark = f.marks.marks("first").find(({ operation }) => operation === sent);
		assert(mark != null, "the change's mark stays");
		assertEquals([mark.length, mark.files], ["words kept".length, 1], "the other window's words stay marked");
	} finally {
		f.close();
	}
});

Deno.test("words two never-sent changes gave back, joined as given, send as written", async () => {
	const roster = () => ["bo", "cy"].map((name) => ({ name, online: true, away: "", reachable: true }));
	const f = fixture({ roster });
	try {
		const row = store.getConv(f.page.projection, f.first.key);
		assert(row?.type === "room", "the room is open");
		store.put(f.page.projection, { ...row, audience: ["bo", "cy"] });
		givenBack(f, "", "/shrug one", "one");
		givenBack(f, "", "/join x", "two");
		f.actions.send();
		await tick();
		assertEquals(f.commands.map(([verb, args]) => [verb, args[1]]), [["say", "/shrug one\n\n/join x"]]);
	} finally {
		f.close();
	}
});
