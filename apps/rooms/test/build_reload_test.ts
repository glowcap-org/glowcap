// A page whose server has moved to a new build reloads into it, asking only
// when it loses every connection it had or one comes back, and on the beat
// while it has none. The beat and the server's answers are the test's to
// drive, so nothing here waits on a clock.
/// <reference lib="dom" />
import { settle } from "./support/wait.ts";
import "./support/match_media.ts";
import { assertEquals } from "./assert.ts";
const { PageProjection } = await import("../web/ui/store/projection.ts");
const { openDir, setDirSession } = await import("../web/ui/store/dirs.ts");
const { bindReloadToBuild, pageReloadLoss } = await import("../web/ui/build_reload.ts");
const { mayReloadFor, servedBuild } = await import("../web/ui/served_build.ts");

/** What the page reads from a `ui-version` answer labeled `type`. */
function buildNamed(type: string | null, body: string, status = 200): Promise<string | null> {
	const response = new Response(body, { status });
	// A string body is labeled text by default, so an unlabeled answer drops it.
	if (type == null) response.headers.delete("content-type");
	else response.headers.set("content-type", type);
	return servedBuild(response);
}
const { dirId } = await import("../web/ui/directory.ts");
const { pageStorage } = await import("../web/ui/page_storage.ts");
const a = dirId("ocapn://a");
const b = dirId("ocapn://b");

/** A page with nothing to lose to a reload. */
const nothingLost = { loses: () => false, subscribe: () => () => {} };

/** A page served as build `current`. Each question its server is asked waits
 * in `asked` until the test answers it, and the beat ticks only on `tick()`. */
function watched(current = "one") {
	const projection = new PageProjection();
	const asked: Array<(build: string | null) => void> = [];
	const reloads: string[] = [];
	let beating: (() => void) | null = null;
	const { stop } = bindReloadToBuild(
		projection,
		{
			current,
			served: () => new Promise((resolve) => asked.push(resolve)),
			reload: (build) => {
				reloads.push(build);
				return true;
			},
		},
		nothingLost,
		(tick) => {
			beating = tick;
			return () => void (beating = null);
		},
	);
	/** Answer the oldest open question, then let the page read it. */
	const answer = async (build: string | null) => {
		const question = asked.shift();
		if (question === undefined) throw new Error("No question is open to answer");
		question(build);
		await settle();
	};
	return {
		projection,
		asked,
		reloads,
		answer,
		beating: () => beating != null,
		tick: () => beating?.(),
		/** Open directory `a` and connect it. */
		connect() {
			openDir(projection, a, "ocapn://a");
			setDirSession(projection, a, "connected");
		},
		done() {
			stop();
			projection.dispose();
		},
	};
}

Deno.test("a page without directories never asks", () => {
	const page = watched();
	assertEquals(page.asked.length, 0);
	assertEquals(page.beating(), false);
	page.done();
});

Deno.test("a first connection that opens before the beat never asks", () => {
	const page = watched();
	openDir(page.projection, a, "ocapn://a");
	assertEquals(page.asked.length, 0);
	assertEquals(page.beating(), true);
	setDirSession(page.projection, a, "connected");
	assertEquals(page.asked.length, 0);
	assertEquals(page.beating(), false);
	page.done();
});

Deno.test("a first connection that cannot open asks on the beat", async () => {
	const page = watched();
	openDir(page.projection, a, "ocapn://a");
	page.tick();
	await page.answer(null);
	setDirSession(page.projection, a, "disconnected");
	assertEquals(page.asked.length, 0);
	page.tick();
	await page.answer("two");
	assertEquals(page.reloads, ["two"]);
	page.done();
});

Deno.test("a directory that never connects beside a live one neither asks nor beats", () => {
	const page = watched();
	page.connect();
	openDir(page.projection, b, "ocapn://b");
	setDirSession(page.projection, b, "disconnected");
	assertEquals(page.asked.length, 0);
	assertEquals(page.beating(), false);
	page.done();
});

Deno.test("the page asks only once every connection it had is lost", () => {
	const page = watched();
	page.connect();
	openDir(page.projection, b, "ocapn://b");
	setDirSession(page.projection, b, "connected");
	setDirSession(page.projection, a, "reconnecting");
	assertEquals(page.asked.length, 0);
	assertEquals(page.beating(), false);
	setDirSession(page.projection, b, "reconnecting");
	assertEquals(page.asked.length, 1);
	assertEquals(page.beating(), true);
	page.done();
});

