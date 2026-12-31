// What a page reads over its link to a session elsewhere goes through one
// door: a read waits while the link is replaced, a connection lost under it
// ends the link, and each panel that holds what it read reads it again over
// the new link.
/// <reference lib="dom" />
import "../support/match_media.ts";
import { assert, assertEquals } from "../assert.ts";
import { settle, until, within } from "../support/wait.ts";
import { deferred, parkedReceive, snapshot, viewer } from "../support/managed_viewer.ts";
import { closed, FakeClock, fakeHandle, linkedWorkspace, relinking, update } from "../support/managed_link.ts";
import type { FileSources } from "../../web/ui/session/attached_files.ts";
import type { PresentedFile } from "../../web/ui/session/managed/lines/files.ts";
import { browserFailure } from "../support/browser_failure.ts";
import { connectionLost, LocalRefusal } from "../../lib/text/failure.ts";
const { ManagedHistory } = await import("../../web/ui/session/managed/lines/history.ts");
const { managedOperations } = await import("../../web/ui/session/managed/operations/operations.ts");
const { RoomsPage } = await import("../../web/ui/page.ts");
const { AttachedSessionFiles } = await import("../../web/ui/session/attached_files.ts");
const { dirId } = await import("../../web/ui/rooms/directory.ts");
const store = await import("../../web/ui/store.ts");

Deno.test("a read asked for while the link is being replaced waits for the new link and runs over it", async () => {
	const first = linkedWorkspace("first", [], { custodyRecipe: () => Promise.resolve("over the first link") });
	const second = linkedWorkspace("second", [], { custodyRecipe: () => Promise.resolve("over the new link") });
	const dial = deferred<unknown>();
	const session = viewer(first.workspace, undefined, { relink: () => dial.promise }, false, new FakeClock());
	await session.start();
	first.lose();
	await settle();
	assertEquals(session.link?.state.kind, "dialing", "the page dials again");
	let answer: string | null = null;
	const read = session.request((workspace) => workspace.custodyRecipe("{}")).then((said: string) => answer = said);
	await settle();
	assertEquals(answer, null, "the read waits while the link is being replaced");
	dial.resolve(second.workspace);
	await within(read, "the read over the new link");
	assertEquals(answer, "over the new link");
	await session.close();
});

Deno.test("what the page keeps moves once the new link is live, so a hook reads through the door at once", async () => {
	const first = linkedWorkspace("first", []);
	const second = linkedWorkspace("second", [], { custodyRecipe: () => Promise.resolve("over the new link") });
	const { session } = relinking(first.workspace, second.workspace);
	await session.start();
	const heard: { live: boolean; read: Promise<string> }[] = [];
	session.onRelink(() =>
		heard.push({
			live: session.link?.live === true,
			read: session.request((workspace) => workspace.custodyRecipe("{}")),
		})
	);
	first.lose();
	await settle();
	assertEquals(heard.length, 1, "the move reaches its hooks");
	assert(heard[0].live, "the link is live before the move's hooks run");
	assertEquals(await within(heard[0].read, "the hook's read"), "over the new link");
	await session.close();
});

Deno.test("an owner that throws while the link moves is reported, and every owner after it still moves", async () => {
	const first = linkedWorkspace("first", []);
	const second = linkedWorkspace("second", []);
	const reports: unknown[] = [];
	const { session, relinked } = relinking(first.workspace, second.workspace, {
		report: (_source, error) => reports.push(error),
	});
	await session.start();
	const broken = new Error("a broken owner");
	const heard: string[] = [];
	session.onRelink(() => {
		throw broken;
	});
	session.onRelink(() => heard.push("the next owner"));
	first.lose();
	await relinked();
	await settle();
	assertEquals([heard, reports], [["the next owner"], [broken]]);
	await session.close();
});

