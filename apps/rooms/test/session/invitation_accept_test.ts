// Accepting a room invitation adds its own row. Neither an invitation nor a
// row names its room, and private rooms share names, so no held row, spent or
// healthy, takes another invitation's access.
import { assert, assertEquals } from "../assert.ts";
import { snapshot, viewer } from "../support/managed_viewer.ts";
import { linkedWorkspace } from "../support/managed_link.ts";
import type { RoomIntent, WorkspaceSnapshot } from "../../web/ui/session/managed/model.ts";
import "../support/match_media.ts";

/** A session whose workspace holds `current` and adopts each acquisition. */
async function accepting(current: WorkspaceSnapshot) {
	const session = viewer(
		linkedWorkspace("only", [], {
			snapshot: () => Promise.resolve(current),
			prepareAcquisition: (_revision: string, _imports: string, _releases: string, intent: string) =>
				Promise.resolve({
					submit: () => {
						current.intent = JSON.parse(intent);
						return Promise.resolve({ status: "committed" });
					},
					free() {},
				}),
		}).workspace,
	);
	await session.start();
	return session;
}

function invited(current: WorkspaceSnapshot, label: string, directory = "dir") {
	current.intent.invitations.push({
		id: "invitation",
		directory,
		label,
		from: "bob",
		authority: { role: "roomAccess", key: "new-access" },
		source: "new-source",
	});
}

function held(current: WorkspaceSnapshot, name: string): RoomIntent {
	const row: RoomIntent = {
		kind: "room",
		id: "garden-id",
		directory: "dir",
		name,
		source: "old-source",
		access: "old-access",
		accepted: "old-entry",
		control: null,
		reconnect: "manual",
		standing: null,
		draft: "kept",
	};
	current.intent.conversations.push(row);
	return structuredClone(row);
}

function rooms(current: WorkspaceSnapshot): RoomIntent[] {
	return current.intent.conversations.filter((row): row is RoomIntent => row.kind === "room");
}

for (
	const [what, label, directory] of [
		["the same name in the same directory", "Garden", "dir"],
		["the same name in another directory", "garden", "other-dir"],
		["another name", "orchard", "dir"],
	] as const
) {
	Deno.test(`an invitation to ${what} adds its own row and leaves the held one`, async () => {
		const current = snapshot();
		const before = held(current, "garden");
		invited(current, label, directory);
		const session = await accepting(current);
		try {
			await session.actions.acceptInvitation("invitation");
		} finally {
			await session.close();
		}
		const [kept, added, ...more] = rooms(current);
		assertEquals(more, []);
		assertEquals(kept, before, "the held row is untouched");
		assert(added != null && added.access === "new-access" && added.source === "new-source", "the room is added");
		assertEquals([added.name, added.directory], [label, directory]);
		assertEquals(added.reconnect, "requested");
		assertEquals(current.intent.invitations, []);
		assertEquals(current.intent.active, added.id);
	});
}
