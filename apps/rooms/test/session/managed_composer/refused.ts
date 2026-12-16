// A send the room's rate refuses before it goes out says so once, beside the
// box that holds its words and files again. The refusal speaks for them, so
// the line about words given back stays quiet, and the same words go again
// exactly as they went.
import "../../support/match_media.ts";
import { createElement as h } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { RoomsError } from "../../../lib/error_codes.ts";
import { RoomsProjectionProvider } from "../../../web/ui/hooks.ts";
import { ManagedSessionProvider } from "../../../web/ui/session/managed/context.tsx";
import { SendFeedback } from "../../../web/ui/composer/SendFeedback.tsx";
import { assert, assertEquals } from "../../assert.ts";
import { fixture, store, tick } from "./fixture.ts";
import { takesFiles } from "./give_back.ts";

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

/** Each feedback line the first box shows, as the composer renders them. */
function feedback(f: Fixture): string[] {
	// A static render reads the store's first state unless told otherwise.
	f.page.projection.api.getInitialState = f.page.projection.api.getState;
	const markup = renderToStaticMarkup(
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
	return [...markup.matchAll(/class="(action-feedback[^"]*)"/g)].map(([, name]) => name);
}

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
