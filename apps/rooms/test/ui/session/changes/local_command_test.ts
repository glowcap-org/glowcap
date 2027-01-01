// A local command's whole answer arrives with its commit: its result is null
// and it retains nothing. The page then asks the session nothing more about
// its receipt, which the session may already have let go to make room.
import { assertEquals } from "../../../support/assert.ts";
import { snapshot, viewer } from "../../../support/viewer.ts";
import { closed, fakeHandle, linkedWorkspace, oneLink, relinking } from "../../../support/attached_link.ts";
import { initializeApplication } from "../../../support/application.ts";
import type { RoomsManagedRecoveredEffect } from "../../../../../../zig-out/wasm/rooms/rooms_browser.js";
import { completeResult } from "../../../../web/ui/session/changes/completion.ts";
import { restoreEffects } from "../../../../web/ui/session/changes/recovery.ts";

await initializeApplication();

/** Reads of a receipt the session no longer holds. Each one is refused as
 * the session refuses it, and `reads` names the verb it would send. */
function evicted(reads: string[]) {
	const refuse = (verb: string) => () => {
		reads.push(verb);
		return Promise.reject(new Error("glowcap error -12: ApplicationRefused: unknown effect"));
	};
	return {
		status: refuse("effect-status"),
		result: refuse("effect-result"),
		adopted: refuse("effect-adopted"),
		receive: refuse("effect-reader"),
	};
}

function workspace() {
	const current = snapshot();
	current.intent.directories.push({
		id: "dir",
		access: "access",
		nick: "ada",
		nickAllocation: "exact",
		home: true,
		standing: null,
	});
	return current;
}

Deno.test("a local command committed at admission completes with null and reads no receipt", async () => {
	const reads: string[] = [];
	let freed = 0;
	const session = viewer({
		snapshot: () => Promise.resolve(workspace()),
		prepareCommand: (id: string, revision: string, name: string, args: string[]) =>
			Promise.resolve({
				local: true,
				originalIntent: () => [id, Number(revision), name, args],
				submit: () => Promise.resolve({ status: "committed" }),
				...evicted(reads),
				free() {
					freed++;
				},
			}),
	});
	try {
		await session.readNow();
		assertEquals(await session.requests.run("setDirectoryStanding", ["dir", "away"]), null);
		assertEquals(reads, []);
		assertEquals(session.pending, []);
		assertEquals(freed, 1);
	} finally {
		await session.close();
	}
});

Deno.test("a local command admitted pending reads its status until committed, and nothing after", async () => {
	const reads: string[] = [];
	const refused = evicted(reads);
	let statuses = 0;
	const session = viewer({
		snapshot: () => Promise.resolve(workspace()),
		prepareCommand: (id: string, revision: string, name: string, args: string[]) =>
			Promise.resolve({
				local: true,
				originalIntent: () => [id, Number(revision), name, args],
				submit: () => Promise.resolve({ status: "pending" }),
				...refused,
				// The session answers the first status, then lets the receipt go.
				status: () => ++statuses === 1 ? Promise.resolve("committed") : refused.status(),
				free() {},
			}),
	});
	try {
		await session.readNow();
		assertEquals(await session.requests.run("chooseHistoryRetention", ["false"]), null);
		assertEquals([statuses, reads], [1, []]);
		assertEquals(session.pending, []);
	} finally {
		await session.close();
	}
});

Deno.test("a local command committed before its link dropped completes over the next link and looks up no receipt", async () => {
	const reads: string[] = [];
	let committed = false;
	const first = linkedWorkspace("first", [], {
		snapshot: () => committed ? Promise.reject(closed()) : Promise.resolve(workspace()),
		prepareCommand: (id: string, revision: string, name: string, args: string[]) =>
			Promise.resolve({
				local: true,
				originalIntent: () => [id, Number(revision), name, args],
				submit: () => {
					committed = true;
					return Promise.resolve({ status: "committed" });
				},
				...evicted(reads),
				free() {},
			}),
	});
	// The session let the receipt go, so a lookup over the new link finds none.
	const second = linkedWorkspace("second", [], {
		snapshot: () => Promise.resolve(workspace()),
		recoverEffect: () => {
			reads.push("recover-effect");
			return Promise.resolve(null);
		},
	});
	const { session } = relinking(first.workspace, second.workspace);
	await session.start();
	try {
		assertEquals(await session.requests.run("setDirectoryStanding", ["dir", "away"]), null);
		assertEquals(reads, []);
		assertEquals(session.pending, []);
	} finally {
		first.lose();
		await session.close();
	}
});

Deno.test("startup completes a listed committed local receipt with null and reads nothing of it", async () => {
	const reads: string[] = [];
	const reported: unknown[] = [];
	const completed: unknown[] = [];
	const session = viewer({ snapshot: () => Promise.resolve(workspace()) });
	try {
		const finished = await restoreEffects({
			port: oneLink({
				effects: () =>
					Promise.resolve([{ operation: "draft", status: "committed", resumable: false, released: false }]),
				recoverEffect: () =>
					Promise.resolve(fakeHandle<RoomsManagedRecoveredEffect>({
						local: true,
						originalIntent: () => ["draft", 1, "setDraft", ["room", "text"]],
						...evicted(reads),
						free() {},
					})),
			}),
			known: () => false,
			retain: () => {},
			finish: (operation) => operation.finish(),
			complete: async (operation) => {
				completed.push(await completeResult(session, operation));
				operation.finish();
			},
			report: (error) => reported.push(error),
		});
		assertEquals(finished, true);
		assertEquals([completed, reads, reported], [[null], [], []]);
	} finally {
		await session.close();
	}
});
