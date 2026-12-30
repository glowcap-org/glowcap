// Room use, control and receipt occurrences stay in separately typed fields.
import { conversationById } from "./conversation_lookup.ts";
import { invariant } from "../../../../lib/invariant.ts";
import type { RoomsPageContext } from "../../page.ts";
import type { ManagedRoomsSession } from "./session.ts";
import type { RoomsRoomController } from "../../controller/session.ts";
import * as store from "../../store.ts";
import { joinJoinRoom, nameToJoin, nameToPost } from "../../../../lib/text/join.ts";
import { joinStop } from "../../conversation.ts";
import { dirId } from "../../directory.ts";
import { roomCalled } from "../../text.ts";
import { named } from "./naming.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import { outcome } from "./outcome.ts";
import { coordinate, fieldKey, type RoomIntent, type WorkspaceSnapshot } from "./model.ts";
import type { BridgeForm } from "../../../../lib/bridge/form.ts";
import { ResultRecipe } from "./result_recipe.ts";
import { setRoomMentions } from "./mentions.ts";
import { listedRoom, takePart } from "./named_room.ts";

export function managedRoomActions(page: RoomsPageContext, session: ManagedRoomsSession): RoomsRoomController {
	const projection = page.projection;
	const held = (snapshot: WorkspaceSnapshot | null, id: string | undefined): RoomIntent => {
		const row = conversationById(snapshot, id);
		if (row?.kind !== "room") throw new LocalRefusal("room-gone");
		return row;
	};
	const room = (key: string) => {
		const view = store.getConv(projection, key);
		return held(session.current, view?.type === "room" ? view.persistId : undefined);
	};
	async function role(key: string, property: "moderator" | "control", uri: string): Promise<void> {
		const selected = room(key);
		const snapshot = await session.candidateBeforeSending();
		const row = held(snapshot, selected.id);
		const access = fieldKey();
		row[property] = access;
		const kind = property === "moderator" ? "roomAccess" : "roomControl";
		await session.actions.replace(snapshot, [], [{ coordinate: { role: kind, key: access }, uri }]);
	}
	async function drop(key: string, property: "moderator" | "control", expected: string): Promise<void> {
		const selected = room(key);
		if (selected[property] !== expected) {
			throw new LocalRefusal("room-authority-changed");
		}
		const snapshot = await session.candidateBeforeSending();
		const row = held(snapshot, selected.id);
		if (property === "moderator") delete row.moderator;
		else row.control = null;
		await session.actions.replace(snapshot);
	}
	/** Enter `selected` through its directory's one open listing of its name,
	 * in place of the entrance its row holds. */
	async function rejoinByName(selected: RoomIntent): Promise<void> {
		const entry = await listedRoom(session, selected.directory, selected.name);
		if (entry?.offers == null) throw new LocalRefusal("needs-invitation");
		const snapshot = await session.candidateBeforeSending();
		const row = held(snapshot, selected.id);
		const directory = snapshot.intent.directories.find((held) => held.id === row.directory);
		if (directory == null) throw new LocalRefusal("directory-gone");
		row.access = null;
		delete row.accepted;
		row.publicEntry = { access: directory.access };
		row.publication = entry.id;
		row.reconnect = "requested";
		await session.actions.replace(snapshot);
	}
	return {
		setRoomAudience: (key, names) =>
			setRoomMentions(
				projection,
				key,
				names,
				(id, selected, validate) => session.actions.run("setRoomAudience", [id, ...selected], validate),
			),
		bridgeForm: async (key) => {
			const row = room(key);
			if (row.seat == null) return null;
			const seat = coordinate("roomSeat", row.seat);
			const form: BridgeForm | null = await session.request((workspace) => workspace.readBridgeForm(seat));
			return form;
		},
		submitBridgeForm: (key, scope, action, answers, secrets) =>
			outcome(async () => {
				const row = room(key);
				if (row.seat == null) throw new LocalRefusal("room-gone");
				const seat = coordinate("roomSeat", row.seat);
				const declaration: BridgeForm | null = await session.request((workspace) =>
					workspace.readBridgeForm(seat)
				);
				if (declaration == null || declaration.scope !== scope) {
					throw new LocalRefusal("room-access-changed");
				}
				const operation = crypto.randomUUID();
				const credentials = Object.keys(secrets).length === 0 ? null : fieldKey();
				// Each preparation reads its own base, so one prepared again over a
				// new link starts from what that link's session holds.
				const command = await session.perform(operation, async (workspace) => {
					const snapshot = await session.readNow();
					return workspace().prepareBridge(
						JSON.stringify({
							bridge: { declaration, action, answers },
							operation,
							base: Number(snapshot.revision),
							room: row.id,
							seat: row.seat,
							access: row.access != null
								? { role: "roomAccess", key: row.access }
								: row.accepted != null
								? { role: "acceptedAccess", key: row.accepted }
								: null,
							credentials,
							reapply: null,
						}),
						JSON.stringify(secrets),
					);
				});
				session.finish(command);
			}),
		stewardRoom: (key, uri) =>
			outcome(async () => {
				if (uri != null) return role(key, "moderator", uri);
				const selected = room(key);
				const recipe = new ResultRecipe();
				const current = session.current;
				invariant(current != null, "room() found the room in this snapshot in this turn");
				recipe.conversation(current, selected.id);
				return await session.actions.run("issueRoomModerator", [selected.id], (snapshot) => {
					recipe.conversation(snapshot, selected.id);
				});
			}),
		managerRoom: (key, uri) => outcome(() => role(key, "control", uri)),
		dropRoomManager: (key, token) => outcome(() => drop(key, "control", token)),
		dropRoomModerator: (key, token) => outcome(() => drop(key, "moderator", token)),
		revokeManagedRoomAuthority: (key, kind, token) =>
			outcome(() =>
				session.actions.run("revokeManagedRoomAuthority", [room(key).id, kind, JSON.stringify(token)])
			),
		unregisterManagedRoom: (key) => outcome(() => session.actions.run("unregisterManagedRoom", [room(key).id])),
		setManagedRoomPolicy: (key, policy) =>
			outcome(() =>
				session.actions.run("setManagedRoomPolicy", [
					room(key).id,
					policy.visibility,
					policy.entry,
					policy.speaking,
				])
			),
		createRoomLink: (key) =>
			outcome(async () => {
				const selected = room(key);
				await session.actions.run("ensureRoomLink", [selected.id]);
			}),
		recoverRoom: (key, uri) =>
			outcome(async () => {
				const selected = room(key);
				const view = store.getConv(projection, key);
				const seen = view?.type === "room" ? view : null;
				const called = roomCalled(selected.name, seen?.held === true);
				const wants = uri != null && uri !== "";
				const watching = seen != null && store.roomPlace(projection.get(), seen) === "watching";
				// A room asked for only to watch it is tried again the same way.
				const watches = selected.reconnect === "watching" && !watching && !wants;
				const asks = {
					lead: watching ? nameToPost(called) : nameToJoin(called),
					act: joinJoinRoom,
					stopped: seen == null ? undefined : joinStop(seen),
				};
				if (!watches && !await named(projection, session, dirId(selected.directory), asks)) {
					throw new LocalRefusal("name-needed");
				}
				if (watching) {
					// The session enters a joined room again under each new name.
					await takePart(session, selected.id, "requested");
					return;
				}
				if (!wants && seen != null && joinStop(seen) != null) {
					// A spent invitation admits nobody again. Its row is entered
					// through the directory's listing of the name, or refused
					// with why that listing cannot be joined. Any other join that
					// stopped waits for this press, which retries that one room's
					// membership whatever its row holds.
					if (store.roomInvitationEnded(seen)) await rejoinByName(selected);
					else await session.actions.retryMembership(selected.id);
					return;
				}
				const snapshot = await session.candidateBeforeSending();
				const row = held(snapshot, selected.id);
				if (wants) {
					const access = fieldKey();
					row.access = access;
					row.reconnect = "requested";
					delete row.accepted;
					delete row.publicEntry;
					delete row.publication;
					await session.actions.replace(snapshot, [], [{
						coordinate: { role: "roomAccess", key: access },
						uri,
					}]);
				} else {
					if (!watches) row.reconnect = "requested";
					await session.actions.replace(snapshot);
				}
			}),
		watchRoom: (key) => outcome(() => takePart(session, room(key).id, "watching")),
		askRoomMemberOut: (key, name) => outcome(() => session.actions.run("kickRoomMember", [room(key).id, name])),
	};
}
