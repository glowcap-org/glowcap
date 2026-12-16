// Words the page put back into a draft for a send it could not confirm leave
// the message box when the room's copy of that send arrives, after a reload
// too, and only while the draft still says them.
import { assert, assertEquals } from "../../assert.ts";
import { snapshot, viewer } from "../../support/managed_viewer.ts";
import { fakeHandle } from "../../support/managed_link.ts";
import type { ManagedOperation } from "../../../web/ui/session/managed/operation.ts";
import { given } from "../../support/restore_marks.ts";
import { restoredMarksOf } from "../../../web/ui/session/managed/restore_marks.ts";
import { tabIdentity } from "../../../web/ui/workspace_choice.ts";

/** Where this tab's workspace keeps the marks of the draft "dm". */
const DM_MARKS = `${restoredMarksOf(tabIdentity())}dm`;

/** A session whose draft for the conversation "dm" holds `draft`, with the
 * drafts it writes. */
async function holding(draft: string) {
	const accepted = snapshot();
	accepted.intent.conversations.push({
		kind: "direct",
		id: "dm",
		directory: "dir",
		peer: "bo",
		access: null,
		closed: false,
		draft,
	});
	const session = viewer({ snapshot: () => Promise.resolve(accepted) });
	await session.readNow();
	const written: string[] = [];
	session.command = (_name, args = []) => {
		written.push(args[1]);
		return Promise.resolve(fakeHandle<ManagedOperation>({ result: () => Promise.resolve(null) }));
	};
	session.finish = () => {};
	return { session, written };
}

/** Let go of every mark a test left in this browser's storage, which outlives
 * the test. */
function forgetMarks(): void {
	for (const key of Object.keys(localStorage)) {
		if (key.startsWith("rooms.restored-draft.")) localStorage.removeItem(key);
	}
}

for (const typed of [false, true]) {
	Deno.test(
		`words put back for a send ${typed ? "and changed since stay" : "clear"} when its copy arrives after a reload`,
		async () => {
			forgetMarks();
			const before = await holding("the words");
			before.session.drafts.restored("dm", given("send", "the words"));
			await before.session.close();
			// The reloaded page holds what the session kept, and no trace of the send.
			const { session, written } = await holding(typed ? "the words, changed" : "the words");
			try {
				assertEquals(session.drafts.copyArrived("other", "send"), null, "another conversation's copy");
				assertEquals(session.drafts.copyArrived("dm", "another send"), null, "another send's copy");
				assertEquals(session.drafts.copyArrived("dm", "send"), typed ? null : "");
				assertEquals(session.drafts.value("dm", "kept"), typed ? "kept" : "");
				await session.drafts.flush("dm");
				assertEquals(written, typed ? [] : [""], "the session keeps the emptied draft");
				assertEquals(session.drafts.copyArrived("dm", "send"), null, "the copy clears a draft once");
			} finally {
				forgetMarks();
				await session.close();
			}
		},
	);
}

Deno.test("the mark of words put back is shared with every tab and goes when its draft moves on", async () => {
	forgetMarks();
	const { session } = await holding("the words");
	try {
		session.drafts.restored("dm", given("send", "the words"));
		assert(localStorage.getItem(DM_MARKS) != null, "every tab of the browser sees the mark");
		assert(!localStorage.getItem(DM_MARKS)?.includes("the words"), "the mark keeps no words");
		session.drafts.stage("dm", "the words, then more");
		assertEquals(localStorage.getItem(DM_MARKS), null, "a draft that moved on lets the mark go");
	} finally {
		forgetMarks();
		await session.close();
	}
});

Deno.test("a copy that finds no draft to empty keeps the mark for the page that holds it", async () => {
	forgetMarks();
	const tab = await holding("the words");
	try {
		tab.session.drafts.restored("dm", given("send", "the words"));
		const mark = localStorage.getItem(DM_MARKS);
		// A page whose session has not listed the conversation yet.
		const early = viewer({ snapshot: () => Promise.resolve(snapshot()) });
		await early.readNow();
		assertEquals(early.drafts.copyArrived("dm", "send"), null);
		await early.close();
		assertEquals(localStorage.getItem(DM_MARKS), mark, "the mark stays");
		// A second tab whose draft holds the words empties it too.
		const second = await holding("the words");
		try {
			assertEquals(second.session.drafts.copyArrived("dm", "send"), "");
			assertEquals(localStorage.getItem(DM_MARKS), null, "the mark goes with the words");
		} finally {
			await second.session.close();
		}
	} finally {
		forgetMarks();
		await tab.session.close();
	}
});
