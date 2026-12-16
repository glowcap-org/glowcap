// A send the room's rate refuses before it goes out says so once, beside the
// box that holds its words and files again. The refusal speaks for them while
// it stands, its timer run out or not, so the line about words given back
// stays quiet about them, and the same words go again exactly as they went.
// That line still speaks for words another change gives back, for the words
// an edit sets aside, and for the refused words after a reload.
import "../../support/match_media.ts";
import { createElement as h, Fragment } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { RoomsError } from "../../../lib/error_codes.ts";
import { RoomsProjectionProvider } from "../../../web/ui/hooks.ts";
import { activeRefusal, remaining } from "../../../web/ui/admission_feedback.ts";
import { RestoreMarks } from "../../../web/ui/session/managed/restore_marks.ts";
import { composerWordsAside, composerWordsPlaced } from "../../../lib/text/controls.ts";
import { memoryStorage, noOtherTab, WORKSPACE } from "../../support/restore_marks.ts";
import { ManagedSessionProvider } from "../../../web/ui/session/managed/context.tsx";
import { SendFeedback } from "../../../web/ui/composer/SendFeedback.tsx";
import { assert, assertEquals } from "../../assert.ts";
import { fixture, store, tick } from "./fixture.ts";
import { givenBack, takesFiles } from "./give_back.ts";

type Fixture = ReturnType<typeof fixture>;

/** Send what the first box holds, which the room's rate refuses before it
 * goes out, once the session prepared it when `prepared`. Answers the change
 * the send named. */
async function refused(f: Fixture, prepared = false): Promise<string> {
	let sent = "";
	f.executing(async (id, prepare) => {
		sent = id;
		if (prepared) await prepare();
		throw new RoomsError("rate-limited", "retry-after-ms=1; scope=message; owner=session");
	});
	f.actions.send();
	for (let i = 0; i < 3; i++) await tick();
	assert(sent !== "", "the send named its change");
	return sent;
}

/** The feedback the first box shows, as the composer renders it. */
function rendered(f: Fixture): string {
	// A static render reads the store's first state unless told otherwise.
	f.page.projection.api.getInitialState = f.page.projection.api.getState;
	return renderToStaticMarkup(
		h(
			RoomsProjectionProvider,
			{ value: f.page.projection },
			h(
				ManagedSessionProvider,
				{ value: f.session },
				h(SendFeedback, {
					action: `send:${store.draftKey(f.first.key)}`,
					id: store.draftKey(f.first.persistId),
					draft: store.activeDraft(f.page.projection),
				}),
			),
		),
	);
}

/** Each feedback line the first box shows, by its class. */
function feedback(f: Fixture): string[] {
	return [...rendered(f).matchAll(/class="(action-feedback[^"]*)"/g)].map(([, name]) => name);
}

/** Whether the first box's feedback says `text`. */
function says(f: Fixture, text: string): boolean {
	return rendered(f).includes(renderToStaticMarkup(h(Fragment, null, text)));
}

const both = ["action-feedback", "action-feedback returned-notice"];

Deno.test("a send refused before it goes out says so once while its words and files wait in the box", async () => {
	const f = fixture();
	const file = new File(["kept attachment"], "kept.txt", { type: "text/plain" });
	try {
		takesFiles(f);
		store.addDraftFiles(f.page.projection, [file]);
		f.actions.setDraft("kept draft");
		await refused(f);
		const draft = store.activeDraft(f.page.projection);
		assertEquals([draft.text, draft.files], ["kept draft", [file]], "the box holds them again");
		assertEquals(feedback(f), ["action-feedback"], "the refusal is the one notice");
		assert(f.notice().length !== 0, "the words stay marked as given back");
	} finally {
		f.close();
	}
});

Deno.test("words a refused send gave back go again exactly as they went", async () => {
	const f = fixture();
	try {
		// Typed `//later` is read as words, not a command, and goes as the
		// session prepared it. A resend reads the words given back as they went.
		f.actions.setDraft("//later");
		await refused(f, true);
		const [[verb, args]] = f.commands;
		assertEquals([verb, store.activeDraft(f.page.projection).text], ["say", args[1]], "the box holds what went");
		assertEquals(feedback(f), ["action-feedback"], "the refusal is the one notice");
		await new Promise((resolve) => setTimeout(resolve, 5));
		f.executing((_id, prepare, complete) => prepare().then((operation) => complete(operation, f.after)));
		f.actions.send();
		for (let i = 0; i < 3; i++) await tick();
		assertEquals(f.commands.map(([verb, sent]) => [verb, sent[1]]), [["say", args[1]], ["say", args[1]]]);
	} finally {
		f.close();
	}
});

Deno.test("a refusal whose timer ran out still speaks for the words it gave back", async () => {
	const f = fixture();
	try {
		f.actions.setDraft("kept draft");
		await refused(f);
		const refusal = () =>
			activeRefusal(f.page.projection.get().actionRefusals, `send:${store.draftKey(f.first.key)}`);
		assert(refusal()?.until != null, "the refusal is timed");
		await new Promise((resolve) => setTimeout(resolve, 5));
		assertEquals(remaining(refusal()), 0, "its timer ran out");
		assertEquals(feedback(f), ["action-feedback"], "the refusal is still the one notice");
	} finally {
		f.close();
	}
});

Deno.test("words another change gives back after a refusal are said after the refused message", async () => {
	const f = fixture();
	try {
		f.actions.setDraft("kept draft");
		await refused(f);
		givenBack(f, "", "other words", "another change");
		assertEquals(store.activeDraft(f.page.projection).text, "kept draft\n\nother words");
		assertEquals(feedback(f), both);
		const other = composerWordsPlaced([{ kind: "unsent", words: true, files: false, lost: 0 }], true);
		assert(says(f, other), rendered(f));
	} finally {
		f.close();
	}
});

Deno.test("an edit started after a refusal says where the refused words went", async () => {
	const f = fixture();
	try {
		const projection = f.page.projection;
		f.actions.setDraft("kept draft");
		await refused(f);
		const original = store.chatItem(projection, "ada", "caption", true);
		store.deliver(projection, f.first.key, { ...original, lineId: 7, held: true });
		store.startChange(projection, original.id, "new caption");
		assertEquals(feedback(f), both);
		assert(says(f, composerWordsAside), rendered(f));
	} finally {
		f.close();
	}
});

Deno.test("after a reload the words a refused send gave back say so in the box", async () => {
	const { storage } = memoryStorage();
	const before = fixture({}, undefined, new RestoreMarks(WORKSPACE, storage, noOtherTab));
	try {
		before.actions.setDraft("kept draft");
		await refused(before);
		assertEquals(feedback(before), ["action-feedback"]);
	} finally {
		before.close();
	}
	const after = fixture({}, undefined, new RestoreMarks(WORKSPACE, storage, noOtherTab));
	try {
		after.actions.setDraft("kept draft");
		assertEquals(feedback(after), ["action-feedback returned-notice"]);
	} finally {
		after.close();
	}
});