Deno.test("a connection lost under a read through the door ends the link, and the read says why", async () => {
	const first = linkedWorkspace("first", [], { custodyRecipe: () => Promise.reject(closed()) });
	const second = linkedWorkspace("second", []);
	const { session } = relinking(first.workspace, second.workspace);
	await session.start();
	const [read] = await Promise.allSettled([session.request((workspace) => workspace.custodyRecipe("{}"))]);
	assert(read.status === "rejected", "the read fails");
	assert(connectionLost(read.reason), "the read says the connection was lost");
	await settle();
	assertEquals([first.state.freed, session.link?.live], [1, true], "the new link is live");
	first.lose();
	await session.close();
});

Deno.test("a read the session answers with its own unreachable line leaves the link live, and the read gets that refusal", async () => {
	// The session wrote the line, so it carries a binding status: the session
	// could not reach something itself, and this side's connection stands.
	const line = browserFailure(500, "session-unreachable: the store did not answer", "session-unreachable");
	const first = linkedWorkspace("first", [], { custodyRecipe: () => Promise.reject(line) });
	const second = linkedWorkspace("second", []);
	const { session, dials } = relinking(first.workspace, second.workspace);
	await session.start();
	const [read] = await Promise.allSettled([session.request((workspace) => workspace.custodyRecipe("{}"))]);
	assert(read.status === "rejected" && read.reason === line, "the read gets the session's own refusal");
	await settle();
	assertEquals([session.link?.live, dials(), first.state.freed], [true, 0, 0], "the link stands");
	first.lose();
	await session.close();
});

Deno.test("a connection lost under a typing level ends the link", async () => {
	const sender = { set: () => Promise.reject(closed()), free() {} };
	const first = linkedWorkspace("first", [], { typingSender: () => Promise.resolve(sender) });
	const second = linkedWorkspace("second", []);
	const { session } = relinking(first.workspace, second.workspace);
	await session.start();
	await session.typing.set("dm", "selected", true);
	await settle();
	assertEquals([first.state.freed, session.link?.live], [1, true], "the new link is live");
	first.lose();
	await session.close();
});

/** History over a page attached through `first`, whose dial reaches `second`,
 * wired to the move as the page wires it. */
async function historyOver(
	first: ReturnType<typeof linkedWorkspace>,
	second: ReturnType<typeof linkedWorkspace>,
	prepare: (page: InstanceType<typeof RoomsPage>) => void = () => {},
) {
	const page = new RoomsPage();
	prepare(page);
	const { session } = relinking(first.workspace, second.workspace);
	const failures: unknown[] = [];
	await session.start();
	session.permits = () => true;
	const history = new ManagedHistory(page, session, (_source, error) => failures.push(error));
	session.onRelink(() => history.relink());
	history.start();
	return { page, session, history, failures };
}

/** An archive reader named `name` whose opening is recorded in `opened` and
 * its release in `freed`. */
function archive(name: string, opened: string[], freed: string[]) {
	return () => {
		opened.push(name);
		return Promise.resolve({
			read: () => Promise.resolve({ next: "0", more: false, records: [] }),
			free: () => freed.push(name),
		});
	};
}

Deno.test("history held over a replaced link opens its reader again over the new one", async () => {
	const opened: string[] = [];
	const freed: string[] = [];
	const first = linkedWorkspace("first", [], { deviceHistory: archive("first", opened, freed) });
	const second = linkedWorkspace("second", [], { deviceHistory: archive("second", opened, freed) });
	const f = await historyOver(first, second);
	await until(() => f.page.projection.get().archiveTarget.status === "connected", "the first reader");
	const before = f.page.projection.get().archiveTarget;
	first.lose();
	await until(() => opened.includes("second"), "the reader over the new link");
	assertEquals(freed, ["first"], "the reader over the old link is released once");
	await until(() => f.page.projection.get().archiveTarget.status === "connected", "the new reader");
	// The archive shares list reads again whenever this target changes.
	assert(f.page.projection.get().archiveTarget !== before, "the archive target is set again over the new link");
	assertEquals(f.failures, []);
	await f.history.close();
	await f.session.close();
});

