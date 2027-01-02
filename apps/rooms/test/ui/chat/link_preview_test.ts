// Link preview gestures and asynchronous outcomes belong to one draft intent.
// These tests pin identity, removal, retry and stale completion independently
// from HTTP and React so a renderer cannot quietly redefine the state machine.

/// <reference lib="dom" />

import "../../support/match_media.ts";
import { assert } from "../../support/assert.ts";
import { initializeApplication } from "../../support/application.ts";

await initializeApplication();
const state = await import("../../../web/ui/state/all.ts");
const { dirId } = await import("../../../web/ui/rust/directory_id.ts");
const { previewFailure, previewSelection, previewTargets } = await import("../../../web/ui/state/chat/link_preview.ts");
const { ROOMS_FAILURES } = await import("../../../lib/generated/failure_data.ts");

function setup(name: string, service: string | null = "http://rooms.example/") {
	const store = new state.RoomsStore();
	store.set({ server: service == null ? null : { base: service, chosen: false, directory: null } });
	const room = state.ensureRoom(store, dirId(`preview-${name}`), name, { persistId: name });
	state.switchTo(store, room.key);
	return { store, room };
}

Deno.test("a page with no Rooms server offers no previews", () => {
	const { store } = setup("unserved", null);
	state.setDraft(store, "See https://example.com/a");
	assert(state.draftFor(store).previews.length === 0, "a preview was offered with nothing to fetch it");
});

Deno.test("unchanged targets preserve outcome and removal intent", () => {
	const { store, room } = setup("stable");
	state.setDraft(store, "See https://example.com/a");
	const offered = state.draftFor(store).previews[0];
	assert(offered?.state === "offered", "the Markdown link was not offered");
	const fetching = state.startDraftPreview(store, state.draftKey(room.key), offered.id);
	assert(fetching?.state === "fetching", "the offered intent did not start");
	state.settleDraftPreview(store, state.draftKey(room.key), offered.id, offered.attempt, {
		state: "ready",
		metadata: { requestedUrl: offered.url, title: "Example", images: [] },
	});
	state.setDraft(store, "Please see https://example.com/a now");
	const ready = state.draftFor(store).previews[0];
	assert(ready?.id === offered.id && ready.state === "ready", "unrelated typing replaced the completed effect");

	state.removeDraftPreview(store, state.draftKey(room.key), offered.id);
	state.setDraft(store, "Please see https://example.com/a soon");
	const removed = state.draftFor(store).previews[0];
	assert(removed?.id === offered.id && removed.state === "removed", "typing resurrected a removed preview");
});

Deno.test("removing and re-adding a target creates fresh intent", () => {
	const { store } = setup("readd");
	state.setDraft(store, "https://example.com/a");
	const first = state.draftFor(store).previews[0]!;
	state.setDraft(store, "no link");
	assert(state.draftFor(store).previews.length === 0, "a removed target stayed in the draft");
	state.setDraft(store, "https://example.com/a");
	const second = state.draftFor(store).previews[0]!;
	assert(second.id !== first.id && second.state === "offered", "re-added URL reused stale suppression or outcome");
});

Deno.test("only the current attempt can settle", () => {
	const { store, room } = setup("attempt");
	state.setDraft(store, "https://example.com/a");
	const offered = state.draftFor(store).previews[0]!;
	state.startDraftPreview(store, state.draftKey(room.key), offered.id);
	state.settleDraftPreview(store, state.draftKey(room.key), offered.id, offered.attempt, {
		state: "failed",
		failure: { code: "temporary", summary: "Temporary", retry: "soon" },
	});
	state.retryDraftPreview(store, state.draftKey(room.key), offered.id);
	const retried = state.draftFor(store).previews[0]!;
	assert(retried.state === "offered" && retried.attempt === offered.attempt + 1, "retry did not mint an attempt");
	state.startDraftPreview(store, state.draftKey(room.key), retried.id);
	state.settleDraftPreview(store, state.draftKey(room.key), retried.id, offered.attempt, {
		state: "ready",
		metadata: { requestedUrl: retried.url, title: "stale", images: [] },
	});
	assert(state.draftFor(store).previews[0]?.state === "fetching", "an old completion settled a new attempt");
});

