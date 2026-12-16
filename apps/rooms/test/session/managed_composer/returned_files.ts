// Files given back keep their notice exactly while they are in the box: a send
// that takes them, the person removing them, and the room's copy of their
// change each end it, and a send refused before it went out brings it back. A
// change let go in another window gives its files back to the window holding
// them. Words two changes gave back, joined as given, send as written.
import "../../support/match_media.ts";
import { assert, assertEquals } from "../../assert.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { verdictRefusal } from "../../../web/ui/session/managed/effects_link.ts";
import { composerWordsPlaced } from "../../../lib/text/controls.ts";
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

Deno.test("files that did not come back stop asking for themselves once a send carries files", async () => {
	const f = fixture();
	try {
		takesFiles(f);
		f.session.effects.end("sent elsewhere", {
			verdict: "receipt-lost",
			words: { conversation: f.first.persistId, text: "", files: 2 },
		});
		const lost = composerWordsPlaced([{ kind: "uncertain", words: false, files: false, lost: 2 }], false);
		assertEquals(f.notice(), [lost]);
		f.executing(() => new Promise(() => {}));
		f.actions.setDraft("no files yet");
		f.actions.send();
		for (let i = 0; i < 3; i++) await tick();
		assertEquals(f.notice(), [lost], "a send without files leaves them asked for");
		store.addDraftFiles(f.page.projection, [new File(["bytes"], "again.txt", { type: "text/plain" })]);
		f.actions.send();
		for (let i = 0; i < 3; i++) await tick();
		assertEquals(f.notice(), [], "files attached again and sent are not asked for");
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
