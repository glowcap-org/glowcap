// A room keeps a draft for each of its threads under the thread's own key. Its
// write names the thread, it is fenced on that draft alone, and retiring the
// room lets every one of them go.
import { assert, assertEquals } from "../../../../support/assert.ts";
import { failureSaid } from "../../../../../lib/text/failure.ts";
import { snapshot, viewer } from "../../../../support/viewer.ts";
import type { RoomIntent } from "../../../../../web/ui/session/model.ts";
import { draftKey } from "../../../../../web/ui/state/chat/convs.ts";

const WORD = "0123456789abcdef0123456789abcdef";
const THREAD = draftKey("room", WORD);

function threadRoom() {
	const room: RoomIntent = {
		kind: "room",
		id: "room",
		directory: "home",
		name: "garden",
		access: "entrance",
		seat: "seat",
		control: null,
		reconnect: "requested",
		standing: null,
		draft: "",
	};
	let current = snapshot();
	current.intent.conversations.push(room);
	const written: string[][] = [];
	const session = viewer({
		snapshot: () => Promise.resolve(current),
		prepareCommand: (_id: string, _rev: string, _cmd: string, args: string[]) => {
			written.push(args);
			return Promise.resolve({
				submit: () => Promise.resolve({ status: "committed" }),
				status: () => Promise.resolve("committed"),
				result: () => Promise.resolve(null),
				free() {},
			});
		},
	});
	const observe = async (change: Partial<RoomIntent>) => {
		const next = structuredClone(current);
		Object.assign(next.intent.conversations[0], change);
		next.revision = String(Number(current.revision) + 1);
		current = next;
		await session.readNow();
	};
	return { session, written, observe };
}

Deno.test("a room thread's draft is written with its thread and fenced on its own draft", async () => {
	const { session, written, observe } = threadRoom();
	try {
		await session.readNow();
		session.drafts.stage(THREAD, "in the thread");
		await session.drafts.flush(THREAD);
		assertEquals(written, [["room", "in the thread", WORD]]);
		await observe({ threadDrafts: [{ word: WORD, draft: "in the thread" }], draft: "the room's own" });
		assertEquals(session.drafts.reloadLoses, false);
		session.drafts.stage(THREAD, "more in the thread");
		await session.drafts.flush(THREAD);
		assertEquals(
			written.at(-1),
			["room", "more in the thread", WORD],
			"a change to the room's own draft refused the thread's",
		);
		session.drafts.stage(THREAD, "this tab's words");
		await observe({ threadDrafts: [{ word: WORD, draft: "another tab's words" }] });
		const [write] = await Promise.allSettled([session.drafts.flush(THREAD)]);
		assertEquals(write.status, "rejected");
		assertEquals(session.drafts.failure(THREAD)?.conflict, true);
		assertEquals(session.drafts.acceptSessionDraft(THREAD), "another tab's words");
	} finally {
		await session.close();
	}
});

// A room keeps a draft for as many threads as it can hold open. The draft
// past that stays in the tab, and the composer's notice says why and what
// frees a place, so pressing retry after it can succeed.
Deno.test("a thread draft the room has no place for stays in the tab and says what frees one", async () => {
	const detail = "a room keeps a draft for each thread it can hold open";
	const reason = `thread-drafts-full: ${detail}`;
	let full = true;
	const session = viewer({
		snapshot: () =>
			Promise.resolve((() => {
				const current = snapshot();
				current.intent.conversations.push({
					kind: "room",
					id: "room",
					directory: "home",
					name: "garden",
					access: "entrance",
					seat: "seat",
					control: null,
					reconnect: "requested",
					standing: null,
					draft: "",
				});
				return current;
			})()),
		prepareCommand: () =>
			Promise.resolve({
				submit: () =>
					Promise.resolve(
						full
							? {
								status: "refused",
								reason,
								failure: { status: -12, reason, code: "thread-drafts-full", detail },
							}
							: { status: "committed" },
					),
				status: () => Promise.resolve("committed"),
				result: () => Promise.resolve(null),
				free() {},
			}),
	});
	try {
		await session.readNow();
		session.drafts.stage(THREAD, "past the room's drafts");
		const [write] = await Promise.allSettled([session.drafts.flush(THREAD)]);
		assertEquals(write.status, "rejected");
		assertEquals(session.drafts.value(THREAD, ""), "past the room's drafts");
		assertEquals(session.drafts.reloadLoses, true);
		const failure = session.drafts.failure(THREAD);
		assertEquals([failure?.conflict, failure?.linkCaused], [false, false]);
		const said = failure?.text ?? "";
		assert(said.includes(failureSaid("thread-drafts-full")), said);
		full = false;
		await session.drafts.flush(THREAD);
		assertEquals(session.drafts.failure(THREAD), undefined);
	} finally {
		await session.close();
	}
});

Deno.test("retiring a room lets its threads' drafts go with its own", async () => {
	const { session } = threadRoom();
	try {
		await session.readNow();
		session.drafts.stage("room", "the room's own");
		session.drafts.stage(THREAD, "in the thread");
		session.drafts.retire("room");
		assertEquals([session.drafts.value("room", ""), session.drafts.value(THREAD, "")], ["", ""]);
	} finally {
		await session.close();
	}
});