Deno.test("an offered or fetching preview can be started, and nothing else can", () => {
	const { store, room } = setup("orphan");
	const key = state.draftKey(room.key);
	state.setDraft(store, "https://example.com/a");
	const offered = state.draftFor(store).previews[0]!;
	state.startDraftPreview(store, key, offered.id);
	const again = state.startDraftPreview(store, key, offered.id);
	assert(
		again?.state === "fetching" && again.attempt === offered.attempt,
		"a fetching preview was not started again",
	);
	state.settleDraftPreview(store, key, offered.id, offered.attempt, {
		state: "ready",
		metadata: { requestedUrl: offered.url, title: "Example", images: [] },
	});
	assert(state.draftFor(store).previews[0]?.state === "ready", "the restarted attempt did not settle");
	assert(state.startDraftPreview(store, key, offered.id) == null, "a ready preview was started");
	state.removeDraftPreview(store, key, offered.id);
	assert(state.startDraftPreview(store, key, offered.id) == null, "a removed preview was started");
	state.setDraft(store, "https://example.com/b");
	const second = state.draftFor(store).previews.find((preview) => preview.url.endsWith("/b"))!;
	state.startDraftPreview(store, key, second.id);
	state.settleDraftPreview(store, key, second.id, second.attempt, {
		state: "failed",
		failure: { code: "temporary", summary: "Temporary", retry: "soon" },
	});
	assert(state.startDraftPreview(store, key, second.id) == null, "a failed preview was started");
});

Deno.test("targets stay ordered, bounded, and individually removable", () => {
	const { store, room } = setup("many");
	state.setDraft(store, "https://a.example https://b.example https://c.example");
	const previews = state.draftFor(store).previews;
	assert(previews.length === 3, "distinct Markdown links did not remain distinct");
	state.removeDraftPreview(store, state.draftKey(room.key), previews[1].id);
	const after = state.draftFor(store).previews;
	assert(
		after[0].state === "offered" && after[1].state === "removed" && after[2].state === "offered",
		"one removal changed sibling intents",
	);
});

Deno.test("line edits do not offer preview intents their protocol cannot apply", () => {
	const { store } = setup("edit");
	state.setDraft(store, "https://draft.example");
	state.startChange(store, 7, "https://existing.example");
	assert(state.draftFor(store).previews.length === 0, "starting an edit retained an unrelated draft preview");
	state.setDraft(store, "https://new.example");
	assert(state.draftFor(store).previews.length === 0, "typing in an edit offered a preview-only effect");
	state.resumeDraft(store);
	assert(
		state.draftFor(store).previews.map((preview) => preview.url).join() === "https://draft.example/",
		"backing out of an edit did not bring back the draft's own previews alone",
	);
});

Deno.test("reader effects admit only the selected Markdown subset", () => {
	const text = "visible https://example.com/b then https://example.com/a";
	const selected = previewSelection(text, ["https://example.com/a", "https://example.com/b"]);
	assert(
		selected.join(" ") === "https://example.com/b https://example.com/a",
		"the shared selection authority did not restore authored order",
	);
	assert(
		previewSelection(text, ["https://unrelated.example"]).length === 0,
		"an archive-selected URL outside the visible Markdown could cause a fetch",
	);
	assert(
		previewSelection(text, ["https://example.com/a#fragment"]).length === 0,
		"a non-canonical selected spelling bypassed shared URL identity",
	);
});

Deno.test("malformed drafts and selections admit nothing they do not show", () => {
	assert(previewTargets("").length === 0, "an empty draft offered a preview");
	assert(
		previewTargets("no links at all, just ocapn://x and http:/broken").length === 0,
		"a non-link offered a preview",
	);
	assert(
		previewTargets("`https://example.com/code` and <https://example.com/a>").every((target) =>
			target.url !== "https://example.com/code"
		),
		"a link inside inline code offered a preview",
	);
	const text = "see https://example.com/a";
	assert(previewSelection(text, []).length === 0, "an empty selection admitted a link");
	assert(previewSelection(text, ["not a url"]).length === 0, "a non-URL selection admitted a fetch");
	assert(
		previewSelection(text, ["https://example.com/a", "https://example.com/a"]).length <= 1,
		"a repeated selection admitted the same fetch twice",
	);
});

