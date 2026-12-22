// Leaving a form while its save is in flight waits for that save, and a second
// request made meanwhile is the one that runs. An act the reader confirmed
// keeps its place, and only the reader takes it back.
/// <reference lib="dom" />
import "./support/match_media.ts";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "./assert.ts";
import { fakeHandle } from "./support/managed_link.ts";
const { askBeforeLeaving, CommitmentProvider, useChangeGroup, useCommitments } = await import(
	"../web/ui/commitment.tsx"
);
const { UnsavedForms } = await import("../web/ui/unsaved_forms.ts");

Deno.test("the last request made while a save is in flight is the one that runs", async () => {
	let held: ReturnType<typeof useCommitments> | undefined;
	const Grab = () => {
		held = useCommitments();
		return null;
	};
	renderToStaticMarkup(
		createElement(CommitmentProvider, { unsavedForms: new UnsavedForms() }, createElement(Grab)),
	);
	assert(held != null, "the provider gave no boundary");
	const save = Promise.withResolvers<void>();
	let saving: Promise<void> | null = save.promise;
	held.register("form", Symbol("form"), { dirty: () => false, discard: () => {}, settling: () => saving });
	const ran: string[] = [];
	held.request(() => void ran.push("tab"));
	held.request(() => void ran.push("close"));
	assertEquals(ran, [], "neither runs over the save");
	saving = null;
	save.resolve();
	await new Promise((resolve) => setTimeout(resolve, 0));
	assertEquals(ran, ["close"]);
});

Deno.test("a confirmed act waiting on a save outlasts a close, and does not run once taken back", async () => {
	for (const withdrawn of [false, true]) {
		let held: ReturnType<typeof useCommitments> | undefined;
		const Grab = () => {
			held = useCommitments();
			return null;
		};
		renderToStaticMarkup(
			createElement(CommitmentProvider, { unsavedForms: new UnsavedForms() }, createElement(Grab)),
		);
		assert(held != null, "the provider gave no boundary");
		const save = Promise.withResolvers<void>();
		let saving: Promise<void> | null = save.promise;
		held.register("form", Symbol("form"), { dirty: () => false, discard: () => {}, settling: () => saving });
		const ran: string[] = [];
		const act = Symbol("leave");
		held.request(() => void ran.push("tab"));
		held.request(() => void ran.push("leave"), { act });
		held.request(() => void ran.push("close"));
		held.withdraw(Symbol("another"));
		if (withdrawn) held.withdraw(act);
		saving = null;
		save.resolve();
		await new Promise((resolve) => setTimeout(resolve, 0));
		assertEquals(ran, withdrawn ? [] : ["leave"]);
		held.request(() => void ran.push("next"));
		assertEquals(ran.at(-1), "next", "nothing is left waiting");
	}
});

Deno.test("a save that is refused drops the request to leave, so the form stays to say why", async () => {
	let held: ReturnType<typeof useCommitments> | undefined;
	const Grab = () => {
		held = useCommitments();
		return null;
	};
	renderToStaticMarkup(
		createElement(CommitmentProvider, { unsavedForms: new UnsavedForms() }, createElement(Grab)),
	);
	assert(held != null, "the provider gave no boundary");
	let saving: PromiseWithResolvers<boolean> | null = null;
	held.register("form", Symbol("form"), {
		dirty: () => false,
		discard: () => {},
		settling: () => saving?.promise ?? null,
	});
	const left: boolean[] = [];
	for (const refused of [true, false]) {
		const save = saving = Promise.withResolvers<boolean>();
		held.request(() => void left.push(refused));
		saving = null;
		save.resolve(refused);
		await new Promise((resolve) => setTimeout(resolve, 0));
	}
	assertEquals(left, [false], "only the save that landed lets the form go");
});

Deno.test("a reload the reader asks for asks about a form that is otherwise left freely", () => {
	let held: ReturnType<typeof useCommitments> | undefined;
	const Grab = () => {
		held = useCommitments();
		return null;
	};
	const unsavedForms = new UnsavedForms();
	renderToStaticMarkup(createElement(CommitmentProvider, { unsavedForms }, createElement(Grab)));
	assert(held != null, "the provider gave no boundary");
	unsavedForms.mark(Symbol("join"), true, "join-card");
	const ran: string[] = [];
	const losesOnReload = () => false;
	held.request(() => void ran.push("close"));
	held.request(() => void ran.push("carried"), { losesOnReload, except: ["join-card"] });
	held.request(() => void ran.push("reload"), { losesOnReload });
	assertEquals(ran, ["close", "carried"], "the reload waits for the answer");
});

Deno.test("a form drawn with no provider has nobody to register with", () => {
	const Form = () => {
		useChangeGroup("form", { dirty: true, discard: () => {} });
		return "drawn";
	};
	assertEquals(renderToStaticMarkup(createElement(Form)), "drawn");
});

Deno.test("the page asks before it unloads over work, and not once the reader has answered", () => {
	const asked = (unsaved: boolean, loses: boolean, unloading: boolean) => {
		let held = false;
		askBeforeLeaving({ unsaved: () => unsaved, unloading: () => unloading }, () => loses)(
			fakeHandle<BeforeUnloadEvent>({ preventDefault: () => void (held = true), returnValue: "" }),
		);
		return held;
	};
	assertEquals([asked(false, false, false), asked(true, false, false), asked(false, true, false)], [
		false,
		true,
		true,
	]);
	assertEquals(asked(true, true, true), false);
});

Deno.test("only an act that reloads the page turns off the browser's own question", async () => {
	for (const reloads of [false, true]) {
		let held: ReturnType<typeof useCommitments> | undefined;
		const Grab = () => {
			held = useCommitments();
			return null;
		};
		renderToStaticMarkup(
			createElement(CommitmentProvider, { unsavedForms: new UnsavedForms() }, createElement(Grab)),
		);
		assert(held != null, "the provider gave no boundary");
		const done = Promise.withResolvers<void>();
		held.request(() => done.promise, reloads ? { losesOnReload: () => false } : {});
		assertEquals(held.unloading(), reloads);
		done.resolve();
		await done.promise;
	}
});
