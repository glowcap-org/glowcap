// Room use, control and receipt occurrences stay in separately typed fields.
import { dirId } from "../../rust/directory_id.ts";
import { invariant } from "../../../../lib/invariant.ts";
import type { RoomsTab } from "../tab.ts";
import type { RoomsSession } from "../session.ts";
import type { RoomActs } from "../acts.ts";
import * as state from "../../state/all.ts";
import { joinJoinRoom, nameToJoin, nameToPost } from "../../../../lib/text/join.ts";
import { joinRefusal } from "../../state/chat/conversation.ts";
import { roomCalled } from "../../content/text.ts";
import { named } from "./naming.ts";
import { gaveUp } from "./openings.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import { outcome } from "../changes/outcome.ts";
import { coordinate, fieldKey } from "../model.ts";
import type { BridgeForm } from "../../../../lib/bridge/form.ts";
import { ResultRecipe } from "../changes/result_recipe.ts";
import { setRoomMentions } from "../lines/mentions.ts";
import { asking, goInto, heldRoom as held } from "./going_in.ts";

export function roomActs(tab: RoomsTab, session: RoomsSession): RoomActs {
	const store = tab.store;
	const room = (key: string) => {
		const view = state.getConv(store, key);
		return held(session.current, view?.type === "room" ? view.persistId : undefined);
	};
	async function role(key: string, property: "moderator" | "control", uri: string): Promise<void> {
		const selected = room(key);
		const snapshot = await session.candidateBeforeSending();
		const row = held(snapshot, selected.id);
		const access = fieldKey();
		row[property] = access;
		const kind = property === "moderator" ? "roomAccess" : "roomControl";
		await session.requests.replace(snapshot, [], [{ coordinate: { role: kind, key: access }, uri }]);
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
		await session.requests.replace(snapshot);
	}
	return {
		leaveConversation: (key) =>
			outcome(async () => {
				const row = state.getConv(store, key);
				if (row == null || row.type === "directory") return;
				session.openings.dismiss(key);
				try {
					await session.requests.run("leaveConversation", [row.persistId]);
				} catch (error) {
					if (!gaveUp(error)) throw error;
				}
			}),
		setRoomAudience: (key, names) =>
			setRoomMentions(
				store,
				key,
				names,
				(id, selected, validate) => session.requests.run("setRoomAudience", [id, ...selected], validate),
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
				return await session.requests.run("issueRoomModerator", [selected.id], (snapshot) => {
					recipe.conversation(snapshot, selected.id);
				});
			}),
		managerRoom: (key, uri) => outcome(() => role(key, "control", uri)),
		dropRoomManager: (key, token) => outcome(() => drop(key, "control", token)),
		dropRoomModerator: (key, token) => outcome(() => drop(key, "moderator", token)),
		revokeManagedRoomAuthority: (key, kind, token) =>
			outcome(() =>
				session.requests.run("revokeManagedRoomAuthority", [room(key).id, kind, JSON.stringify(token)])
			),
		unregisterManagedRoom: (key) => outcome(() => session.requests.run("unregisterManagedRoom", [room(key).id])),
		setManagedRoomPolicy: (key, policy) =>
			outcome(() =>
				session.requests.run("setManagedRoomPolicy", [
					room(key).id,
					policy.visibility,
					policy.entry,
					policy.speaking,
				])
			),
		createRoomLink: (key) =>
			outcome(async () => {
				const selected = room(key);
				await session.requests.run("ensureRoomLink", [selected.id]);
			}),
		recoverRoom: (key, uri) =>
			outcome(async () => {
				const selected = room(key);
				const view = state.getConv(store, key);
				const seen = view?.type === "room" ? view : null;
				const called = roomCalled(selected.name, seen?.held === true);
				const joined = seen?.membership.state === "joined";
				// A room asked for only to watch it is tried again the same way.
				const watches = !uri && !joined && selected.reconnect === "watching";
				const asks = {
					lead: joined ? nameToPost(called) : nameToJoin(called),
					act: joinJoinRoom,
					stopped: seen == null ? undefined : joinRefusal(seen),
				};
				if (!watches && !await named(store, session, dirId(selected.directory), asks)) {
					throw new LocalRefusal("name-needed");
				}
				if (!uri) return await goInto(store, session, selected.id, watches);
				const snapshot = await session.candidateBeforeSending();
				const row = held(snapshot, selected.id);
				const access = fieldKey();
				row.access = access;
				row.reconnect = asking(row, false);
				delete row.accepted;
				delete row.publicEntry;
				delete row.publication;
				await session.requests.replace(snapshot, [], [{
					coordinate: { role: "roomAccess", key: access },
					uri,
				}]);
			}),
		watchRoom: (key) => outcome(() => goInto(store, session, room(key).id, true)),
		askRoomMemberOut: (key, name) => outcome(() => session.requests.run("kickRoomMember", [room(key).id, name])),
	};
}