Deno.test("a preview card names the host it opens, whatever its page says", async () => {
	const { renderToStaticMarkup } = await import("react-dom/server");
	const { createElement } = await import("react");
	const { PreviewLink } = await import("../../../web/ui/chat/LinkPreviewCards.tsx");
	const drawn = (url: string, said: { title?: string; description?: string }) =>
		renderToStaticMarkup(
			createElement(PreviewLink, {
				service: "https://rooms.example",
				url,
				metadata: { requestedUrl: url, images: [], ...said },
			}),
		);
	const card = (url: string, host: string, copy: string) =>
		`<a href="${url}" target="_blank" rel="noopener noreferrer"><span class="link-preview-copy"><small><bdi dir="ltr">${host}</bdi></small>${copy}</span></a>`;
	for (
		const [url, said, host, copy] of [
			["https://example.org/x", { title: "bank.example" }, "example.org", "<strong>bank.example</strong>"],
			["https://example.org:8443/x", { title: "Sign in" }, "example.org:8443", "<strong>Sign in</strong>"],
			["http://[::1]:8080/", { description: "Local" }, "[::1]:8080", "<span>Local</span>"],
			["https://xn--bnk-6cd.example/", { title: "Bank" }, "xn--bnk-6cd.example", "<strong>Bank</strong>"],
		] as const
	) assert(drawn(url, said) === card(url, host, copy), `${url} drew ${drawn(url, said)}`);
	const lookalike = drawn("https://b\u0430nk.example/", { title: "Bank" });
	assert(
		/<small><bdi dir="ltr">xn--[a-z0-9-]+\.example<\/bdi><\/small>/.test(lookalike),
		`a name with a look-alike letter drew ${lookalike}`,
	);
});

Deno.test("a preview failure keeps the shared retry vocabulary", () => {
	const known = previewFailure({ code: "link-preview-failed", summary: "s", retry: "whenever" });
	assert(
		known.retry === ROOMS_FAILURES["link-preview-failed"].retry,
		"an unrecognized retry on a Rooms code did not fall back to that code's definition",
	);
	const unknown = previewFailure({ code: "from-somewhere-else", summary: "s", retry: 7 });
	assert(unknown.retry === "never", "an unknown code with an unrecognized retry was offered a retry");
	const kept = previewFailure({ code: "from-somewhere-else", summary: "s", retry: "after-state-change" });
	assert(kept.retry === "after-state-change", "a valid retry was not kept");
	const shapeless = previewFailure(new Error("boom"));
	assert(shapeless.code === "link-preview-failed", "a failure with no code and summary was not the fallback");
	const array = Object.assign([], { code: "array-code", summary: "not a failure object", retry: "soon" });
	assert(previewFailure(array).code === "link-preview-failed", "an array was admitted as a failure object");
});

Deno.test("malformed preview replies give a catalog refusal without granting retry advice", async () => {
	const { fetchPreview } = await import("../../../web/ui/state/chat/link_preview.ts");
	const { failureView } = await import("../../../lib/text/failure.ts");
	const original = globalThis.fetch;
	try {
		for (const reply of [null, [], { ok: true, metadata: {} }, { ok: false }]) {
			globalThis.fetch = () => Promise.resolve(Response.json(reply));
			let failure: unknown;
			try {
				await fetchPreview("https://rooms.example/", "https://example.com/", new AbortController().signal);
			} catch (error) {
				failure = error;
			}
			assert(failureView(failure).code === "local-preview-unreadable", "malformed response escaped its catalog");
			assert(failureView(failure).retry === "never", "malformed response gained automatic retry advice");
			assert(
				previewFailure(failure).code === "local-preview-unreadable",
				"preview card lost the catalog refusal",
			);
			assert(
				previewFailure(failure).summary.includes("without a preview"),
				"preview card lost its recovery instruction",
			);
		}
	} finally {
		globalThis.fetch = original;
	}
});