Deno.test("a file in saved history opens over the link that is live when it is pressed", async () => {
	const room = {
		kind: "room",
		id: "room",
		directory: "directory",
		name: "garden",
		access: null,
		control: null,
		reconnect: "manual",
		standing: null,
		draft: "",
	} as const;
	const line = {
		kind: "line",
		source: "source",
		generation: "generation",
		id: "line",
		conversationKind: "room",
		directory: "directory",
		conversation: room.id,
		from: "bo",
		text: "notes",
		mine: false,
		at: 1,
		order: 1,
		state: "present",
		previewUrls: [],
		attachments: [
			{ name: "notes.txt", mime: "text/plain", size: 1, width: 0, height: 0, blob: "a".repeat(64) },
		],
	};
	const held = () => {
		const current = snapshot();
		current.intent.conversations = [room];
		return Promise.resolve(current);
	};
	const read: string[] = [];
	const reads: string[] = [];
	const reader = (name: string) => () =>
		Promise.resolve({
			read: () => {
				reads.push(name);
				return Promise.resolve({ next: "1", more: false, records: [{ record: line }] });
			},
			openAttachment: () => {
				read.push(name);
				return new Promise<never>(() => {});
			},
			free() {},
		});
	const first = linkedWorkspace("first", [], { snapshot: held, deviceHistory: reader("first") });
	const second = linkedWorkspace("second", [], { snapshot: held, deviceHistory: reader("second") });
	const f = await historyOver(first, second, (page) => {
		store.openDir(page.projection, dirId("directory"), "");
		store.ensureRoom(page.projection, dirId("directory"), room.name, { persistId: room.id });
	});
	const files = new AttachedSessionFiles<PresentedFile>(
		fakeHandle<FileSources<PresentedFile>>({ releaseAttachment() {} }),
		f.page.projection,
	);
	f.history.bindFiles(files);
	await f.history.refresh();
	const conv = store.convByPersistId(f.page.projection, room.id);
	assert(conv != null, "the room is on the page");
	const view = () =>
		store.historyOf(f.page.projection, conv.key)
			.flatMap((item) => item.kind === "chat" ? item.attachments ?? [] : [])[0];
	const drawn = view().id;
	first.lose();
	await until(() => reads.includes("second"), "the room's history over the new link");
	await until(() => f.page.projection.get().archiveTarget.status === "connected", "the new reader");
	assertEquals(view().id, drawn, "the file on the page is the same one");
	files.open(conv.key, drawn);
	await settle();
	assertEquals(read, ["second"]);
	files.close();
	await f.history.close();
	await f.session.close();
	store.forgetConv(f.page.projection, conv.key);
});

Deno.test("a reader that arrives after its link was replaced is freed and opened again over the new link", async () => {
	const opened: string[] = [];
	const freed: string[] = [];
	const late = Promise.withResolvers<unknown>();
	const first = linkedWorkspace("first", [], { deviceHistory: () => late.promise });
	const second = linkedWorkspace("second", [], { deviceHistory: archive("second", opened, freed) });
	const f = await historyOver(first, second);
	first.lose();
	await settle();
	assertEquals([f.session.link?.live, first.state.freed], [true, 1], "the new link is live");
	late.resolve({
		read: () => Promise.resolve({ next: "0", more: false, records: [] }),
		free: () => freed.push("late"),
	});
	await until(() => opened.includes("second"), "the reader over the new link");
	await until(() => f.page.projection.get().archiveTarget.status === "connected", "the new reader");
	assertEquals(freed, ["late"], "the late reader is freed, and the new one is held");
	assertEquals(f.failures, []);
	await f.history.close();
	await f.session.close();
});

Deno.test("history says nothing of a lost connection, which the link tells", async () => {
	const opened: string[] = [];
	const first = linkedWorkspace("first", [], { deviceHistory: () => Promise.reject(closed()) });
	const second = linkedWorkspace("second", [], { deviceHistory: archive("second", opened, []) });
	const f = await historyOver(first, second);
	await until(() => opened.includes("second"), "the reader over the new link");
	await until(() => f.page.projection.get().archiveTarget.status === "connected", "the new reader");
	assertEquals(f.failures, [], "history reports nothing of the lost connection");
	first.lose();
	await f.history.close();
	await f.session.close();
});