Deno.test("a refused reload keeps watching for a later build", async () => {
	const projection = new PageProjection();
	const asked: Array<(build: string | null) => void> = [];
	const attempts: string[] = [];
	const { stop } = bindReloadToBuild(
		projection,
		{
			current: "one",
			served: () => new Promise((resolve) => asked.push(resolve)),
			reload(build) {
				attempts.push(build);
				return build !== "two";
			},
		},
		nothingLost,
		() => () => {},
	);
	try {
		openDir(projection, a, "ocapn://a");
		setDirSession(projection, a, "connected");
		setDirSession(projection, a, "reconnecting");
		for (const answer of asked.splice(0)) answer("two");
		await settle();
		assertEquals(attempts, ["two"]);
		setDirSession(projection, a, "connected");
		assertEquals(asked.length, 1);
		for (const answer of asked.splice(0)) answer("three");
		await settle();
		assertEquals(attempts.at(-1), "three");
	} finally {
		stop();
		projection.dispose();
	}
});

Deno.test("a lost connection asks on the drop and on every beat until it returns", async () => {
	const page = watched();
	page.connect();
	setDirSession(page.projection, a, "reconnecting");
	assertEquals(page.asked.length, 1);
	await page.answer(null);
	page.tick();
	await page.answer("one");
	setDirSession(page.projection, a, "connected");
	assertEquals(page.beating(), false);
	await page.answer("one");
	assertEquals(page.reloads, []);
	page.done();
});

Deno.test("a server that comes back on another build reloads the page once and ends the binding", async () => {
	const page = watched();
	page.connect();
	setDirSession(page.projection, a, "reconnecting");
	await page.answer("two");
	assertEquals(page.reloads, ["two"]);
	assertEquals(page.beating(), false);
	setDirSession(page.projection, a, "connected");
	setDirSession(page.projection, a, "reconnecting");
	assertEquals(page.asked.length, 0);
	page.done();
});

Deno.test("overlapping checks that both name another build reload once", async () => {
	const page = watched();
	page.connect();
	setDirSession(page.projection, a, "reconnecting");
	page.tick();
	assertEquals(page.asked.length, 2);
	await page.answer("two");
	await page.answer("two");
	assertEquals(page.reloads, ["two"]);
	page.done();
});

Deno.test("a tab reloads for one build once, so a server that contradicts itself cannot loop it", () => {
	const kept = new Map<string, string>();
	const storage = {
		getItem: (key: string) => kept.get(key) ?? null,
		setItem: (key: string, value: string) => void kept.set(key, value),
	};
	const area = pageStorage(() => ({ ...storage, removeItem: () => {}, key: () => null, length: 0 }));
	assertEquals(mayReloadFor("two", area), true);
	assertEquals(mayReloadFor("two", area), false);
	assertEquals(mayReloadFor("three", area), true);
});

Deno.test("a tab whose browser will not keep the reload target never reloads by itself", () => {
	const refusing = pageStorage(() => {
		throw new DOMException("The operation is insecure.", "SecurityError");
	});
	assertEquals(mayReloadFor("two", refusing), false);
	assertEquals(mayReloadFor("two", refusing), false, "and asking again does not loop it");
});

const BUILT = "source-0123456789ab";
const NEWER = "source-ba9876543210";
const PAGE = "<!doctype html><html><body>Rooms</body></html>";

Deno.test("only a build name under a build name's type names a build", async () => {
	assertEquals(await buildNamed("text/html; charset=utf-8", PAGE), null);
	assertEquals(await buildNamed("text/plain", PAGE), null);
	assertEquals(await buildNamed("text/plain", ""), null);
	assertEquals(await buildNamed("text/plain", "\n"), null);
	assertEquals(await buildNamed("text/html", `${NEWER}\n`), null);
	assertEquals(await buildNamed(null, NEWER), null);
	assertEquals(await buildNamed("text/plain", "source-0123456789AB"), null);
	assertEquals(await buildNamed("text/plain", `${NEWER}-dirty`), null);
	// `rooms-web` answers text, and a static host answers the exported file as bytes.
	assertEquals(await buildNamed("text/plain; charset=utf-8", `${NEWER}\n`), NEWER);
	assertEquals(await buildNamed("application/octet-stream", NEWER), NEWER);
	assertEquals(await buildNamed("text/plain", "0123456789ab-dirty"), "0123456789ab-dirty");
	assertEquals(await buildNamed("text/plain", "0123456789ab"), "0123456789ab");
	assertEquals(await buildNamed("text/plain", "0123456789ab", 404), null, "a refused answer names no build");
});

Deno.test("a host that answers ui-version with the page never reloads it, and another build does", async () => {
	const page = watched(BUILT);
	page.connect();
	setDirSession(page.projection, a, "reconnecting");
	await page.answer(await buildNamed("text/html; charset=utf-8", PAGE));
	page.tick();
	await page.answer(await buildNamed("text/plain", ""));
	page.tick();
	await page.answer(await buildNamed("text/html", NEWER));
	page.tick();
	await page.answer(await buildNamed("text/plain", BUILT));
	assertEquals(page.reloads, []);
	page.tick();
	await page.answer(await buildNamed("application/octet-stream", `${NEWER}\n`));
	assertEquals(page.reloads, [NEWER]);
	page.done();
});

