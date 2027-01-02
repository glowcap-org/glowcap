// A staged draft follows the same room across membership and entrance changes.
import { assertEquals } from "../../../../support/assert.ts";
import { deferred, snapshot, viewer } from "../../../../support/viewer.ts";
import { until } from "../../../../support/wait.ts";
import type { ActivityRead, ObservationView, RoomIntent } from "../../../../../web/ui/session/model.ts";

function stagedDraft(entrance: Partial<RoomIntent>) {
	const before = snapshot();
	const room: RoomIntent = {
		kind: "room",
		id: "room",
		directory: "home",
		name: "garden",
		source: "original source",
		access: "original entrance",
		publication: "original publication",
		seat: "original seat",
		control: null,
		reconnect: "requested",
		standing: null,
		draft: "",
		...entrance,
	};
	before.intent.conversations.push(room, { ...room, id: "other" });
	let current = before;
	const written: string[] = [];
	const update: ObservationView = {
		cursor: new Uint8Array(56),
		source: { status: "active", effective: { permissions: ["observeWorkspace"] } },
		changed: true,
		resync: false,
	};
	let news = deferred<ObservationView>();
	const idle = deferred<ActivityRead>();
	const session = viewer({
		prepareObservation: () =>
			Promise.resolve({
				submit: () =>
					Promise.resolve({
						confirmed: () => Promise.resolve({ ...update, snapshot: current }),
						receive: () => news.promise,
						cancel: () => Promise.resolve(news.resolve(update)),
						free() {},
					}),
				free() {},
			}),
		activityReader: () =>
			Promise.resolve({
				read: () => idle.promise,
				cancel: () => Promise.resolve(idle.resolve({ cursor: "1", head: "1" })),
				free() {},
			}),
		snapshot: () => Promise.resolve(current),
		prepareCommand: (_id: string, _rev: string, _cmd: string, args: string[]) => {
			written.push(args[1]);
			return Promise.resolve({
				submit: () => Promise.resolve({ status: "committed" }),
				status: () => Promise.resolve("committed"),
				result: () => Promise.resolve(null),
				free() {},
			});
		},
	});
	const stage = async () => {
		await session.readNow();
		session.drafts.stage("room", "words held by this tab");
	};
	const change = (fields: Partial<RoomIntent>) => {
		const next = structuredClone(current);
		Object.assign(next.intent.conversations[0], fields);
		next.revision = String(Number(current.revision) + 1);
		current = next;
	};
	const observe = async (fields: Partial<RoomIntent>) => {
		change(fields);
		await session.readNow();
	};
	/** The change arrives on the started session's own observation. */
	const push = async (fields: Partial<RoomIntent>) => {
		change(fields);
		const told = news;
		news = deferred();
		told.resolve(update);
		await until(() => session.current === current, "the observed change");
	};
	const check = async (same: boolean) => {
		const [write] = await Promise.allSettled([session.drafts.flush("room")]);
		assertEquals(write.status, same ? "fulfilled" : "rejected");
		assertEquals(written, same ? ["words held by this tab"] : []);
		await session.close();
	};
	return { stage, observe, push, check, session, written };
}

for (const changed of ["seat", "source", "access", "publication", "name", "directory"] as const) {
	Deno.test(`a room draft follows a rejoin only to its original destination: changed ${changed}`, async () => {
		const draft = stagedDraft({});
		await draft.stage();
		await draft.observe({ seat: "new seat", [changed]: "replacement" });
		await draft.check(changed === "seat");
	});
}

for (const move of ["linked", "linked then rejoined", "both at once", "retargeted", "competing edit"] as const) {
	Deno.test(`a staged public room draft follows an observed link acquisition: ${move}`, async () => {
		const draft = stagedDraft({ access: null, publicEntry: { access: "public directory" } });
		await draft.stage();
		await draft.observe({
			access: "new room link",
			publicEntry: undefined,
			...(move === "both at once" ? { seat: "new seat" } : {}),
			...(move === "retargeted" ? { publication: undefined } : {}),
			...(move === "competing edit" ? { draft: "another tab's words" } : {}),
		});
		if (move === "linked then rejoined") await draft.observe({ seat: "new seat" });
		await draft.check(move === "linked" || move === "linked then rejoined");
	});
}