Deno.test("an operations pane that failed while the link was gone shows its content over the new link without a press", async () => {
	const held = () => {
		const current = snapshot();
		current.intent.operations = [{ kind: "listeners", handle: { role: "operations", key: "held" } }];
		return Promise.resolve(current);
	};
	const first = linkedWorkspace("first", [], {
		snapshot: held,
		operationsReader: () => Promise.reject(closed()),
	});
	const second = linkedWorkspace("second", [], {
		snapshot: held,
		operationsReader: () => Promise.resolve({ snapshot: () => Promise.resolve([{ id: 1 }]), free() {} }),
	});
	const page = new RoomsPage();
	const { session } = relinking(first.workspace, second.workspace);
	await session.start();
	const operations = managedOperations(page, session);
	const [read] = await Promise.allSettled([operations.refreshOpsCap("listeners")]);
	assert(read.status === "rejected", "the pane's read fails with the link");
	await until(() => page.projection.get().listeners != null, "the pane to read again over the new link");
	assertEquals(page.projection.get().listeners, [{ id: 1 }]);
	first.lose();
	await session.close();
});

for (const outcome of ["registered", "replaced", "cancelled"] as const) {
	Deno.test(`managed directory readiness retains its original choice: ${outcome}`, async () => {
		const current = snapshot();
		const original = {
			id: "directory",
			access: "access",
			source: "source",
			home: true,
			nick: "ada",
			nickAllocation: "exact" as const,
			standing: null,
		};
		current.intent.directories.push(original);
		const link = linkedWorkspace("directory", [], {
			snapshot: () => Promise.resolve(structuredClone(current)),
		});
		const session = viewer(link.workspace);
		await session.readNow();
		assertEquals(session.freshness, "waiting");
		await session.start();
		const abort = new AbortController();
		let settled = false;
		const ready = session.directoryRegistered(original, abort.signal).finally(() => settled = true);
		const result = Promise.allSettled([ready]);
		await Promise.resolve();
		assertEquals(settled, false, "directory custody alone supplies no registered name");
		if (outcome === "cancelled") abort.abort();
		else {
			current.intent.directories[0] = outcome === "registered"
				? { ...original, name: "registration", assignedNick: "ada" }
				: { ...original, source: "replacement" };
			current.revision = "2";
			await session.readNow();
			assertEquals(session.freshness, "stale");
			assertEquals(settled, false);
			link.changed();
		}
		assertEquals(
			(await within(result, "the directory readiness result"))[0].status,
			outcome === "replaced" ? "rejected" : "fulfilled",
		);
		await session.close();
	});
}

Deno.test("a retried registration that fails ends the wait with its reason", async () => {
	let retries = 0;
	const current = snapshot();
	const original = {
		id: "directory",
		access: "access",
		source: "source",
		home: true,
		nick: "ada",
		nickAllocation: "exact" as const,
		standing: null,
	};
	current.intent.directories.push(original);
	const link = linkedWorkspace("directory", [], {
		snapshot: () => Promise.resolve(structuredClone(current)),
		retryMembership: () => {
			retries++;
			return Promise.resolve();
		},
	});
	const session = viewer(link.workspace);
	await session.start();
	session.actions.registrationReported("directory", new Error("before the press"));
	let settled = false;
	const ready = session.directoryRegistered(original).finally(() => settled = true);
	const result = Promise.allSettled([ready]);
	await session.readNow();
	assertEquals(retries, 1, "a directory that failed is asked for again");
	assertEquals(settled, false, "a failure from before the press says nothing about it");
	const reason = new Error("the directory did not answer");
	session.actions.registrationReported("directory", reason);
	const [ended] = await within(result, "the failed retry to end the wait");
	assert(ended.status === "rejected" && ended.reason === reason, "the wait ends with the retry's own reason");
	session.actions.registrationReported("directory");
	const connecting = Promise.allSettled([session.directoryRegistered(original)]);
	await session.readNow();
	assertEquals(retries, 1, "a directory still trying is not asked again");
	session.actions.registrationReported("directory", reason);
	const [first] = await within(connecting, "a first failure to end the wait");
	assert(first.status === "rejected" && first.reason === reason, "a wait that began before any failure ends too");
	await session.close();
});

