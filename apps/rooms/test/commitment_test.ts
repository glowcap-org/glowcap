// Leaving a form while its save is in flight waits for that save, and a second
// request made meanwhile is the one that runs.
/// <reference lib="dom" />
import "./support/match_media.ts";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "./assert.ts";
const { CommitmentProvider, useChangeGroup, useCommitments } = await import("../web/ui/commitment.tsx");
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

Deno.test("a form drawn with no provider has nobody to register with", () => {
	const Form = () => {
		useChangeGroup("form", { dirty: true, discard: () => {} });
		return "drawn";
	};
	assertEquals(renderToStaticMarkup(createElement(Form)), "drawn");
});