Deno.test("a new build waits until a reload loses nothing, once, however often it is named", async () => {
	const projection = new PageProjection();
	let loses = true;
	const listeners = new Set<() => void>();
	const reloads: string[] = [];
	const { check, stop } = bindReloadToBuild(projection, {
		current: "one",
		served: () => Promise.resolve("two"),
		reload: (build) => {
			reloads.push(build);
			return true;
		},
	}, {
		loses: () => loses,
		subscribe: (listener) => {
			listeners.add(listener);
			return () => listeners.delete(listener);
		},
	}, () => () => {});
	check();
	await settle();
	check();
	await settle();
	assertEquals([reloads, listeners.size], [[], 1], "one wait, and no reload while it would lose work");
	loses = false;
	for (const listener of [...listeners]) listener();
	await settle();
	assertEquals(reloads, ["two"]);
	stop();
	projection.dispose();
});

Deno.test("a reload that waited on lost work goes to the build served once it loses nothing", async () => {
	const projection = new PageProjection();
	let loses = true;
	const served = ["two", "one", "two"];
	const listeners = new Set<() => void>();
	const reloads: string[] = [];
	const { check, stop } = bindReloadToBuild(projection, {
		current: "one",
		served: () => Promise.resolve(served.shift() ?? null),
		reload: (build) => {
			reloads.push(build);
			return true;
		},
	}, {
		loses: () => loses,
		subscribe: (listener) => {
			listeners.add(listener);
			return () => listeners.delete(listener);
		},
	}, () => () => {});
	check();
	await settle();
	loses = false;
	for (const listener of [...listeners]) listener();
	await settle();
	assertEquals(reloads, [], "the server went back to this page's own build while it waited");
	check();
	await settle();
	assertEquals(reloads, ["two"], "the build served again later still reloads the page");
	stop();
	projection.dispose();
});

Deno.test("a page that stops while a reload waits on lost work stops listening for it", async () => {
	const projection = new PageProjection();
	const listeners = new Set<() => void>();
	const reloads: string[] = [];
	const { check, stop } = bindReloadToBuild(projection, {
		current: "one",
		served: () => Promise.resolve("two"),
		reload: (build) => {
			reloads.push(build);
			return true;
		},
	}, {
		loses: () => true,
		subscribe: (listener) => {
			listeners.add(listener);
			return () => listeners.delete(listener);
		},
	}, () => () => {});
	check();
	await settle();
	assertEquals(listeners.size, 1, "the reload waits on the lost work");
	stop();
	await settle();
	assertEquals([reloads, listeners.size], [[], 0], "a stopped page neither reloads nor listens");
	projection.dispose();
});

Deno.test("a page's reload loss hears the session it shows now, including one opened after the wait began", () => {
	const projection = new PageProjection();
	type Shown = { reloadLoses: boolean; subscribe(listener: () => void): () => void };
	const page: { projection: typeof projection; managedSession: Shown | null } = { projection, managedSession: null };
	const loss = pageReloadLoss(page);
	let heard = 0;
	const stop = loss.subscribe(() => heard++);
	assertEquals(loss.loses(), false, "a page with no session and no picked files loses nothing");
	projection.set({ drafts: new Map([["room", { text: "changed words", files: [], previews: [], changing: 7 }]]) });
	assertEquals(loss.loses(), true, "a line being changed is lost to a reload");
	projection.set({ drafts: new Map() });
	const listeners = new Set<() => void>();
	page.managedSession = {
		reloadLoses: true,
		subscribe: (listener) => {
			listeners.add(listener);
			return () => void listeners.delete(listener);
		},
	};
	projection.noteReturn();
	assertEquals([loss.loses(), listeners.size], [true, 1], "the session opened meanwhile is heard");
	const before = heard;
	for (const listener of [...listeners]) listener();
	assertEquals(heard, before + 1, "its changes reach the wait");
	stop();
	assertEquals(listeners.size, 0, "stopping lets go of the session too");
	projection.dispose();
});

