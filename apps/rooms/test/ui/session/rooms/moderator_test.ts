// The moderator link a room's manager issues: the room it names, what its
// receipt changes, and a manager replaced before it was admitted.
import { assert, assertEquals } from "../../../support/assert.ts";
import { fixture } from "../../../support/session_acts.ts";
import { viewer } from "../../../support/viewer.ts";
import { completeResult } from "../../../../web/ui/session/changes/completion.ts";
import { type SessionOperation } from "../../../../web/ui/session/changes/operation.ts";
import { ResultRecipe } from "../../../../web/ui/session/changes/result_recipe.ts";
import type { SessionHistory } from "../../../../web/ui/session/lines/history.ts";
const { createSessionActs } = await import("../../../../web/ui/session/create_session_acts.ts");
const { presentationFiles } = await import("../../../../web/ui/session/lines/files.ts");
const state = await import("../../../../web/ui/state/all.ts");

Deno.test("managed moderator issuance selects the exact room through its command owner", async () => {
	const f = fixture();
	try {
		f.current.intent.conversations.push({
			kind: "room",
			id: "selected-room",
			directory: f.id,
			name: "garden",
			access: "room-access",
			source: "initiating-source",
			control: "room-manager",
			reconnect: "requested",
			standing: null,
			draft: "",
		});
		const room = state.ensureRoom(f.tab.store, f.id, "garden", { persistId: "selected-room" });
		assertEquals(await f.acts.stewardRoom(room.key), "");
		assertEquals(f.calls, [["issueRoomModerator", ["selected-room"]]]);
		assertEquals(f.current.intent.conversations[0], {
			kind: "room",
			id: "selected-room",
			directory: f.id,
			name: "garden",
			access: "room-access",
			source: "initiating-source",
			control: "room-manager",
			reconnect: "requested",
			standing: null,
			draft: "",
		});
	} finally {
		f.close();
	}
});
Deno.test("managed moderator result adopts its exact occurrence without changing room entrance", async () => {
	const f = fixture();
	const accepted = f.current;
	accepted.intent.conversations.push({
		kind: "room",
		id: "selected-room",
		directory: f.id,
		name: "garden",
		access: "room-access",
		source: "initiating-source",
		control: "room-manager",
		moderator: "room-access",
		reconnect: "requested",
		standing: null,
		draft: "",
	});
	const session = viewer({ snapshot: () => Promise.resolve(accepted) });
	let acquisitions = 0;
	const operation = {
		complete: (work: (recipe: ResultRecipe) => Promise<unknown>) => work(new ResultRecipe()),
		request: {
			originalIntent: () => ["issuance", 1, "issueRoomModerator", ["selected-room"]],
			adopted: () => Promise.resolve(false),
		},
		result: () => Promise.resolve({ moderator: "receipt-moderator" }),
		acquire: (next, mappings, releases) => {
			acquisitions++;
			const room = next.intent.conversations[0];
			assert(room.kind === "room", "The original room remains selected");
			assert(room.moderator !== "room-access", "The receipt supplies a new exact occurrence");
			assertEquals(room.access, "room-access");
			assertEquals(room.source, "initiating-source");
			assertEquals(room.control, "room-manager");
			assertEquals(mappings, [{
				result: { role: "roomAccess", key: "receipt-moderator" },
				destination: { role: "roomAccess", key: room.moderator },
			}]);
			assertEquals(releases, [], "Custody retirement preserves an entrance that aliases the old moderator");
			accepted.intent = next.intent;
			return Promise.resolve();
		},
	} as SessionOperation;
	try {
		await completeResult(session, operation);
		assertEquals(acquisitions, 1);
	} finally {
		await session.close();
		f.close();
	}
});
for (const replaced of [false, true]) {
	Deno.test(`moderator admission conflict preserves exact manager, replaced=${replaced}`, async () => {
		const f = fixture();
		const selected = {
			kind: "room" as const,
			id: "selected",
			directory: f.id,
			name: "garden",
			source: "source",
			access: "entry",
			control: "manager",
			reconnect: "manual" as const,
			standing: null,
			draft: "",
		};
		f.current.intent.conversations.push(selected);
		const room = state.ensureRoom(f.tab.store, f.id, "garden", { persistId: selected.id });
		let attempts = 0;
		let completed = 0;
		const session = viewer({
			snapshot: () => Promise.resolve(f.current),
			prepareCommand: () =>
				Promise.resolve({
					submit: () => {
						if (++attempts === 1) {
							f.current.revision = "2";
							f.current.intent.standing = "away";
							if (replaced) selected.control = "another-manager";
							return Promise.resolve({ status: "conflict" });
						}
						return Promise.resolve({ status: "pending" });
					},
					status: () => Promise.resolve("committed"),
					free() {},
				}),
		});
		await session.readNow();
		session.completeResult = () => {
			completed++;
			return Promise.resolve();
		};
		const files = presentationFiles(f.tab.store);
		f.tab.store.set({ server: { base: "https://rooms.test/", chosen: false, directory: f.route } });
		const acts = createSessionActs(
			f.tab,
			{ setTheme() {}, showRoster() {}, aboutConversation() {}, aboutDirectory() {}, reachFor() {} },
			session,
			files,
			{ refresh: () => Promise.resolve() } as unknown as SessionHistory,
		);
		try {
			const refusal = await acts.stewardRoom(room.key);
			assertEquals(refusal === "", !replaced);
			assertEquals(completed, replaced ? 0 : 1);
			assertEquals(attempts, replaced ? 1 : 2);
		} finally {
			files.close();
			await session.close();
			f.close();
		}
	});
}
