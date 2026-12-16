// A part of the page that is its own chunk: a settle from an attempt that is no
// longer the latest leaves the state alone, a failure is the part's own refusal
// with the cause attached, only an open part holds one, and a held failure
// draws its words with the way to ask again. The unfinished-changes card shows
// the page's loading sheen in its dialog while its list is on its way, and the
// list arrives in that dialog. A failed load offers to try again there, and a
// card closed on a failure fetches afresh when it opens again.
import "./support/match_media.ts";
import { type ComponentType, createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "./assert.ts";
import {
	chunkFailed,
	ChunkHold,
	type ChunkLoad,
	ChunkPending,
	chunkStep,
	type PendingChunk,
	settleChunk,
} from "../web/ui/chunk_load.tsx";
import { RecoveryCardBody } from "../web/ui/panes/SessionEffectNotice.tsx";
import { RecoveryDialog } from "../web/ui/panes/RecoveryDialog.tsx";
import { ModalProvider } from "../web/ui/modal.ts";
import { LOCAL_REFUSALS } from "../lib/text/local_refusals.ts";
import { LocalRefusal } from "../lib/text/failure.ts";
import { loadingWhat, partTryAgain, unfinishedChanges } from "../lib/text/page.ts";
import { convBodyPart } from "../lib/text/conversation.ts";

const unfetched: PendingChunk = { state: "unfetched" };
const loading: PendingChunk = { state: "loading" };
/** The words a refusal says on the page, as the markup escapes them. */
const said = (key: keyof typeof LOCAL_REFUSALS) => LOCAL_REFUSALS[key].summary.replaceAll("'", "&#x27;");

Deno.test("a settle from a superseded attempt does not replace the latest state", () => {
	const late = chunkFailed(new Error("the first attempt failed"), true, "conversation-details-unavailable");
	assertEquals(settleChunk(loading, 1, 2, late).state, "loading");
	assertEquals(settleChunk(loading, 2, 2, late).state, "failed");
});

Deno.test("a failure under an open part is the part's refusal with the cause", () => {
	const cause = new Error("the chunk did not arrive");
	const failed = chunkFailed(cause, true, "conversation-details-unavailable");
	if (failed.state !== "failed") throw new Error("expected a failed load");
	assertEquals(LocalRefusal.is(failed.cause, "conversation-details-unavailable"), true);
	assertEquals(failed.cause.cause, cause);
});

Deno.test("a failure while the part is closed leaves nothing fetched, and an unfetched load asks to fetch", () => {
	const ahead = chunkFailed(new Error("the fetch ahead failed"), false, "conversation-details-unavailable");
	assertEquals(ahead, unfetched);
	assertEquals(chunkStep(ahead, true), "fetch");
	// A failure the reader saw is forgotten as the part closes, so the next open fetches.
	const seen = chunkFailed(new Error("the open's own fetch failed"), true, "conversation-details-unavailable");
	assertEquals(chunkStep(seen, true), null);
	assertEquals(chunkStep(seen, false), "forget");
	assertEquals(chunkStep(loading, true), null);
	assertEquals(chunkStep(loading, false), null);
});

Deno.test("a failed load draws the refusal's words and a way to ask again, and a load on its way draws neither", () => {
	const draw = (load: PendingChunk) =>
		renderToStaticMarkup(createElement(ChunkPending, { load, again: () => undefined, part: convBodyPart }));
	const failed = draw(chunkFailed(new Error("the chunk did not arrive"), true, "conversation-details-unavailable"));
	assert(failed.includes(said("conversation-details-unavailable")), failed);
	assert(failed.includes(`>${partTryAgain}<`), failed);
	for (const load of [unfetched, loading]) {
		assert(!draw(load).includes(partTryAgain), "a load on its way offers nothing to retry");
	}
});

/** The unfinished-changes card's list as `fetch` loads it, with the card open. */
async function attempts(fetch: () => Promise<{ default: Listed }>) {
	const hold = new ChunkHold(fetch, "unfinished-changes-unavailable", () => {});
	await hold.opened(true);
	return hold;
}

type Listed = ComponentType<{ open: boolean; onClose(): void }>;
const List: Listed = () => createElement("p", null, "the list");

/** The unfinished-changes card's dialog over `load`. */
function card(load: ChunkLoad<Listed>): string {
	const body = createElement(RecoveryCardBody, { load, again: () => undefined, open: true, onClose: () => {} });
	const dialog = createElement(RecoveryDialog, { open: true, onClose: () => {}, count: 2, children: body });
	return renderToStaticMarkup(createElement(ModalProvider, null, dialog));
}

Deno.test("a slow card load shows the page's loading sheen on the card's own surface", async () => {
	const { promise: arrived, resolve } = Promise.withResolvers<{ default: Listed }>();
	const hold = new ChunkHold(() => arrived, "unfinished-changes-unavailable", () => {});
	const attempt = hold.opened(true);
	const load = hold.load;
	if (load.state !== "loading") throw new Error(`expected the load on its way, not ${load.state}`);
	const shown = card(load);
	assert(shown.includes("session-recovery-modal"), "the sheen stands on the card's surface");
	assert(shown.includes("ops-loading"), "the page's loading sheen");
	assert(shown.includes(loadingWhat(unfinishedChanges)), shown);
	assert(!shown.includes(partTryAgain), "a load on its way offers nothing to retry");
	resolve({ default: List });
	await attempt;
	const ready = card(hold.load);
	assert(ready.includes("the list") && !ready.includes("ops-loading"), ready);
	const head = (markup: string) => markup.slice(0, markup.indexOf("</h2>"));
	assertEquals(head(ready), head(shown), "the list arrives in the dialog that showed the sheen");
});

Deno.test("a failed card load offers to try again on the card, and trying again loads it", async () => {
	let fails = true;
	const hold = await attempts(() =>
		fails ? Promise.reject(new Error("the chunk did not arrive")) : Promise.resolve({ default: List })
	);
	const load = hold.load;
	if (load.state !== "failed") throw new Error(`expected a failed load, not ${load.state}`);
	assert(LocalRefusal.is(load.cause, "unfinished-changes-unavailable"), "the card's own refusal");
	const shown = card(load);
	assert(shown.includes("session-recovery-modal"), "the failure stands on the card's surface");
	assert(shown.includes(said("unfinished-changes-unavailable")), shown);
	assert(shown.includes(`>${partTryAgain}<`), shown);
	fails = false;
	await hold.again();
	assertEquals(hold.load, { state: "ready", Part: List });
});

Deno.test("a card closed on a failed load fetches afresh when it opens again, and trying again loads it", async () => {
	let fetches = 0;
	let fails = true;
	let heard = 0;
	const hold = new ChunkHold(
		() => {
			fetches++;
			return fails ? Promise.reject(new Error("the chunk did not arrive")) : Promise.resolve({ default: List });
		},
		"unfinished-changes-unavailable",
		() => heard++,
	);
	await hold.opened(false);
	assertEquals([fetches, hold.load.state], [1, "unfetched"], "a closed card keeps no failure");
	await hold.opened(true);
	assertEquals([fetches, hold.load.state], [2, "failed"], "opening fetches afresh");
	await hold.opened(false);
	assertEquals([fetches, hold.load.state], [2, "unfetched"], "closing forgets the failure");
	await hold.opened(true);
	assertEquals([fetches, hold.load.state], [3, "failed"], "reopening fetches again");
	fails = false;
	await hold.again();
	await hold.opened(true);
	assertEquals([fetches, hold.load], [4, { state: "ready", Part: List }], "trying again loads it, once");
	assert(heard > 0, "the hook hears each change");
});