Deno.test("a held reload waits for edits made during a build check and retries an unanswered check on the beat", async () => {
	const projection = new PageProjection();
	const asked: Array<(build: string | null) => void> = [];
	const reloads: string[] = [];
	const beat: { tick: (() => void) | null } = { tick: null };
	let loses = true;
	const listeners = new Set<() => void>();
	const { check, stop } = bindReloadToBuild(
		projection,
		{
			current: "one",
			served: () => new Promise((resolve) => asked.push(resolve)),
			reload: (build) => {
				reloads.push(build);
				return true;
			},
		},
		{
			loses: () => loses,
			subscribe: (listener) => {
				listeners.add(listener);
				return () => listeners.delete(listener);
			},
		},
		(tick) => {
			beat.tick = tick;
			return () => void (beat.tick = null);
		},
	);
	const answer = async (build: string | null) => {
		asked.shift()?.(build);
		await settle();
	};
	check();
	await answer("two");
	assertEquals(beat.tick == null, true, "a held reload waits on its loss, not the beat");
	loses = false;
	for (const listener of listeners) listener();
	await settle();
	loses = true;
	await answer("two");
	assertEquals([reloads, listeners.size], [[], 1], "an edit made while the server answered holds the reload again");
	loses = false;
	for (const listener of listeners) listener();
	await settle();
	await answer(null);
	assertEquals([reloads, beat.tick != null], [[], true], "no answer leaves the build asked for on the beat");
	beat.tick?.();
	await settle();
	await answer("two");
	assertEquals(reloads, ["two"], "the beat's answer reloads");
	stop();
	projection.dispose();
});

Deno.test("leaving and a build reload wait only while an edit holds words or files it did not begin from", async () => {
	const { editLosesWords, reloadLosesWork } = await import("../web/ui/build_reload.ts");
	const { chatItem, deliver, historyOf } = await import("../web/ui/store/items.ts");
	const { setDraft, startChange } = await import("../web/ui/store/drafts.ts");
	const { ensureRoom } = await import("../web/ui/store/convs.ts");
	const projection = new PageProjection();
	openDir(projection, a, "a");
	const { key } = ensureRoom(projection, a, "garden", { persistId: "garden" });
	const line = chatItem(projection, "ada", "posted words", true);
	deliver(projection, key, line);
	assertEquals(editLosesWords(projection), false, "no edit");
	startChange(projection, line.id, "posted words", key);
	assertEquals(projection.get().drafts.get(key)?.changing, line.id, "the edit began");
	assertEquals(editLosesWords(projection), false, "an edit not changed yet");
	const page = { projection, managedSession: null };
	assertEquals(reloadLosesWork(page), false, "an untouched edit holds no reload");
	const { MAX_SCROLLBACK } = await import("../web/ui/limits.ts");
	for (let at = 0; at < MAX_SCROLLBACK; at++) {
		deliver(projection, key, chatItem(projection, "bo", `line ${at}`, false));
	}
	assertEquals(
		[historyOf(projection, key).some((item) => item.id === line.id), editLosesWords(projection)],
		[false, false],
		"an untouched edit of a line that left the log loses nothing",
	);
	setDraft(projection, "changed words", key);
	assertEquals([editLosesWords(projection), reloadLosesWork(page)], [true, true], "an edit with new words");
});

Deno.test("leaving waits while files Rooms gave back are in a message box", async () => {
	const { leaveLosesWork } = await import("../web/ui/build_reload.ts");
	const { returnFiles, takeBackFiles } = await import("../web/ui/store/drafts.ts");
	const { ensureRoom } = await import("../web/ui/store/convs.ts");
	const projection = new PageProjection();
	openDir(projection, a, "a");
	const { key } = ensureRoom(projection, a, "garden", { persistId: "garden" });
	assertEquals(leaveLosesWork(projection), false, "nothing given back");
	returnFiles(projection, key, "send", [new File(["bytes"], "back.txt")]);
	assertEquals(leaveLosesWork(projection), true, "the session keeps no files");
	takeBackFiles(projection, key, "send");
	assertEquals(leaveLosesWork(projection), false, "the room's copy took them out");
});

Deno.test("a build reload and a workspace switch wait while an open edit holds files set aside", async () => {
	const { reloadLosesWork } = await import("../web/ui/build_reload.ts");
	const { chatItem, deliver } = await import("../web/ui/store/items.ts");
	const { addDraftFiles, cancelChange, startChange } = await import("../web/ui/store/drafts.ts");
	const { ensureRoom } = await import("../web/ui/store/convs.ts");
	const projection = new PageProjection();
	openDir(projection, a, "a");
	const { key } = ensureRoom(projection, a, "garden", { persistId: "garden" });
	const page = { projection, managedSession: null };
	addDraftFiles(projection, [new File(["bytes"], "aside.txt")], key);
	const line = chatItem(projection, "ada", "posted words", true);
	deliver(projection, key, line);
	startChange(projection, line.id, "posted words", key);
	assertEquals(projection.get().drafts.get(key)?.files, [], "the edit holds only its own files");
	assertEquals(reloadLosesWork(page), true, "the files the edit set aside");
	cancelChange(projection, key);
	assertEquals(reloadLosesWork(page), true, "the files are back in the box");
	projection.dispose();
});