for (const cleared of [true, false]) {
	const outcome = cleared ? "takes the place of the cleared one" : "stays here once other words replace it";
	Deno.test(`a draft typed over one another tab was sending ${outcome}`, async () => {
		const draft = stagedDraft({ draft: "the line another tab is sending" });
		await draft.stage();
		await draft.observe({ draft: cleared ? "" : "another tab's next words" });
		await draft.check(cleared);
	});
}

for (const read of ["a read", "the observation"] as const) {
	Deno.test(`a conflict ends once the other tab's draft clears, seen by ${read}`, async () => {
		const { stage, observe, push, session, written } = stagedDraft({ draft: "what both tabs showed" });
		const see = read === "a read" ? observe : push;
		if (read === "the observation") await session.start();
		await stage();
		await see({ draft: "another tab's words" });
		const [write] = await Promise.allSettled([session.drafts.flush("room")]);
		assertEquals(write.status, "rejected");
		await see({ draft: "another tab's words, continued" });
		assertEquals(session.drafts.failure("room")?.conflict, true);
		await see({ draft: "" });
		assertEquals(session.drafts.failure("room"), undefined);
		// An idle tab must not hand its words to the tab that just sent.
		assertEquals(written, []);
		assertEquals(session.drafts.value("room", ""), "words held by this tab");
		assertEquals(session.reloadLoses, true);
		await session.drafts.flush("room");
		assertEquals(written, ["words held by this tab"]);
		await session.close();
	});
}

Deno.test("a tab whose held words match the session's draft follows that draft again", async () => {
	const { stage, observe, session, written } = stagedDraft({});
	await stage();
	await observe({ draft: "another tab's words" });
	await Promise.allSettled([session.drafts.flush("room")]);
	await observe({ draft: "words held by this tab" });
	assertEquals(session.drafts.failure("room"), undefined);
	assertEquals(session.reloadLoses, false);
	await observe({ draft: "another tab's next words" });
	assertEquals(session.drafts.shown("room"), "another tab's next words");
	assertEquals(written, []);
	await session.close();
});

Deno.test("a draft cleared while a write is being refused leaves no conflict behind", async () => {
	for (let steps = 0; steps < 40; steps++) {
		const { stage, observe, session } = stagedDraft({});
		await stage();
		await observe({ draft: "another tab's words" });
		const write = Promise.allSettled([session.drafts.flush("room")]);
		for (let step = 0; step < steps; step++) await Promise.resolve();
		await observe({ draft: "" });
		await write;
		assertEquals(session.drafts.failure("room")?.conflict ?? false, false, `cleared after ${steps} steps`);
		await session.close();
	}
});

Deno.test("a new entrance alone cannot move a staged draft to another linked room", async () => {
	const draft = stagedDraft({});
	await draft.stage();
	await draft.observe({ access: "replacement entrance" });
	await draft.check(false);
});

Deno.test("adopting the draft of a retargeted room keeps other drafts and writes nothing", async () => {
	const { stage, observe, session, written } = stagedDraft({});
	await stage();
	session.drafts.stage("other", "another local draft");
	await observe({ access: "replacement entrance", draft: "session words" });
	const [write] = await Promise.allSettled([session.drafts.flush("room")]);
	assertEquals(write.status, "rejected");
	assertEquals(session.drafts.failure("room")?.conflict, true);
	assertEquals(session.drafts.value("room", "session words"), "words held by this tab");
	assertEquals(session.drafts.acceptSessionDraft("other"), undefined);
	assertEquals(session.drafts.acceptSessionDraft("room"), "session words");
	assertEquals(session.drafts.value("room", "session words"), "session words");
	assertEquals(session.drafts.value("other", ""), "another local draft");
	assertEquals(written, []);
	session.drafts.stage("room", "fresh words for the new room");
	await session.drafts.flush("room");
	assertEquals(written, ["fresh words for the new room"]);
	await session.close();
});
