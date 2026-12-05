// The page's browser controller holds a draft preview's request, so however
// many composers ask, one request answers, and a request ends once its preview
// leaves the draft.
/// <reference lib="dom" />
import { assert, assertEquals } from "../../assert.ts";
import { fixture, store, tick } from "./fixture.ts";
const { createRoomsBrowserController } = await import("../../../web/ui/controller/create_browser.ts");
const { draftPreviewRequests } = await import("../../../web/ui/composer/previews.ts");
const { LINK_PREVIEW_FETCH_TIMEOUT_MS, SERVER_ANSWER_TIMEOUT_MS } = await import("../../../lib/application_data.ts");

const SERVICE = "http://rooms.example/";
const OTHER = "http://elsewhere.example/";
const LINK = "https://example.com/a";
const FAILURE = { code: "link-preview-failed", summary: "No preview", retry: "soon" } as const;
const OLD = { requestedUrl: LINK, title: "Old", images: [] };

/** One request the controller made, which the test answers. */
interface Asked {
	/** Where the request went. */
	readonly address: string;
	readonly refresh: boolean;
	readonly signal: AbortSignal;
	answer(title: string): void;
	/** Answer as the Rooms server does when the page gave no preview. */
	refuse(): void;
	/** Reject as a fetch does once its request is aborted. */
	abandon(): void;
}

/** A page with its browser controller, its preview requests over a clock the
 * test fires, and a draft offering one preview, over a fetch the test answers. */
