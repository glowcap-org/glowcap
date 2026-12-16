// A part of the page that is its own chunk: a settle from an attempt that is no
// longer the latest leaves the state alone, a failure is the part's own refusal
// with the cause attached, only an open part holds one, and a held failure
// draws its words with the way to ask again. The unfinished-changes card shows
// the page's loading sheen on its own surface while its chunk is on its way,
// and a failed load offers to try again there.
import "./support/match_media.ts";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "./assert.ts";
import {
	chunkAttempts,
	chunkFailed,
	type ChunkLoad,
	ChunkPending,
	chunkStep,
	type PendingChunk,
	settleChunk,
} from "../web/ui/chunk_load.tsx";
import { RecoveryPending } from "../web/ui/panes/SessionEffectNotice.tsx";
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

/** The unfinished-changes card's attempts at `fetch` while it is open, with
 * the load they leave. */
function attempts(fetch: () => Promise<{ default: string }>) {
	const held: { load: ChunkLoad<string>; again: () => Promise<void> } = {
		load: unfetched,
		again: () => Promise.resolve(),
	};
	held.again = chunkAttempts(fetch, "unfinished-changes-unavailable", () => true, (update) => {
		held.load = update(held.load);
	});
	return held;
}

/** The unfinished-changes card's own surface over `load`. */
function pendingCard(load: PendingChunk): string {
	const card = createElement(RecoveryPending, {
		load,
		again: () => undefined,
		open: true,
		onClose: () => {},
		count: 2,
	});
	return renderToStaticMarkup(createElement(ModalProvider, null, card));
}

Deno.test("a slow card load shows the page's loading sheen on the card's own surface", async () => {
	const { promise: arrived, resolve } = Promise.withResolvers<{ default: string }>();
	const held = attempts(() => arrived);
	const attempt = held.again();
	const load = held.load;
	if (load.state !== "loading") throw new Error(`expected the load on its way, not ${load.state}`);
	const shown = pendingCard(load);
	assert(shown.includes("session-recovery-modal"), "the sheen stands on the card's surface");
	assert(shown.includes("ops-loading"), "the page's loading sheen");
	assert(shown.includes(loadingWhat(unfinishedChanges)), shown);
	assert(!shown.includes(partTryAgain), "a load on its way offers nothing to retry");
	resolve({ default: "the card" });
	await attempt;
	assertEquals(held.load, { state: "ready", Part: "the card" });
});

Deno.test("a failed card load offers to try again on the card, and trying again loads it", async () => {
	let fails = true;
	const held = attempts(() =>
		fails ? Promise.reject(new Error("the chunk did not arrive")) : Promise.resolve({ default: "the card" })
	);
	await held.again();
	const load = held.load;
	if (load.state !== "failed") throw new Error(`expected a failed load, not ${load.state}`);
	assert(LocalRefusal.is(load.cause, "unfinished-changes-unavailable"), "the card's own refusal");
	const shown = pendingCard(load);
	assert(shown.includes("session-recovery-modal"), "the failure stands on the card's surface");
	assert(shown.includes(said("unfinished-changes-unavailable")), shown);
	assert(shown.includes(`>${partTryAgain}<`), shown);
	fails = false;
	await held.again();
	assertEquals(held.load, { state: "ready", Part: "the card" });
});
