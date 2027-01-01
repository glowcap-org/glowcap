// Which saved workspaces the chooser offers to delete, and what a delete
// forgets once the workspace's data is gone.
/// <reference lib="dom" />
import "../../../support/match_media.ts";
import { assert, assertEquals } from "../../../support/assert.ts";
import { savedWorkspaceOptions } from "../../../../lib/text/saved_workspaces.ts";
import {
	lastWorkspace,
	openingWorkspace,
	workspaceDeletionPending,
} from "../../../../web/ui/session/workspace/workspace_choice.ts";
import { forgetWorkspaceMarks, markWorkspaceDeletion } from "../../../../web/ui/session/workspace/workspace_marks.ts";

const HERE = "aaaaaaaa-here";
const ELSEWHERE = "bbbbbbbb-elsewhere";
const FREE = "cccccccc-free";
const LAST = "dddddddd-last";

Deno.test("only a workspace no tab holds offers a delete, this tab's own included", () => {
	const options = savedWorkspaceOptions([HERE, ELSEWHERE, FREE, LAST], LAST, HERE, new Set([HERE, ELSEWHERE]));
	assertEquals(options.filter(({ deletable }) => deletable).map(({ id }) => id).sort(), [FREE, LAST]);
});

Deno.test("setup keeps a pending delete separate from the workspace it opens", () => {
	try {
		const pin = "rooms.managed-tab";
		sessionStorage.setItem(pin, FREE);
		localStorage.setItem(`rooms.workspace-choice.${FREE}`, "yes");
		assertEquals(markWorkspaceDeletion(FREE), null);
		for (const selection of ["saved", "local"] as const) {
			let refused = false;
			try {
				openingWorkspace(selection);
			} catch {
				refused = true;
			}
			assert(refused, `opening a workspace pending deletion was allowed in ${selection} mode`);
		}
		localStorage.removeItem(`rooms.workspace-choice.${FREE}`);
		let retainedTarget = false;
		try {
			openingWorkspace("local", FREE);
		} catch {
			retainedTarget = true;
		}
		assert(retainedTarget, "the setup action silently changed its recovery target");
		sessionStorage.removeItem(pin);
		const fresh = openingWorkspace("local");
		assertEquals(fresh.mode, "new");
		assertEquals(fresh.id === FREE, false);
		assertEquals(sessionStorage.getItem(pin), fresh.id);
		assertEquals(openingWorkspace("saved"), { ...fresh, mode: "existing" });
		assertEquals(workspaceDeletionPending(FREE), true);
	} finally {
		forgetWorkspaceMarks(FREE);
		sessionStorage.removeItem("rooms.managed-tab");
	}
});

Deno.test("a delete retires its last-opened hint without writing the shared hint", () => {
	const marks = {
		[`rooms.workspace-choice.${FREE}`]: "yes",
		[`rooms.workspace-choice.${LAST}`]: "yes",
		"rooms.last-workspace": FREE,
	};
	try {
		for (const [key, value] of Object.entries(marks)) localStorage.setItem(key, value);
		sessionStorage.setItem("rooms.managed-tab", FREE);
		assertEquals(forgetWorkspaceMarks(FREE), null);
		assertEquals(localStorage.getItem(`rooms.workspace-choice.${FREE}`), null);
		assertEquals(localStorage.getItem("rooms.last-workspace"), FREE);
		assertEquals(lastWorkspace(), null);
		assertEquals(sessionStorage.getItem("rooms.managed-tab"), null);
		assertEquals(localStorage.getItem(`rooms.workspace-choice.${LAST}`), "yes", "another workspace keeps its mark");
	} finally {
		for (const key of Object.keys(marks)) localStorage.removeItem(key);
		sessionStorage.removeItem("rooms.managed-tab");
	}
});