Deno.test("cancelling a preview after headers aborts its pending body across Wasm", async () => {
	const { fetchPreview } = await import("../../../web/ui/state/chat/link_preview.ts");
	const saved = globalThis.fetch;
	const controller = new AbortController();
	const reading = Promise.withResolvers<void>();
	let requests = 0;
	globalThis.fetch = (_address, options) => {
		requests++;
		const signal = options?.signal;
		assert(signal != null, "the browser request lost its cancellation signal");
		return Promise.resolve(
			new Response(
				new ReadableStream<Uint8Array>({
					start(stream) {
						signal.addEventListener("abort", () => stream.error(signal.reason), { once: true });
					},
					pull() {
						reading.resolve();
					},
				}, { highWaterMark: 0 }),
			),
		);
	};
	try {
		const settled = Promise.allSettled([
			fetchPreview("https://rooms.example/", "https://example.com/", controller.signal),
		]);
		await reading.promise;
		controller.abort();
		const [result] = await settled;
		assert(result.status === "rejected" && result.reason === controller.signal.reason, "cancellation was replaced");
		assert(requests === 1, "cancellation started another request");
	} finally {
		controller.abort();
		globalThis.fetch = saved;
	}
});

Deno.test("a proxy HTTP failure keeps preview retry even when its body is HTML", async () => {
	const { fetchPreview } = await import("../../../web/ui/state/chat/link_preview.ts");
	const saved = globalThis.fetch;
	globalThis.fetch = () => Promise.resolve(new Response("<html>Bad gateway</html>", { status: 502 }));
	try {
		const [result] = await Promise.allSettled([
			fetchPreview("https://rooms.example/", "https://example.com/", new AbortController().signal),
		]);
		assert(result.status === "rejected", "HTTP failure must refuse the preview");
		const failure = previewFailure(result.reason);
		assert(failure.code === "link-preview-failed" && failure.retry === "soon", "the server failure needs Retry");
	} finally {
		globalThis.fetch = saved;
	}
});

Deno.test("a non-2xx typed preview refusal keeps the service's retry policy", async () => {
	const { fetchPreview } = await import("../../../web/ui/state/chat/link_preview.ts");
	const saved = globalThis.fetch;
	globalThis.fetch = () =>
		Promise.resolve(
			Response.json({
				ok: false,
				failure: { code: "link-preview-forbidden", summary: "Refused address", retry: "never" },
			}, { status: 403 }),
		);
	try {
		const [result] = await Promise.allSettled([
			fetchPreview("https://rooms.example/", "https://example.com/", new AbortController().signal),
		]);
		assert(result.status === "rejected", "service refusal must stay a refusal");
		assert(previewFailure(result.reason).retry === "never", "HTTP fallback must not replace structured advice");
		assert(previewFailure(result.reason).code === "link-preview-forbidden", "the service owns the code");
	} finally {
		globalThis.fetch = saved;
	}
});

Deno.test("delivered links share only the pending read and cancel at the last departure", async () => {
	const { watchPreview } = await import("../../../web/ui/chat/message_preview.ts");
	const { store } = setup("delivered");
	const service = "https://rooms.example/";
	const url = "https://example.com/";
	const saved = globalThis.fetch;
	const requests: { signal: AbortSignal; reply: (r: Response) => void }[] = [];
	globalThis.fetch = (_address, options) => {
		const signal = options?.signal;
		if (signal == null) throw new Error("missing preview cancellation");
		return new Promise<Response>((reply) => requests.push({ signal, reply }));
	};
	try {
		const seen: string[] = [];
		const watch = (name: string) => watchPreview(store, service, url, () => seen.push(name));
		const first = watch("first");
		const second = watch("second");
		await new Promise((resolve) => setTimeout(resolve, 0));
		assert(requests.length === 1, "one link started two requests");
		first();
		assert(!requests[0].signal.aborted, "the second message lost its read");
		second();
		assert(requests[0].signal.aborted, "an offscreen read continued");
		const ready = Promise.withResolvers<void>();
		watchPreview(store, service, url, () => ready.resolve());
		const answer = () => Response.json({ ok: true, metadata: { requestedUrl: url, title: "Example", images: [] } });
		requests[0].reply(answer());
		await new Promise((resolve) => setTimeout(resolve, 0));
		watch("last");
		assert(Number(requests.length) === 2, "a stale completion evicted the retry");
		requests[1].reply(answer());
		await ready.promise;
		assert(seen.join() === "last", "a departed message repainted or a subscriber missed its answer");
		const leave = watch("fresh");
		await new Promise((resolve) => setTimeout(resolve, 0));
		assert(Number(requests.length) === 3, "the read cached a settled answer");
		leave();
		requests[2].reply(answer());
	} finally {
		globalThis.fetch = saved;
	}
});
