// The page's browser controller holds a draft preview's request, so however
// many composers ask, one request answers, and a refused send restores the
// preview without restarting it.
/// <reference lib="dom" />
import { assert, assertEquals } from "../../assert.ts";
import { fixture, store, tick } from "./fixture.ts";
const { createRoomsBrowserController } = await import("../../../web/ui/controller/create_browser.ts");

const SERVICE = "http://rooms.example/";
const LINK = "https://example.com/a";

/** One request the controller made, which the test answers. */
interface Asked {
	readonly refresh: boolean;
	readonly signal: AbortSignal;
	answer(title: string): void;
}

/** A page with its browser controller and a draft offering one preview, over a
 * fetch the test answers. */
async function previewing(body: (f: ReturnType<typeof setup>) => Promise<void>) {
	const f = setup();
	const saved = globalThis.fetch;
	globalThis.fetch = (address, options) => {
		const signal = options?.signal;
		assert(signal != null, "the preview request lost its abort signal");
		const reply = Promise.withResolvers<Response>();
		f.asked.push({
			refresh: new URL(String(address)).searchParams.get("refresh") === "1",
			signal,
			answer: (title) =>
				reply.resolve(Response.json({ ok: true, metadata: { requestedUrl: LINK, title, images: [] } })),
		});
		return reply.promise;
	};
	try {
		await body(f);
	} finally {
		globalThis.fetch = saved;
		f.close();
	}
}

function setup() {
	const f = fixture();
	f.page.projection.set({ server: { base: SERVICE, chosen: false, directory: null } });
	const browser = createRoomsBrowserController(
		f.page,
		() => {},
		() => "/",
		() => Promise.reject(new Error("unexpected workspace open")),
	);
	const key = store.draftKey(f.first.key);
	f.actions.setDraft(`see ${LINK}`);
	const offered = store.draftFor(f.page.projection, key).previews[0];
	assert(offered?.state === "offered", "the draft offered no preview");
	const id = offered.id;
	const asked: Asked[] = [];
	const request = (index: number) => {
		const found = asked[index];
		assert(found != null, `request ${index} was never made`);
		return found;
	};
	const preview = () => store.draftFor(f.page.projection, key).previews.find((candidate) => candidate.id === id);
	const title = () => {
		const shown = preview();
		return shown?.state === "ready" ? shown.metadata.title : shown?.state;
	};
	const load = () => browser.loadPreview(key, id, SERVICE);
	return { ...f, browser, key, id, asked, request, preview, title, load };
}

/** Let requests reach the fetch and answers reach the store through the application. */
async function settle() {
	for (let turn = 0; turn < 8; turn++) await new Promise((resolve) => setTimeout(resolve, 0));
	await tick();
}

/** Send the draft and let the session refuse it, which restores the draft. */
async function sendRefused(f: ReturnType<typeof setup>, meanwhile: () => Promise<void>) {
	f.actions.send();
	await tick();
	assertEquals(store.draftFor(f.page.projection, f.key).previews, [], "the send did not clear the draft");
	await meanwhile();
	f.completion.reject(new Error("refused by the exact source"));
	await tick();
	assertEquals(f.preview()?.state, "fetching", "the refused send did not restore the fetching preview");
}

Deno.test("two loads for one preview make one request", () =>
	previewing(async (f) => {
		f.load();
		f.load();
		await settle();
		assertEquals(f.asked.length, 1, "a second load started a second request");
		f.request(0).answer("Example");
		await settle();
		assertEquals(f.title(), "Example");
	}));

Deno.test("a fetching preview with no request held is started, and one with a request held is not", () =>
	previewing(async (f) => {
		store.startDraftPreview(f.page.projection, f.key, f.id);
		f.load();
		await settle();
		assertEquals(f.asked.length, 1, "a fetching preview that no request answers was not started");
		f.load();
		await settle();
		assertEquals(f.asked.length, 1, "a fetching preview with its request held was started again");
	}));

Deno.test("a request that answers after its draft was cleared and restored lands in the restored preview", () =>
	previewing(async (f) => {
		f.load();
		await settle();
		await sendRefused(f, () => Promise.resolve());
		f.load();
		await settle();
		assertEquals(f.asked.length, 1, "the restored preview restarted its request");
		f.request(0).answer("Example");
		await settle();
		assertEquals(f.title(), "Example");
	}));

Deno.test("a request that answered while its draft was cleared leaves the restored preview startable", () =>
	previewing(async (f) => {
		f.load();
		await settle();
		await sendRefused(f, async () => {
			f.request(0).answer("Lost");
			await settle();
		});
		f.load();
		await settle();
		assertEquals(f.asked.length, 2, "the restored preview with no request held was not started");
		f.request(1).answer("Example");
		await settle();
		assertEquals(f.title(), "Example");
	}));

Deno.test("removing a preview aborts its request, and its late answer is refused", () =>
	previewing(async (f) => {
		f.load();
		await settle();
		f.browser.removePreview(f.key, f.id);
		assert(f.request(0).signal.aborted, "removing the preview left its request running");
		f.request(0).answer("Late");
		await settle();
		assertEquals(f.title(), "removed");
	}));

Deno.test("retrying a preview starts its next attempt, and the old attempt's answer is refused", () =>
	previewing(async (f) => {
		f.load();
		await settle();
		// The preview fails while its request is still held, so only the retry ends that request.
		store.settleDraftPreview(f.page.projection, f.key, f.id, 0, {
			state: "failed",
			failure: { code: "link-preview-failed", summary: "No preview", retry: "soon" },
		});
		f.browser.retryPreview(f.key, f.id);
		assert(f.request(0).signal.aborted, "the retry left the old attempt's request running");
		f.load();
		await settle();
		assertEquals([f.asked.length, f.request(1).refresh, f.preview()?.attempt], [2, true, 1]);
		f.request(0).answer("Old");
		await settle();
		assertEquals(f.title(), "fetching", "the old attempt's answer settled the new attempt");
		f.request(1).answer("New");
		await settle();
		assertEquals(f.title(), "New");
	}));
