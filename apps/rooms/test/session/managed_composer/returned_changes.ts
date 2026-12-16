// Each change that gives words back into a box keeps its own mark, so the room's
// copy of one takes out only its words and files, and each says its own notice.
// A send's files stay with its change in this tab until it ends, whatever the
// box holds meanwhile, and a send refused before it went out follows what the
// box holds now.
import "../../support/match_media.ts";
import { createElement as h } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "../../assert.ts";
import { LocalRefusal } from "../../../lib/text/failure.ts";
import { composerWordsPlaced, type PlacedChange } from "../../../lib/text/controls.ts";
import { ReturnedNotice } from "../../../web/ui/composer/ReturnedNotice.tsx";
import { ManagedSessionProvider } from "../../../web/ui/session/managed/context.tsx";
import type { ManagedRoomsSession } from "../../../web/ui/session/managed/session.ts";
import { fakeHandle } from "../../support/managed_link.ts";
import { given, memoryMarks } from "../../support/restore_marks.ts";
import { fixture, store, tick } from "./fixture.ts";
import { copyArrives, givenBack, takesFiles } from "./give_back.ts";

const typed = "already typed";
/** The one notice line over the never-sent words of `count` changes. */
const back = (followed: boolean, count = 1) =>
	composerWordsPlaced(
		Array.from({ length: count }, (): PlacedChange => ({ kind: "unsent", words: true, files: false, lost: 0 })),
		followed,
	);

for (const order of [["one", "two"], ["two", "one"]]) {
	Deno.test(`words two sends gave back into one box leave with their own copies, ${order.join(" then ")}`, () => {
		const f = fixture();
		try {
			givenBack(f, typed, "one", "one");
			givenBack(f, "", "two", "two");
			const box = () => store.activeDraft(f.page.projection).text;
			assertEquals([box(), f.notice()], [`${typed}\n\none\n\ntwo`, [back(true, 2)]], "one line names both");
			copyArrives(f, order[0]);
			assertEquals([box(), f.notice()], [`${typed}\n\n${order[1]}`, [back(true)]]);
			copyArrives(f, order[1]);
			assertEquals([box(), f.notice()], [typed, []]);
		} finally {
			f.close();
		}
	});
}

for (const changed of ["one", "two"]) {
	Deno.test(`of two sends' words given back, the ${changed} changed since stays when copies arrive`, () => {
		const f = fixture();
		try {
			givenBack(f, typed, "one", "one");
			givenBack(f, "", "two", "two");
			const edited = changed === "one" ? `${typed}\n\none, changed\n\ntwo` : `${typed}\n\none\n\ntwo, changed`;
			f.actions.setDraft(edited);
			copyArrives(f, "one");
			copyArrives(f, "two");
			assertEquals(
				[store.activeDraft(f.page.projection).text, f.notice()],
				[changed === "one" ? `${typed}\n\none, changed` : `${typed}\n\ntwo, changed`, []],
			);
		} finally {
			f.close();
		}
	});
}

Deno.test("the notice of words two sends gave back into an empty box says they came back, never that they follow a message", () => {
	const f = fixture();
	try {
		givenBack(f, "", "one", "one");
		givenBack(f, "", "two", "two");
		assertEquals([store.activeDraft(f.page.projection).text, f.notice()], ["one\n\ntwo", [back(false, 2)]]);
	} finally {
		f.close();
	}
});

for (const caption of ["a caption", ""]) {
	Deno.test(`a held upload ${caption === "" ? "with no caption" : "with a caption"} let go after typing brings its files`, async () => {
		const f = fixture();
		const file = new File(["bytes"], "held.txt", { type: "text/plain" });
		try {
			takesFiles(f);
			if (caption !== "") f.actions.setDraft(caption);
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
			f.changed();
			await tick();
			Object.defineProperty(f.session, "pending", { configurable: true, value: [] });
			f.session.effects.end(sent, {
				verdict: "receipt-lost",
				words: { conversation: f.first.persistId, text: caption, files: 1 },
			});
			const draft = store.activeDraft(f.page.projection);
			assertEquals(
				[draft.text, draft.files, f.notice()],
				[
					caption === "" ? "later typing" : `later typing\n\n${caption}`,
					[file],
					[composerWordsPlaced([{ kind: "uncertain", words: caption !== "", files: true, lost: 0 }], true)],
				],
			);
		} finally {
			f.close();
		}
	});
}

for (const caption of ["a caption", ""]) {
	Deno.test(`an upload ${caption === "" ? "with no caption" : "with a caption"} given back where its files are not held says so`, () => {
		const f = fixture();
		try {
			f.session.effects.end("sent elsewhere", {
				verdict: "not-sent",
				words: { conversation: f.first.persistId, text: caption, files: 2 },
			});
			assertEquals(
				[store.activeDraft(f.page.projection).text, f.notice()],
				[caption, [
					composerWordsPlaced([{ kind: "unsent", words: caption !== "", files: false, lost: 2 }], false),
				]],
			);
		} finally {
			f.close();
		}
	});
}

Deno.test("a send refused before it went out follows the words typed meanwhile", async () => {
	const f = fixture();
	try {
		const flushed = Promise.withResolvers<void>();
		f.session.drafts.flush = () => flushed.promise;
		f.actions.setDraft("/shrug first words");
		f.actions.send();
		await tick();
		f.actions.setDraft("typed meanwhile");
		flushed.reject(new LocalRefusal("session-closed"));
		for (let i = 0; i < 3; i++) await tick();
		assertEquals(
			[store.activeDraft(f.page.projection).text, f.notice()],
			["typed meanwhile\n\n/shrug first words", [
				composerWordsPlaced([{ kind: "typed", words: true, files: false, lost: 0 }], true),
			]],
		);
	} finally {
		f.close();
	}
});

Deno.test("the notice of words given back warns, and never reads as a success", () => {
	const marks = memoryMarks();
	marks.add("first", given("one", "words kept"));
	const session = fakeHandle<ManagedRoomsSession>({ drafts: fakeHandle<ManagedRoomsSession["drafts"]>({ marks }) });
	const markup = renderToStaticMarkup(
		h(
			ManagedSessionProvider,
			{ value: session },
			h(ReturnedNotice, { id: "first", draft: { text: "words kept" } }),
		),
	);
	assert(markup.includes('data-kind="warning"'), markup);
	assert(!markup.includes("success"), markup);
});