async function previewing(body: (f: ReturnType<typeof setup>) => Promise<void>) {
	const f = setup();
	const saved = globalThis.fetch;
	globalThis.fetch = (address, options) => {
		const signal = options?.signal;
		assert(signal != null, "the preview request lost its abort signal");
		const reply = Promise.withResolvers<Response>();
		const target = new URL(String(address)).searchParams.get("url");
		f.asked.push({
			address: String(address),
			refresh: new URL(String(address)).searchParams.get("refresh") === "1",
			signal,
			answer: (title) =>
				reply.resolve(Response.json({ ok: true, metadata: { requestedUrl: target, title, images: [] } })),
			refuse: () => reply.resolve(Response.json({ ok: false, failure: FAILURE }, { status: 502 })),
			abandon: () => {
				assert(signal.aborted, "a request was abandoned before it was aborted");
				reply.reject(signal.reason);
			},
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
	const clock = manualClock();
	const requests = draftPreviewRequests(f.page.projection, clock);
	const load = (preview = id, service = SERVICE) => requests.load(key, preview, service);
	return { ...f, browser, clock, key, id, asked, request, preview, title, load };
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

Deno.test("a refused send restarts the restored preview, and the ended request's answer is refused", () =>
	previewing(async (f) => {
		f.load();
		await settle();
		await sendRefused(f, () => Promise.resolve());
		assert(f.request(0).signal.aborted, "the send left its preview's request running");
		f.load();
		await settle();
		assertEquals(f.asked.length, 2, "the restored preview did not start a request");
		f.request(0).answer("Old");
		await settle();
		assertEquals(f.title(), "fetching", "the ended request's answer settled the restored preview");
		f.request(1).answer("Example");
		await settle();
		assertEquals(f.title(), "Example");
	}));

Deno.test("a load on another service ends the request on the first, and only the second answer lands", () =>
	previewing(async (f) => {
		f.load();
		await settle();
		f.load(f.id, OTHER);
		await settle();
		assertEquals(f.asked.length, 2, "a load on another service did not start its own request");
		assert(f.request(0).signal.aborted, "the request on the first service kept running");
		assertEquals(f.clock.armed.size, 1, "the request on the first service left its deadline armed");
		f.request(0).answer("Old");
		await settle();
		assertEquals(f.title(), "fetching", "the first service's answer settled the preview");
		f.request(1).answer("New");
		await settle();
		assertEquals(f.title(), "New");
	}));

Deno.test("a link edited out of its draft ends its request", () =>
	previewing(async (f) => {
		f.load();
		await settle();
		f.actions.setDraft("see nothing");
		assert(f.request(0).signal.aborted, "the edited-out link left its request running");
	}));

Deno.test("a sent draft ends its preview requests", () =>
	previewing(async (f) => {
		f.load();
		await settle();
		f.actions.send();
		await tick();
		assert(f.request(0).signal.aborted, "the sent draft left its preview's request running");
		f.completion.resolve();
		await tick();
	}));

Deno.test("a change to another draft, or one that keeps the link, ends no request", () =>
	previewing(async (f) => {
		f.load();
		await settle();
		store.setDraft(f.page.projection, "elsewhere https://example.com/b", store.draftKey(f.second.key));
		f.actions.setDraft(`see ${LINK} again`);
		assert(!f.request(0).signal.aborted, "an edit that kept the preview ended its request");
		f.request(0).answer("Example");
		await settle();
		assertEquals(f.title(), "Example");
	}));

Deno.test("the page's requests read no draft while none is held", () =>
	previewing(async (f) => {
		const projection = f.page.projection;
		const get = projection.get.bind(projection);
		let reads = 0;
		const glance = () => {
			reads = 0;
			projection.get = () =>
				new Proxy(get(), {
					get(state, field, receiver) {
						if (field === "drafts") reads++;
						return Reflect.get(state, field, receiver);
					},
				});
			try {
				projection.set({ visible: !get().visible });
			} finally {
				projection.get = get;
			}
			return reads;
		};
		assertEquals(glance(), 0, "a store change read a draft with no request held");
		f.load();
		await settle();
		assert(glance() > 0, "a store change with a request held did not look at its draft");
		f.request(0).answer("Example");
		await settle();
		assertEquals(glance(), 0, "a store change read a draft after the request answered");
	}));

Deno.test("a request the send ended fails nothing, and the restored preview starts again", () =>
	previewing(async (f) => {
		f.load();
		await settle();
		await sendRefused(f, async () => {
			f.request(0).abandon();
			await settle();
		});
		assertEquals(f.clock.armed.size, 0, "the ended request left its deadline armed");
		f.load();
		await settle();
		assertEquals(f.asked.length, 2, "the restored preview with no request held was not started");
		f.request(1).answer("Example");
		await settle();
		assertEquals([f.title(), f.clock.armed.size], ["Example", 0]);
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

Deno.test("a failed preview's retry starts its next attempt, and a late answer for the old one is refused", () =>
	previewing(async (f) => {
		f.load();
		await settle();
		f.request(0).refuse();
		await settle();
		assertEquals(f.title(), "failed", "the refused request did not fail its preview");
		f.browser.retryPreview(f.key, f.id);
		assertEquals([f.preview()?.state, f.preview()?.attempt], ["offered", 1]);
		f.load();
		await settle();
		assertEquals([f.asked.length, f.request(1).refresh], [2, true]);
		store.settleDraftPreview(f.page.projection, f.key, f.id, 0, { state: "ready", metadata: OLD });
		assertEquals(f.title(), "fetching", "a late answer for the old attempt settled the new attempt");
		f.request(1).answer("New");
		await settle();
		assertEquals(f.title(), "New");
	}));

/** A clock the test fires by hand, which shows every timer still armed. */
function manualClock() {
	const armed = new Map<number, { readonly ms: number; readonly run: () => void }>();
	let next = 0;
	return {
		armed,
		after(ms: number, run: () => void) {
			const timer = next++;
			armed.set(timer, { ms, run });
			return () => armed.delete(timer);
		},
		fire() {
			const due = [...armed.values()];
			armed.clear();
			for (const timer of due) timer.run();
		},
	};
}

Deno.test("a request that never answers fails at its deadline, and a retry starts the next attempt", () =>
	previewing(async (f) => {
		const { clock, load } = f;
		load();
		await settle();
		assertEquals(
			[...clock.armed.values()].map((timer) => timer.ms),
			[LINK_PREVIEW_FETCH_TIMEOUT_MS + SERVER_ANSWER_TIMEOUT_MS],
			"the request armed no deadline of the server's bound and the page's wait",
		);
		clock.fire();
		assert(f.request(0).signal.aborted, "the deadline left its request running");
		const failed = f.preview();
		assertEquals(failed?.state === "failed" ? failed.failure.retry : failed?.state, "soon");
		f.request(0).answer("Late");
		await settle();
		assertEquals(f.title(), "failed", "the expired request's answer settled its preview");
		f.browser.retryPreview(f.key, f.id);
		load();
		await settle();
		assertEquals([f.asked.length, f.request(1).refresh, f.preview()?.attempt], [2, true, 1]);
		f.request(1).answer("New");
		await settle();
		assertEquals(f.title(), "New");
	}));

Deno.test("a clock that runs its deadline at once settles the preview failed", () =>
	previewing(async (f) => {
		const immediate = draftPreviewRequests(f.page.projection, {
			after(_ms, run) {
				run();
				return () => {};
			},
		});
		immediate.load(f.key, f.id, SERVICE);
		await settle();
		assertEquals(f.preview()?.state, "failed");
		assert(f.request(0).signal.aborted, "the instant deadline left its request running");
	}));

Deno.test("no deadline outlives its request", () =>
	previewing(async (f) => {
		const { clock, load } = f;
		const offer = (link: string) => {
			f.actions.setDraft(`see ${link}`);
			const offered = store.draftFor(f.page.projection, f.key).previews[0];
			assert(offered != null, `the draft offered no preview for ${link}`);
			return offered.id;
		};
		load();
		await settle();
		f.request(0).answer("Example");
		await settle();
		assertEquals([f.title(), clock.armed.size], ["Example", 0], "an answered request left its deadline armed");
		load(offer("https://example.com/b"));
		await settle();
		assertEquals(clock.armed.size, 1, "the second request armed no deadline");
		f.actions.setDraft("see nothing");
		assertEquals(clock.armed.size, 0, "a request the store ended left its deadline armed");
		const third = offer("https://example.com/c");
		load(third);
		await settle();
		f.page.projection.set({ server: { base: OTHER, chosen: true, directory: null } });
		assertEquals(clock.armed.size, 0, "a request on the page's former server left its deadline armed");
		load(third, OTHER);
		await settle();
		f.request(f.asked.length - 1).answer("Example");
		await settle();
		assertEquals(clock.armed.size, 0, "the request on the new server left its deadline armed");
	}));

Deno.test("a change of the page's Rooms server ends a held request, and the next load starts one there", () =>
	previewing(async (f) => {
		f.load();
		await settle();
		f.page.projection.set({ server: { base: OTHER, chosen: true, directory: null } });
		assert(f.request(0).signal.aborted, "the request on the page's former server kept running");
		assertEquals(f.clock.armed.size, 0, "the ended request left its deadline armed");
		f.request(0).answer("Old");
		await settle();
		assertEquals(f.title(), "fetching", "the former server's answer settled the preview");
		f.load(f.id, OTHER);
		await settle();
		assertEquals([f.asked.length, f.request(1).address.startsWith(OTHER)], [2, true]);
		f.request(1).answer("New");
		await settle();
		assertEquals([f.title(), f.clock.armed.size], ["New", 0]);
	}));

Deno.test("a page left with no Rooms server ends a held request", () =>
	previewing(async (f) => {
		f.load();
		await settle();
		f.page.projection.set({ server: null });
		assert(f.request(0).signal.aborted, "the request outlived the page's Rooms server");
		assertEquals(f.clock.armed.size, 0, "the ended request left its deadline armed");
		f.request(0).answer("Old");
		await settle();
		assertEquals(f.title(), "fetching", "the former server's answer settled the preview");
	}));

Deno.test("removing one of two previews ends only its own request", () =>
	previewing(async (f) => {
		f.actions.setDraft(`see ${LINK} and https://example.com/b`);
		const other = store.draftFor(f.page.projection, f.key).previews.find((preview) => preview.id !== f.id);
		assert(other != null, "the draft offered no second preview");
		f.load();
		f.load(other.id);
		await settle();
		assertEquals([f.asked.length, f.clock.armed.size], [2, 2]);
		f.browser.removePreview(f.key, f.id);
		assert(f.request(0).signal.aborted, "the removed preview's request kept running");
		assert(!f.request(1).signal.aborted, "removing one preview ended the other's request");
		assertEquals(f.clock.armed.size, 1, "the removed preview's request left its deadline armed");
		f.request(1).answer("B");
		await settle();
		const landed = store.draftFor(f.page.projection, f.key).previews.find((preview) => preview.id === other.id);
		assertEquals(landed?.state === "ready" ? landed.metadata.title : landed?.state, "B");
		assertEquals(f.clock.armed.size, 0, "the answered request left its deadline armed");
	}));

Deno.test("a closed conversation ends its draft's preview requests", () =>
	previewing(async (f) => {
		f.load();
		await settle();
		store.forgetConv(f.page.projection, f.first.key);
		assert(f.request(0).signal.aborted, "the closed conversation's preview request kept running");
		assertEquals(f.clock.armed.size, 0, "the ended request left its deadline armed");
		f.request(0).abandon();
		await settle();
		assertEquals(f.preview(), undefined, "the ended request settled a preview in a closed conversation");
	}));