Deno.test("a renewal denial wins over a command read on the same link", async () => {
	const clock = new FakeClock();
	const latest = snapshot();
	const first = linkedWorkspace("first", [], { snapshot: () => Promise.resolve(structuredClone(latest)) });
	const session = viewer(first.workspace, undefined, {}, true, clock);
	await session.start();
	clock.advance(30_000);
	const poll = deferred<typeof update>();
	first.polling(() => poll.promise);
	const abort = new AbortController();
	const pending = session.whenReady(() => true, "registration-unfinished", abort.signal);
	latest.revision = "2";
	await session.readNow();
	assertEquals(session.current?.revision, "2");
	poll.resolve({ ...update, source: { status: "paused" } });
	await until(() => session.freshness === "unavailable", "the denied poll to withdraw the workspace");
	assertEquals(session.current, null);
	abort.abort();
	await pending;
	await session.close();
});

Deno.test("closing a receiver interrupts a raced read without advancing the clock", async () => {
	const clock = new FakeClock();
	const observation = {
		confirmed: () => Promise.resolve(null),
		cancel: () => Promise.resolve(),
		free() {},
	};
	const session = viewer(
		{
			prepareObservation: () => Promise.resolve({ submit: () => Promise.resolve(observation), free() {} }),
		},
		undefined,
		{},
		true,
		clock,
	);
	const starting = Promise.allSettled([session.start()]);
	await until(() => clock.waiting === 1, "the first retry timer");
	await session.close();
	const [result] = await within(starting, "the interrupted registration");
	assert(result.status === "rejected" && LocalRefusal.is(result.reason, "session-closed"), "the viewer closed");
	assertEquals(clock.waiting, 0);
});

Deno.test("a quiet probe alone withdraws revoked access", async () => {
	const clock = new FakeClock();
	const first = linkedWorkspace("first", []);
	const session = viewer(first.workspace, undefined, {}, false, clock);
	await session.start();
	first.polling(() => Promise.resolve({ ...update, source: { status: "revoked" } }));
	session.link?.wake();
	await until(() => session.access.status === "revoked", "the probe to report revocation");
	assertEquals(session.current, null);
	assertEquals(session.freshness, "unavailable");
	await session.close();
});

Deno.test("a pause preserves a failed receiver's retry and fences its pending read", async () => {
	const active: typeof update = {
		...update,
		source: { status: "active", effective: { permissions: ["observeWorkspace"] } },
	};
	const first = { ...active, snapshot: snapshot() };
	const late = deferred<typeof first>();
	const parked = parkedReceive(active);
	let reads = 0;
	let receives = 0;
	const observation = {
		confirmed: () => ++reads === 2 ? late.promise : Promise.resolve(first),
		receive: () => ++receives === 1 ? Promise.reject(new Error("receive failed")) : parked.promise,
		poll: () => Promise.resolve({ ...active, source: { status: "paused" } }),
		cancel: parked.cancel,
		free() {},
	};
	const session = viewer(
		{ prepareObservation: () => Promise.resolve({ submit: () => Promise.resolve(observation), free() {} }) },
		undefined,
		{},
		false,
		new FakeClock(),
	);
	await session.start();
	await until(() => session.updatesFailure != null, "a failed receive");
	session.link?.wake();
	await until(() => session.access.status === "paused", "a pause reported by the probe");
	assertEquals(session.current, null);
	assertEquals([session.freshness, session.withdrawn], ["unavailable", false]);
	assert(session.updatesFailure != null, "the receiver still needs a retry");
	const pause = session.access;
	session.retryUpdates();
	await until(() => reads === 2, "the retry to read again");
	session.link?.wake();
	await until(() => session.access !== pause, "the second withdrawal");
	late.resolve(first);
	await until(() => receives === 2, "the receiver to resume after confirmation");
	assertEquals(reads, 3);
	assertEquals(session.freshness, "current");
	assertEquals(session.updatesFailure, null);
	await session.close();
});
