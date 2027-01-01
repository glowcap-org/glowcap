// Leaving a form while its save is in flight waits for that save, and a second
// request made meanwhile is the one that runs. An act the reader confirmed
// keeps its place, and only the reader takes it back.
/// <reference lib="dom" />
import "../../support/match_media.ts";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "../../support/assert.ts";
import { fakeHandle } from "../../support/attached_link.ts";
const { askBeforeLeaving, CommitmentProvider, useChangeGroup, useCommitments } = await import(
	"../../../web/ui/behavior/commitment.tsx"
);
const { UnsavedForms } = await import("../../../web/ui/state/view/unsaved_forms.ts");

/** The boundary a page's provider gives the forms under it. */
function boundary(unsavedForms = new UnsavedForms()): ReturnType<typeof useCommitments> {
	let held: ReturnType<typeof useCommitments> | undefined;
	const Grab = () => {
		held = useCommitments();
		return null;
	};
	renderToStaticMarkup(createElement(CommitmentProvider, { unsavedForms }, createElement(Grab)));
	assert(held != null, "the provider gave no boundary");
	return held;
}

Deno.test("the last request made while a save is in flight is the one that runs", async () => {
	const held = boundary();
	const save = Promise.withResolvers<void>();
	let saving: Promise<void> | null = save.promise;
	held.register(Symbol("form"), {
		name: "form",
		onPage: false,
		dirty: () => false,
		discard: () => {},
		settling: () => saving,
	});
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
		const held = boundary();
		const save = Promise.withResolvers<void>();
		let saving: Promise<void> | null = save.promise;
		held.register(Symbol("form"), {
			name: "form",
			onPage: false,
			dirty: () => false,
			discard: () => {},
			settling: () => saving,
		});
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

Deno.test("a long save puts the question by itself, and the reader can leave without it", async () => {
	await Promise.all(
		(["left", "kept", "refused", "taken"] as const).map(async (ending) => {
			const held = boundary();
			const save = Promise.withResolvers<boolean>();
			const discarded = Promise.withResolvers<void>();
			let saving: Promise<boolean> | null = save.promise;
			let dirty = true;
			held.register(Symbol("form"), {
				name: "form",
				onPage: false,
				dirty: () => dirty,
				discard: () => {
					dirty = false;
					return discarded.promise;
				},
				settling: () => saving,
			});
			const left: string[] = [];
			held.request(() => void left.push("first"));
			await new Promise((resolve) => setTimeout(resolve, 600));
			// The wait is counted from the first request, and the last one runs.
			held.request(() => void left.push("second"));
			await new Promise((resolve) => setTimeout(resolve, 600));
			// The question is up, so nothing takes its place.
			held.request(() => void left.push("third"));
			const answered = ending === "left" ? held.discard() : null;
			if (ending === "kept") held.keep();
			saving = null;
			if (ending === "taken") dirty = false;
			save.resolve(ending === "refused");
			await new Promise((resolve) => setTimeout(resolve, 0));
			discarded.resolve();
			await answered;
			assertEquals(left, ending === "left" || ending === "taken" ? ["second"] : [], ending);
		}),
	);
});

Deno.test("a save that is refused drops the request to leave, so the form stays to say why", async () => {
	const held = boundary();
	let saving: PromiseWithResolvers<boolean> | null = null;
	held.register(Symbol("form"), {
		name: "form",
		onPage: false,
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
	const unsavedForms = new UnsavedForms();
	const held = boundary(unsavedForms);
	unsavedForms.mark(Symbol("join"), true, "join-card");
	const ran: string[] = [];
	const losesOnReload = () => false;
	held.request(() => void ran.push("close"));
	held.request(() => void ran.push("carried"), { losesOnReload, except: ["join-card"] });
	held.request(() => void ran.push("reload"), { losesOnReload });
	assertEquals(ran, ["close", "carried"], "the reload waits for the answer");
});

Deno.test("closing a card and moving the page each ask about the forms they drop", () => {
	const held = boundary();
	const typed = new Set<string>();
	for (
		const [form, name, onPage] of [
			["settings", "settings", false],
			["card", "card", true],
			["pane", null, true],
			["sidebar", null, false],
		] as const
	) {
		held.register(Symbol(form), {
			name,
			onPage,
			dirty: () => typed.has(form),
			discard: () => void typed.delete(form),
		});
	}
	const holding = (form: string) => {
		typed.clear();
		typed.add(form);
		return [undefined, "page", "everything"].map((leaving) => held.holds({ leaving } as { leaving?: "page" }));
	};
	assertEquals(holding("settings"), [true, false, true], "Settings stays open over a move");
	assertEquals(holding("card"), [true, true, true], "a room's card goes either way");
	assertEquals(holding("pane"), [false, true, true], "closing Settings leaves the page under it");
	assertEquals(holding("sidebar"), [false, false, false], "the sidebar stays through every move");
});

Deno.test("a move of the page waits for the save of a form it drops", async () => {
	const held = boundary();
	let typed = true;
	let saving: PromiseWithResolvers<boolean> | null = null;
	const selection = { leaving: "page" } as const;
	held.register(Symbol("listener"), {
		name: null,
		onPage: true,
		dirty: () => typed,
		discard: () => void (typed = false),
		settling: () => saving?.promise ?? null,
	});
	assertEquals(held.holds(selection), true, "its words would go");
	typed = false;
	assertEquals(held.holds(selection), false, "an untouched form holds nothing");
	const save = saving = Promise.withResolvers<boolean>();
	assertEquals(held.holds(selection), true, "its save is not answered");
	const moved: string[] = [];
	held.request(() => void moved.push("back"), selection);
	assertEquals(moved, []);
	saving = null;
	save.resolve(false);
	await new Promise((resolve) => setTimeout(resolve, 0));
	assertEquals(moved, ["back"], "the move follows the save");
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
		const held = boundary();
		const done = Promise.withResolvers<void>();
		held.request(() => done.promise, reloads ? { losesOnReload: () => false } : {});
		assertEquals(held.unloading(), reloads);
		done.resolve();
		await done.promise;
	}
});

Deno.test("a move the page no longer has to make takes its question with it", async () => {
	const held = boundary();
	let saving: Promise<void> | null = null;
	const save = Promise.withResolvers<void>();
	held.register(Symbol("listener"), {
		name: null,
		onPage: true,
		dirty: () => true,
		discard: () => {},
		settling: () => saving,
	});
	const ran: string[] = [];
	const step = () => void ran.push("step");
	const other = () => void ran.push("other");
	held.request(step, { leaving: "page" });
	held.recall(other);
	held.request(other, { leaving: "page" });
	await held.discard();
	assertEquals(ran, ["step"], "another request does not take the question down, or replace it");
	held.request(step, { leaving: "page" });
	held.recall(step);
	await held.discard();
	assertEquals(ran, ["step"], "nothing is left to answer");
	saving = save.promise;
	held.request(step, { leaving: "page" });
	held.recall(step);
	saving = null;
	save.resolve();
	await new Promise((resolve) => setTimeout(resolve, 0));
	assertEquals(ran, ["step"], "nor to run once a save lands");
});

Deno.test("only a form of the page, started after a press, is newer than it", () => {
	const forms = new UnsavedForms();
	const [first, card, later] = [Symbol("first"), Symbol("card"), Symbol("later")];
	forms.mark(first, true, "why", true);
	const newer = forms.since();
	forms.mark(card, true, "card");
	assertEquals(newer(), false, "typed before the press, or on a card that stays");
	forms.mark(later, true, null, true);
	assertEquals([newer(), forms.since()()], [true, false]);
	forms.mark(later, false);
	assertEquals(newer(), false, "emptied again");
	forms.mark(first, false);
	forms.mark(first, true, "why", true);
	assertEquals(newer(), true, "started over");
});
