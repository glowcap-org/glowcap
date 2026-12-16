// What a composer test does to give words back into the first conversation's
// box, and to bring the room's copy of the change that gave them back.
import { takeBackCopied } from "../../../web/ui/session/managed/draft_projection.ts";
import { type fixture, store } from "./fixture.ts";

type Fixture = ReturnType<typeof fixture>;

/** The room's copy of the change `operation` reaches the page. */
export function copyArrives(f: Fixture, operation: string): void {
	store.withCopy(f.page.projection, f.first.key, undefined, operation);
	const row = store.getConv(f.page.projection, f.first.key);
	if (row?.type !== "room") throw new Error("the room is open");
	takeBackCopied(f.page.projection, f.session, row, undefined, operation);
}

/** Give `text` back as never sent by the change `operation`, after the
 * reload, into a box holding `typed`. */
export function givenBack(f: Fixture, typed: string, text = "words kept", operation = "before the reload"): void {
	if (typed !== "") f.actions.setDraft(typed);
	f.session.effects.end(operation, {
		verdict: "not-sent",
		words: { conversation: f.first.persistId, text },
	});
}

/** Let the first conversation's room take files. */
export function takesFiles(f: Fixture): void {
	const room = store.getConv(f.page.projection, f.first.key);
	if (room?.type !== "room") throw new Error("the room is open");
	store.put(f.page.projection, { ...room, grants: new Set(["files"]) });
}
