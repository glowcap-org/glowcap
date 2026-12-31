// Entering a room as its directory admits it, by name, by making it, or by a
// link. Every way keeps the wait a directory asked for, files the join that
// met it, and settles what was said of that join once it lands.
import type { DirId } from "../../rust/directory_id.ts";
import { joinCreateRoom, joinJoinRoom, nameToCreate, nameToJoin } from "../../../../lib/text/join.ts";
import { roomCalled } from "../../content/text.ts";
import { openingNamed } from "./naming.ts";
import { roomRefused } from "../../../../lib/text/admission.ts";
import { alreadyInRoom } from "../../../../lib/text/attached.ts";
import { LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";
import { nicknameChoice } from "../../state/joining/join_nick.ts";
import { refusalRoomName, roomLinkDestination } from "../../state/joining/joining.ts";
import {
	type AskedJoin,
	dropRefusedJoin,
	joinHeld,
	joinLanded,
	joinRefusalKeys,
	refusedAgain,
	type RefusedJoin,
	rememberJoinRefusal,
	retryCannotHelp,
} from "../../state/joining/refused_joins.ts";
import { clearRefusal, failureNow } from "../../state/action_refusals.ts";
import { policyForRoomPreset } from "../../state/rooms/room_policy.ts";
import type { RoomPolicy } from "../../../../lib/room/policy.ts";
import { convByPersistId, deliver, sysItem } from "../../state/all.ts";
import { toast } from "../../state/view/chrome.ts";
import type { RoomsStore } from "../../state/store.ts";
import { heldRoom, isSeated, openJoined } from "./going_in.ts";
import { enterNamedRoom, openNewRoom, savedRoom } from "./named_room.ts";
import type { ConversationOpening } from "./openings.ts";
import type { RoomsSession } from "../session.ts";

/** Say in conversation `id` that the room just asked for is the one it is in. */
export function sayAlreadyIn(store: RoomsStore, id: string): void {
	const key = convByPersistId(store, id)?.key;
	if (key != null) deliver(store, key, sysItem(store, alreadyInRoom));
}

export function roomEntries(store: RoomsStore, session: RoomsSession) {
	/** Open the room `name`, to watch it unless `asked` joins it. */
	async function pick(
		id: DirId,
		name: string,
		asked: AskedJoin | null = null,
		keepsPage?: () => boolean,
	): Promise<void> {
		await session.openings.run(
			(opening) => namedRoom(id, name, policyForRoomPreset("open"), opening, asked),
			{ kind: "room", directory: id, name },
			undefined,
			keepsPage,
		);
	}
	function make(id: DirId, name: string, policy: RoomPolicy): Promise<void> {
		return session.openings.run(
			(opening) =>
				admitted(
					id,
					name,
					opening,
					{ policy },
					async () => {
						const asks = { lead: nameToCreate(name), act: joinCreateRoom };
						await openingNamed(store, session, id, asks, opening);
						await openNewRoom(session, id, name, policy, opening).catch(givenUp(id, name, policy, opening));
					},
				),
			{ kind: "room", directory: id, name },
		);
	}
	/** Whoever gave up on a private room has stopped listening for how its
	 * making ends. One that may exist is said in a notice and not offered again. */
	const givenUp = (id: DirId, name: string, policy: RoomPolicy, opening: ConversationOpening) => (error: unknown) => {
		if (opening.signal.aborted && retryCannotHelp(policy.visibility === "secret", error)) {
			dropRefusedJoin(store, id, name);
			toast(store, "failure", roomRefused(name, refusalText(error)));
		}
		throw error;
	};
	async function namedRoom(
		id: DirId,
		name: string,
		policy: RoomPolicy,
		opening: ConversationOpening,
		asked: RefusedJoin["asked"],
	): Promise<void> {
		// A room picked by its name alone is opened to watch, and made when
		// nobody has.
		const watchOnly = asked != null && "destination" in asked && asked.nick.kind === "none";
		const watch = asked == null || watchOnly;
		const standing = async (held: string, elsewhere: boolean) => {
			let already: boolean;
			if (watch) {
				already = isSeated(store, heldRoom(session.current, held));
				await opening.select(held);
			} else already = await openJoined(store, session, held, opening);
			if (elsewhere && already) sayAlreadyIn(store, held);
		};
		// A room this session holds its own entrance to asks its directory
		// nothing, so no wait holds it.
		const saved = savedRoom(session, id, name);
		if (saved != null) {
			await standing(saved, false);
			return joinLanded(store, id, name);
		}
		await admitted(
			id,
			name,
			opening,
			asked,
			async () => {
				const asks = { lead: nameToJoin(roomCalled(name, false)), act: joinJoinRoom };
				await enterNamedRoom(store, session, id, name, policy, opening, {
					watch,
					named: watchOnly ? null : () => openingNamed(store, session, id, asks, opening),
					standing,
				}).catch(givenUp(id, name, policy, opening));
			},
		);
	}
	/** Enter a room as its directory admits it: a wait it asked for is kept, and
	 * a refusal files the join that met it. One the reader gave up on leaves the
	 * wait and no join to retry. */
	async function admitted(
		id: DirId,
		name: string,
		opening: ConversationOpening,
		asked: RefusedJoin["asked"],
		enter: () => Promise<void>,
	): Promise<void> {
		const wait = joinHeld(store, id, name, asked);
		if (wait != null) throw failureNow(wait);
		for (const key of joinRefusalKeys(id, name)) clearRefusal(store, key);
		try {
			await enter();
			joinLanded(store, id, name);
		} catch (error) {
			const left = opening.signal.aborted;
			if (!rememberJoinRefusal(store, id, name, error, left ? undefined : asked) && !left) {
				refusedAgain(store, { directory: id, room: name, asked, text: refusalText(error) });
			}
			throw error;
		}
	}
	/** Enter the room a link opens, as its directory admits it. Settles to the
	 * directory that holds it. */
	async function enterByLink(asked: AskedJoin, home: boolean, opening: ConversationOpening): Promise<DirId> {
		const { address, room: name } = asked.destination;
		const plan = roomLinkDestination(address, name);
		if (plan === null) throw new LocalRefusal("not-room-entry");
		await admitted(plan.directory, refusalRoomName(asked.destination), opening, asked, async () => {
			const room = await session.requests.roomLink(plan.directory, plan.link, plan.label, {
				route: plan.address,
				nick: nicknameChoice(store.get().dirs.get(plan.directory), asked.nick),
				home,
			}, opening);
			if (room != null) await opening.select(room);
			opening.signal.throwIfAborted();
		});
		return plan.directory;
	}
	return { pick, make, namedRoom, enterByLink };
}
