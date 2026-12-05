// A kept bot row commits through the workspace's acquisition path: a conflict
// prepares it again from the newer workspace, a refusal stops at once, and a
// row already in place commits nothing.
import { assert, assertEquals } from "../assert.ts";
import { fakeHandle } from "../support/managed_link.ts";
import type { RoomsManagedAcquisition, RoomsManagedWorkspace } from "../../../../zig-out/wasm/rooms/rooms_browser.js";
import { AcquisitionConflict, MAX_CONFLICT_REPREPARATIONS } from "../../web/ui/session/managed/acquisition.ts";
import { forgetBot, saveBot } from "../../web/ui/session/managed/bots.ts";
import type { ManagedRoomsSession } from "../../web/ui/session/managed/session.ts";

/** What `work` rejected with, failing a test whose work resolved. */
async function rejection(work: Promise<void>): Promise<unknown> {
	try {
		await work;
	} catch (error) {
		return error;
	}
	throw new Error("the work resolved");
}

/** A workspace whose acquisitions answer `outcomes` in turn, logging each
 * prepare with its arguments and each free. */
function workspaceAnswering(outcomes: (object | null)[]) {
	const log: unknown[][] = [];
	const acquisition = (args: unknown[]) => {
		log.push(["prepare", ...args]);
		const outcome = outcomes.shift();
		if (outcome === undefined) throw new Error("prepared past the scripted outcomes");
		if (outcome === null) return Promise.resolve(null);
		return Promise.resolve(fakeHandle<RoomsManagedAcquisition>({
			submit: () => Promise.resolve(outcome),
			free: () => log.push(["free"]),
		}));
	};
	const workspace = fakeHandle<RoomsManagedWorkspace>({
		prepareSaveBot: (link: string) => acquisition([link]),
		prepareForgetBot: (id: string) => acquisition([id]),
	});
	const session = fakeHandle<Pick<ManagedRoomsSession, "request">>({
		request: <T>(call: (held: RoomsManagedWorkspace) => Promise<T>) => call(workspace),
	});
	return { session, log };
}

Deno.test("a save that meets a conflict prepares the same link again and commits", async () => {
	const { session, log } = workspaceAnswering([{ status: "conflict" }, { status: "committed" }]);
	await saveBot(session, "ocapn://bot");
	assertEquals(log, [["prepare", "ocapn://bot"], ["free"], ["prepare", "ocapn://bot"], ["free"]]);
});

Deno.test("a link the workspace already keeps saves without submitting", async () => {
	const { session, log } = workspaceAnswering([null]);
	await saveBot(session, "ocapn://bot");
	assertEquals(log, [["prepare", "ocapn://bot"]]);
});

Deno.test("a row already gone forgets without submitting", async () => {
	const { session, log } = workspaceAnswering([null]);
	await forgetBot(session, "scout");
	assertEquals(log, [["prepare", "scout"]]);
});

Deno.test("a refused save stops at once and frees what it prepared", async () => {
	const { session, log } = workspaceAnswering([{ status: "refused", reason: "no bot answers this link" }]);
	assert(
		!(await rejection(saveBot(session, "ocapn://gone")) instanceof AcquisitionConflict),
		"a refusal is no conflict",
	);
	assertEquals(log.map(([kind]) => kind), ["prepare", "free"]);
});

Deno.test("conflicts past the bound report the conflict", async () => {
	const conflicts = Array.from({ length: MAX_CONFLICT_REPREPARATIONS }, () => ({ status: "conflict" }));
	const { session, log } = workspaceAnswering(conflicts);
	assert(await rejection(forgetBot(session, "scout")) instanceof AcquisitionConflict, "the conflict is reported");
	assertEquals(log.filter(([kind]) => kind === "prepare").length, MAX_CONFLICT_REPREPARATIONS);
});
