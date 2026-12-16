// A mark recognizes exactly the words it gave back, and goes with its draft:
// when the session's drafts are first read without its conversation or its
// words, and when its draft is let go. Another workspace's marks stay until
// that workspace is deleted.
import { assertEquals } from "../../assert.ts";
import { snapshot, viewer } from "../../support/managed_viewer.ts";
import { given, memoryMarks } from "../../support/restore_marks.ts";
import { restoredMarksOf, RestoreMarks } from "../../../web/ui/session/managed/restore_marks.ts";
import { draftKey } from "../../../web/ui/store/convs.ts";
import { forgetWorkspaceMarks, tabIdentity } from "../../../web/ui/workspace_choice.ts";

const thread = draftKey("dm", "e".repeat(32));
const OTHER = "another-workspace";

/** Every mark this browser's storage holds for the workspace `workspace`, this
 * tab's unless named, by draft. */
function stored(workspace = tabIdentity()): string[] {
	const prefix = restoredMarksOf(workspace);
	return Object.keys(localStorage).filter((key) => key.startsWith(prefix)).map((key) => key.slice(prefix.length))
		.sort();
}

function forgetMarks(): void {
	for (const key of Object.keys(localStorage)) {
		if (key.startsWith("rooms.restored-draft.")) localStorage.removeItem(key);
	}
}

Deno.test("a mark tells apart words whose 32-bit digests are the same", () => {
	const marks = memoryMarks();
	marks.add("dm", given("send", "declinate"));
	assertEquals([marks.exact("dm", "declinate"), marks.exact("dm", "macallums")], [true, false]);
});

Deno.test("marks whose draft is gone or moved on go on the first read of the session's drafts", async () => {
	forgetMarks();
	const before = new RestoreMarks(tabIdentity());
	before.add("dm", given("send", "the words"));
	before.add("gone", given("send", "the words"));
	before.add("moved", given("send", "the words"));
	before.stop();
	const other = new RestoreMarks(OTHER);
	other.add("gone", given("send", "the words"));
	other.stop();
	const accepted = snapshot();
	for (const [id, draft] of [["dm", "the words"], ["moved", "other words"]]) {
		accepted.intent.conversations.push({
			kind: "direct",
			id,
			directory: "dir",
			peer: "bo",
			access: null,
			closed: false,
			draft,
		});
	}
	const session = viewer({ snapshot: () => Promise.resolve(accepted) });
	try {
		await session.readNow();
		session.drafts.value("dm", "the words");
		assertEquals(stored(), ["dm"]);
		assertEquals(stored(OTHER), ["gone"], "another workspace's marks stay through this one's sweep");
		session.drafts.marks.add(thread, given("reply", "a reply"));
		session.drafts.retire("dm");
		assertEquals(stored(), [], "a draft let go takes its marks, its threads' among them");
		assertEquals(forgetWorkspaceMarks(OTHER), null);
		assertEquals(stored(OTHER), [], "a deleted workspace takes its marks");
	} finally {
		forgetMarks();
		await session.close();
	}
});
